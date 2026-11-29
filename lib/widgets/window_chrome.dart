import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:window_manager/window_manager.dart';

import '../animation/apple_spring.dart';
import '../state/build_safe_notifier.dart';
import '../theme/app_palette.dart';
import '../tv/tv_mode.dart';
import 'window_chrome_surface.dart';
import '../theme/shape_scale.dart';

export 'window_chrome_surface.dart';

/// Connects the active player's controls to the window chrome outside its
/// navigator. The most recently attached presentation owns the chrome.
class WindowChromeController extends ValueNotifier<bool>
    with BuildSafeNotifier {
  WindowChromeController({TickerProvider? vsync}) : super(true) {
    _vsync = vsync;
  }

  /// How long a set that is leaving keeps the capsule's extension.
  static const int _handoverOutMs = 160;

  /// How long a set that is arriving takes to claim it.
  static const int _handoverInMs = 260;

  /// The outgoing half of a capsule handover: a page command on its way out.
  static const Duration handoverOut = Duration(milliseconds: _handoverOutMs);

  /// The incoming half of a capsule handover: the set taking over.
  static const Duration handoverIn = Duration(milliseconds: _handoverInMs);

  static const AppleSpring _outSpring = AppleSpring(duration: handoverOut);
  static const AppleSpring _inSpring = AppleSpring(duration: handoverIn);

  /// Presence this close to zero counts as gone: the next set may arrive.
  static const double _gone = .002;

  final List<_WindowChromeSource> _sources = [];
  final List<_ChromeActionSet> _actions = [];

  /// Ticker source for the per-set presence timelines. Null in a pure unit test
  /// with no provider: presences then jump straight to their target.
  TickerProvider? _vsync;

  /// How much of the capsule's extension each action set may paint, keyed by the
  /// set's owner.
  ///
  /// One timeline per set rather than one shared handover: a set that is
  /// interrupted halfway out keeps its own position and velocity, so reversing a
  /// handover resumes where it actually was instead of restarting from an
  /// endpoint. A set is dropped here only once its widget has left the tree.
  final Map<Object, AnimationController> _presence = {};

  /// The presence each timeline was last pointed at, so a tick does not restart
  /// a spring that is already on its way.
  final Map<Object, double> _commanded = {};

  /// Every set that currently has a presence timeline, or — without a ticker —
  /// every set that is registered at all.
  final Set<Object> _tracked = <Object>{};

  /// The last width each set asked for, so a set that unregisters mid-exit can
  /// still hold the pill open for its own walk out.
  final Map<Object, double> _lastWidth = {};

  /// Ticks every presence frame so the portals and the pill repaint.
  final _PresenceTicks _presenceTicks = _PresenceTicks();

  /// The action set that owns the extension right now.
  Object? _owner;

  bool _reduceMotion = false;
  bool _ownerSyncScheduled = false;
  bool _disposed = false;

  /// How far the chrome's own unfold has travelled, reported by the frame.
  ///
  /// A handover is only staged while the extension is actually on screen: when
  /// the capsule is folding shut anyway the collapse already carries the
  /// outgoing set away, and waiting for it would only delay the next one.
  double _revealed = 1;

  bool get playerPresented => _sources.isNotEmpty;

  /// The action set that currently owns the capsule's extension.
  Object? get actionOwner => _owner;

  /// Ticks while any set's presence changes. Every widget that paints
  /// [presenceOf] has to listen to it.
  Listenable? get handover => _presenceTicks;

  /// Lands every handover at once when the platform asks for less motion.
  void syncReduceMotion(bool value) {
    if (_reduceMotion == value) return;
    _reduceMotion = value;
    if (value) {
      for (final entry in _presence.entries) {
        entry.value
          ..stop()
          ..value = _targetFor(entry.key);
        _commanded[entry.key] = entry.value.value;
      }
      _dropSettledPresence();
    }
    notifyListeners();
  }

  /// Reports how far the capsule's unfold has travelled, without notifying.
  void syncRevealed(double progress) {
    if (!progress.isFinite) return;
    _revealed = progress.clamp(0.0, 1.0);
    // A collapsing capsule frees the extension without staging an arrival
    // nobody can see.
    if (_revealed < .05) _retargetPresence();
  }

  /// How much of the capsule's extension [owner] may paint right now.
  ///
  /// 1 while the set owns the capsule, 0 once it has walked out. The arriving
  /// set is held at 0 until the outgoing one is actually gone, so a page command
  /// and a presented player's buttons never paint over each other.
  double presenceOf(Object owner) {
    if (!_animates || _reduceMotion) {
      return _tracked.contains(owner) ? _targetFor(owner) : 0;
    }
    final controller = _presence[owner];
    if (controller == null) return 0;
    return controller.value.clamp(0.0, 1.0);
  }

  /// What [owner]'s presence is heading towards.
  double _targetFor(Object owner) {
    if (_disposed || !identical(owner, _owner)) return 0;
    // While the capsule is on screen the owner yields to any set that is still
    // further out than it is. A set only a few frames into its own exit yields
    // in turn, so an owner that is reversing back in resumes from wherever it
    // got to instead of queueing behind a set that has barely appeared.
    if (_revealed >= .05) {
      final double mine = _valueOf(owner);
      for (final other in _tracked) {
        if (identical(other, owner)) continue;
        final double theirs = _valueOf(other);
        if (theirs > _gone && theirs >= mine) return 0;
      }
    }
    return 1;
  }

  double _valueOf(Object owner) =>
      _animates && !_reduceMotion ? (_presence[owner]?.value ?? 0) : 0;

  /// Creates the presence timeline for [owner].
  ///
  /// Every set is tracked, whether or not a ticker can drive it: the tracked
  /// list is what tells an arriving set that another one is still on the
  /// capsule, so it is not merely bookkeeping.
  void _ensurePresence(Object owner) {
    _tracked.add(owner);
    if (!_animates) return;
    _presence.putIfAbsent(
      owner,
      () => AnimationController(
        vsync: _vsync!,
        // A capsule that was empty has nothing to hand over from: the first set
        // claims it outright and the chrome's own unfold plays its entrance.
        value: _presence.isEmpty ? 1 : 0,
      )..addListener(_presenceTick),
    );
  }

  /// Whether this controller drives real presence timelines.
  bool get _animates => _vsync != null;

  void _presenceTick() {
    if (_disposed) return;
    _retargetPresence();
    _presenceTicks.tick();
  }

  /// Points every set's timeline at its current target, resuming from wherever
  /// that set happens to be.
  void _retargetPresence() {
    if (_disposed) return;
    if (!_animates) {
      // No ticker: presence is read straight from the targets, so there is
      // nothing to drive. The set list is still reconciled.
      _dropSettledPresence();
      return;
    }
    for (final entry in List<MapEntry<Object, AnimationController>>.of(
      _presence.entries,
    )) {
      final double target = _targetFor(entry.key);
      if (_commanded[entry.key] == target) continue;
      _commanded[entry.key] = target;
      final bool arriving = target > entry.value.value;
      entry.value.springTo(
        target,
        spring: arriving ? _inSpring : _outSpring,
        reduceMotion: _reduceMotion,
      );
    }
    _dropSettledPresence();
  }

  /// Forgets the sets whose widget has left the tree and finished walking out.
  void _dropSettledPresence() {
    if (_tracked.isEmpty && _presence.isEmpty) return;
    final List<Object> settled = <Object>[
      for (final owner in _tracked)
        if (!_hasActions(owner) && _valueOf(owner) <= _gone) owner,
      for (final entry in _presence.entries)
        if (!_hasActions(entry.key) &&
            entry.value.value <= _gone &&
            !entry.value.isAnimating)
          entry.key,
    ];
    for (final owner in settled.toSet()) {
      _tracked.remove(owner);
      _presence.remove(owner)?.dispose();
      _commanded.remove(owner);
      _lastWidth.remove(owner);
    }
  }

  /// The action set that owns the capsule's extension, or null when no set is
  /// current any more.
  ///
  /// A player's song actions always outrank a page's own actions, so opening the
  /// player never loses its buttons to a settings page still mounted underneath.
  /// A set whose route has ended stops winning at once — that is what starts its
  /// exit.
  _ChromeActionSet? get _activeActions {
    // Snapshot: a sibling page can register or drop its set from inside its own
    // build, and iterating the live list would then throw while another widget
    // is asking for its geometry.
    final List<_ChromeActionSet> sets = List<_ChromeActionSet>.of(_actions);
    for (final entry in sets.reversed) {
      if (entry.playerDriven && entry.active) return entry;
    }
    for (final entry in sets.reversed) {
      if (entry.active) return entry;
    }
    return null;
  }

  bool _hasActions(Object owner) =>
      _actions.any((entry) => identical(entry.owner, owner));

  /// Hands the extension to whichever set won it.
  ///
  /// Everything that touches the presence timelines runs from here rather than
  /// from the caller: sets register and retire from inside their own build, and
  /// they paint from the root overlay, so marking them dirty there would ask
  /// Flutter to rebuild a subtree it is not currently building.
  void _syncOwner() {
    if (_disposed) return;
    final Object? next = _activeActions?.owner;
    if (!identical(next, _owner)) {
      _owner = next;
      notifyListeners();
    }
    _retargetPresence();
  }

  /// Runs [_syncOwner] once the frame is no longer building.
  void _scheduleOwnerSync() {
    if (_disposed) return;
    SchedulerPhase phase;
    try {
      phase = SchedulerBinding.instance.schedulerPhase;
    } catch (_) {
      // No binding (pure unit tests): resolve right away.
      _syncOwner();
      return;
    }
    if (phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks) {
      _syncOwner();
      return;
    }
    if (_ownerSyncScheduled) return;
    _ownerSyncScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _ownerSyncScheduled = false;
      _syncOwner();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  double get actionsWidth => _activeActions?.width ?? 0;
  bool get actionsActive => _activeActions?.active ?? false;

  /// How wide the capsule's extension needs to be painted right now.
  ///
  /// The pill is exactly as wide as the set painting it: a set that is walking
  /// out shrinks with its own presence, and one that has not arrived yet holds
  /// nothing open, so the surface never promises buttons it is not showing.
  double get paintedActionsWidth {
    double extent = 0;
    for (final entry in List<_ChromeActionSet>.of(_actions)) {
      final double presence = presenceOf(entry.owner);
      if (presence <= _gone) continue;
      extent = math.max(extent, entry.width * presence);
    }
    // A set its page has already unregistered still paints while it walks out,
    // at the width it last asked for.
    for (final owner in _tracked) {
      if (_hasActions(owner)) continue;
      final double presence = presenceOf(owner);
      if (presence <= _gone) continue;
      extent = math.max(extent, (_lastWidth[owner] ?? 0) * presence);
    }
    return extent;
  }

  /// Whether the winning action set wants the capsule extended. A page's
  /// commands show while their route is current; a player's only while it is
  /// actually presented, so a cached player page never props the capsule open.
  bool get actionsExpanded {
    final _ChromeActionSet? set = _activeActions;
    if (set == null || !set.active) return false;
    return !set.playerDriven || playerPresented;
  }

  /// Registers only geometry, keeping the actual buttons in their page's
  /// overlay portal so they retain their theme, route and action context.
  void updateActions(
    Object owner, {
    required double width,
    required bool active,
    bool playerDriven = true,
  }) {
    if (_disposed) return;
    final double oldWidth = actionsWidth;
    final bool oldActive = actionsActive;
    final Object? oldOwner = _owner;
    final index = _actions.indexWhere((entry) => identical(entry.owner, owner));
    final entry = (
      owner: owner,
      width: width,
      active: active,
      playerDriven: playerDriven,
    );
    if (index < 0) {
      _actions.add(entry);
    } else if (index < _actions.length) {
      _actions[index] = entry;
    } else {
      _actions.add(entry);
    }
    _lastWidth[owner] = width;
    _ensurePresence(owner);
    _scheduleOwnerSync();
    if (oldWidth != actionsWidth ||
        oldActive != actionsActive ||
        !identical(oldOwner, _owner)) {
      notifyListeners();
    }
  }

  void removeActions(Object owner) {
    if (_disposed) return;
    final double oldWidth = actionsWidth;
    final bool oldActive = actionsActive;
    final Object? oldOwner = _owner;
    _actions.removeWhere((entry) => identical(entry.owner, owner));
    // The timeline stays: a page that hands the capsule back keeps its row
    // mounted for the length of its own exit, and dropping the presence here
    // would cut that exit off on its first frame. `_dropSettledPresence`
    // retires it once it has actually finished walking out.
    _scheduleOwnerSync();
    if (oldWidth != actionsWidth ||
        oldActive != actionsActive ||
        !identical(oldOwner, _owner)) {
      notifyListeners();
    }
  }

  void attach(
    ValueListenable<bool> source, {
    VoidCallback? onActivity,
    ValueChanged<int>? onPointerStart,
    ValueChanged<int>? onPointerEnd,
    VoidCallback? onPointerRelease,
  }) {
    if (_disposed) return;
    final bool wasPresented = playerPresented;
    _removeSource(source);
    final binding = _WindowChromeSource(
      source: source,
      onActivity: onActivity,
      onPointerStart: onPointerStart,
      onPointerEnd: onPointerEnd,
      onPointerRelease: onPointerRelease,
      onChanged: _sync,
    );
    _sources.add(binding);
    source.addListener(binding.onChanged);
    _sync(presentationChanged: wasPresented != playerPresented);
  }

  void detach(ValueListenable<bool> source) {
    if (_disposed) return;
    final bool wasPresented = playerPresented;
    _removeSource(source);
    _sync(presentationChanged: wasPresented != playerPresented);
  }

  void _removeSource(ValueListenable<bool> source) {
    final index = _sources.indexWhere(
      (binding) => identical(binding.source, source),
    );
    if (index < 0) return;
    final binding = _sources.removeAt(index);
    binding.source.removeListener(binding.onChanged);
  }

  void _sync({bool presentationChanged = false}) {
    if (_disposed) return;
    final bool next = _sources.isEmpty ? true : _sources.last.source.value;
    if (value != next) {
      value = next;
    } else if (presentationChanged) {
      notifyListeners();
    }
  }

  void pointerDown(int pointer) {
    if (_disposed || _sources.isEmpty) return;
    final active = _sources.last;
    active.onPointerStart?.call(pointer);
    active.onActivity?.call();
  }

  void pointerUp(int pointer) {
    if (_disposed || _sources.isEmpty) return;
    _sources.last.onPointerEnd?.call(pointer);
  }

  /// Drops the pointer holds the presented player is still tracking.
  ///
  /// A window drag runs inside the platform's own modal move loop, which owns
  /// the pointer until the button is released. The view therefore never
  /// receives the matching pointer-up, and a player that holds its controls
  /// awake for the duration of a press would stay awake until the next click.
  /// Every window drag calls this as soon as its move loop returns.
  void releasePointers() {
    if (_disposed || _sources.isEmpty) return;
    _sources.last.onPointerRelease?.call();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final binding in _sources) {
      binding.source.removeListener(binding.onChanged);
    }
    _sources.clear();
    _actions.clear();
    for (final controller in _presence.values) {
      controller
        ..removeListener(_presenceTick)
        ..dispose();
    }
    _presence.clear();
    _commanded.clear();
    _lastWidth.clear();
    super.dispose();
  }
}

/// Broadcasts one tick per presence frame to whoever paints the capsule.
class _PresenceTicks extends ChangeNotifier {
  void tick() => notifyListeners();
}

class _WindowChromeSource {
  const _WindowChromeSource({
    required this.source,
    required this.onActivity,
    required this.onPointerStart,
    required this.onPointerEnd,
    required this.onPointerRelease,
    required this.onChanged,
  });

  final ValueListenable<bool> source;
  final VoidCallback? onActivity;
  final ValueChanged<int>? onPointerStart, onPointerEnd;

  /// Retires holds whose release never reached the view, such as the press
  /// that a window drag handed to the platform's move loop.
  final VoidCallback? onPointerRelease;
  final VoidCallback onChanged;
}

/// One page's claim on the capsule's extension: how wide it needs to be and
/// whether its route is still the current one.
///
/// A record rather than a class on purpose: this list exists across hot
/// reloads, and changing a field's element type is exactly what the VM cannot
/// patch — the running list keeps its old element type and the first insertion
/// throws a `TypeError`. Record fields also make the value immutable, which is
/// all this bookkeeping needs.
typedef _ChromeActionSet = ({
  Object owner,
  double width,
  bool active,
  bool playerDriven,
});

class WindowChromeScope extends InheritedWidget {
  const WindowChromeScope({
    super.key,
    required this.controller,
    this.inline = false,
    this.reveal,
    this.chromeTheme,
    this.capsule = WindowChromeCapsuleStyle.defaults,
    required super.child,
  });

  final WindowChromeController controller;
  final bool inline;
  final Animation<double>? reveal;
  final ThemeData? chromeTheme;

  /// The material every capsule in this window paints.
  ///
  /// The frame owns the listener's tint, blur and blur strength; a page that
  /// draws a capsule of its own — the classic title bar leaves the player's
  /// action row to the page — reads them from here instead of inventing a
  /// second surface, so both capsules read as one design.
  final WindowChromeCapsuleStyle capsule;

  static WindowChromeScope? maybeLayoutOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WindowChromeScope>();

  static WindowChromeController? maybeOf(BuildContext context) =>
      maybeLayoutOf(context)?.controller;

  @override
  bool updateShouldNotify(WindowChromeScope oldWidget) =>
      controller != oldWidget.controller ||
      inline != oldWidget.inline ||
      reveal != oldWidget.reveal ||
      chromeTheme != oldWidget.chromeTheme ||
      capsule != oldWidget.capsule;
}

/// Reserves the floating capsule's band while its actions use the root overlay.
/// The frame no longer pushes pages down with MediaQuery padding, so the band
/// height comes from the capsule geometry itself.
class WindowChromeHeader extends StatelessWidget {
  const WindowChromeHeader({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final layout = WindowChromeScope.maybeLayoutOf(context);
    if (layout?.inline != true) return child;
    return Padding(
      padding: const EdgeInsets.only(top: kInlineChromeInset),
      child: child,
    );
  }
}

/// Gives a page's own header back the title-bar behaviour: drag it to move the
/// window, double-click it to maximize.
///
/// Inline chrome floats, so the top of the window belongs to the page; covering
/// that area with an invisible drag layer would swallow clicks on whatever the
/// page puts there. Instead the header that already reads as a title bar becomes
/// the handle. Inert in classic mode (the frame owns a real strip), off desktop
/// and on a television, where minimizing and maximizing make no sense.
class WindowDragArea extends StatefulWidget {
  const WindowDragArea({super.key, required this.child, this.bandHeight});

  final Widget child;

  /// When set, only presses that start inside this many pixels from the top
  /// count as a window drag. Wrapping a whole page keeps the title-bar band
  /// draggable while everything below it still belongs to the page.
  final double? bandHeight;

  @override
  State<WindowDragArea> createState() => _WindowDragAreaState();
}

class _WindowDragAreaState extends State<WindowDragArea> {
  /// How far the pointer has to travel before the press becomes a window drag.
  /// Small enough to feel immediate, large enough that a click on a button
  /// inside the header never turns into one.
  static const double _slop = 5;

  /// A second press this close in time and space toggles maximize, matching the
  /// double-click every desktop title bar answers to.
  static const Duration _doubleClick = Duration(milliseconds: 380);
  static const double _doubleClickSlop = 6;

  Offset? _origin;
  bool _dragging = false;
  Offset? _lastPressAt;
  Duration? _lastPressTime;

  void _pressed(PointerDownEvent event) {
    // Secondary buttons open context menus, they do not move windows.
    if (event.buttons != kPrimaryButton) return;
    final double? band = widget.bandHeight;
    if (band != null && event.localPosition.dy > band) return;
    final Offset? previousAt = _lastPressAt;
    final Duration? previousTime = _lastPressTime;
    final bool mouse =
        event.kind == PointerDeviceKind.mouse ||
        event.kind == PointerDeviceKind.stylus;
    if (mouse &&
        previousAt != null &&
        previousTime != null &&
        event.timeStamp - previousTime <= _doubleClick &&
        (event.position - previousAt).distance <= _doubleClickSlop) {
      _lastPressAt = null;
      _lastPressTime = null;
      unawaited(_toggleMaximize());
      return;
    }
    _lastPressAt = event.position;
    _lastPressTime = event.timeStamp;
    _origin = event.position;
    _dragging = false;
  }

  void _moved(PointerMoveEvent event) {
    final Offset? origin = _origin;
    if (origin == null || _dragging) return;
    if ((event.position - origin).distance < _slop) return;
    _dragging = true;
    // Fire and forget: the platform side blocks inside the OS move loop until
    // the button is released, so awaiting it would stall this handler.
    //
    // The move loop also consumes that release: the view never sees the
    // pointer-up of the press that started the drag. Retire the hold once the
    // loop returns, or a presented player keeps its controls awake until the
    // next click.
    final WindowChromeController? chrome = WindowChromeScope.maybeOf(context);
    unawaited(
      windowManager.startDragging().then<void>((_) {
        chrome?.releasePointers();
      }, onError: (Object _) {}),
    );
  }

  void _released(PointerEvent event) {
    _origin = null;
    _dragging = false;
  }

  Future<void> _toggleMaximize() async {
    try {
      if (await windowManager.isMaximized()) {
        await windowManager.unmaximize();
      } else {
        await windowManager.maximize();
      }
    } catch (_) {
      // No window channel (tests, headless): the press is simply a press.
    }
  }

  @override
  Widget build(BuildContext context) {
    final WindowChromeScope? layout = WindowChromeScope.maybeLayoutOf(context);
    if (layout?.inline != true || TvScope.isActive(context)) {
      return widget.child;
    }
    // A [Listener] rather than a pan recognizer: a page header lives inside the
    // page's own scroll view, and a scroll view's vertical drag recognizer wins
    // the gesture arena against a competing pan — the page would scroll instead
    // of the window moving. Pointer events are read directly instead, so the
    // header moves the window while buttons inside it keep their own taps.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _pressed,
      onPointerMove: _moved,
      onPointerUp: _released,
      onPointerCancel: _released,
      child: widget.child,
    );
  }
}

/// A thin, invisible band that behaves like a title bar.
///
/// Pages that do not open with a large title — the home feed, for example — still
/// need somewhere to grab the window. The band collapses to nothing wherever
/// [WindowDragArea] is inert, so it never leaves a gap on a phone or a television.
class WindowDragBand extends StatelessWidget {
  const WindowDragBand({super.key, this.height = 14});

  final double height;

  @override
  Widget build(BuildContext context) {
    final WindowChromeScope? layout = WindowChromeScope.maybeLayoutOf(context);
    if (layout?.inline != true || TvScope.isActive(context)) {
      return const SizedBox.shrink();
    }
    return WindowDragArea(
      child: SizedBox(height: height, width: double.infinity),
    );
  }
}

/// Song actions occupy the extending left half of the window capsule. Inline
/// mode paints them through a root-overlay portal on a surface the frame owns;
/// a classic title bar leaves the window's strip to the frame, so the same row
/// paints its own capsule in the page (see [_pageCapsule]).
class WindowChromeActions extends StatefulWidget {
  const WindowChromeActions({
    super.key,
    required this.children,
    this.leading,
    this.leadingWidth = kWindowChromeTextActionWidth,
    this.playerDriven = true,
    this.active,
  });

  final List<Widget> children;

  /// A text command that opens the row, separated from the icon cluster by a
  /// hairline. Pages that own one command ("恢复默认") hand it here instead of
  /// leaving it in the page header, where the capsule would paint over it.
  final Widget? leading;

  final double leadingWidth;

  /// Whether this set speaks for a presented player (song actions) or for a
  /// page. The player's set always wins while both are mounted.
  final bool playerDriven;

  /// Whether this set still speaks for what is on screen.
  ///
  /// Null derives it from the route. A page hosted inside another page's
  /// subtree is not a route, so it has to say so itself: the host keeps it
  /// mounted for the length of its exit, and only this flag starts that exit.
  final bool? active;

  @override
  State<WindowChromeActions> createState() => _WindowChromeActionsState();
}

class _WindowChromeActionsState extends State<WindowChromeActions> {
  late final _portal = OverlayPortalController()..show();
  WindowChromeController? _chrome;

  /// Measures the page's own command row so the capsule extends by what the
  /// command actually needs instead of a fixed slot per action. Two short rows
  /// ("插件市场" and "导入 ZIP") were reserving twice the width they painted in.
  // Inline and classic modes can be rebuilt in the same frame while the root
  // theme is replaced. Separate keys keep the measured leading widget unique
  // while Flutter moves the action row between the root overlay and page.
  final GlobalKey _inlineLeadingKey = GlobalKey();
  final GlobalKey _pageLeadingKey = GlobalKey();
  double? _leadingExtent;

  /// The command's own width: what it measured, capped by what the page asked
  /// for. Null until the first layout, when the declared width stands in.
  double get _leadingWidth {
    if (widget.leading == null) return 0;
    final double? measured = _leadingExtent;
    if (measured == null) return widget.leadingWidth;
    return math.min(measured, widget.leadingWidth);
  }

  double get _width =>
      kWindowChromeButtonWidth * widget.children.length +
      (widget.leading == null ? 0 : _leadingWidth + kWindowChromeActionDivider);

  void _measureLeading(GlobalKey key) {
    if (widget.leading == null || !mounted) return;
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final double extent = box.size.width;
    if (extent <= 0) return;
    if (_leadingExtent != null && (_leadingExtent! - extent).abs() < 1) return;
    setState(() => _leadingExtent = extent);
  }

  void _register(WindowChromeController? chrome, double width, bool active) {
    if (_chrome != chrome) {
      _chrome?.removeActions(this);
      _chrome = chrome;
    }
    _chrome?.updateActions(
      this,
      width: width,
      active: active,
      playerDriven: widget.playerDriven,
    );
  }

  @override
  void didUpdateWidget(covariant WindowChromeActions oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Only a different cap invalidates the measurement. Comparing the leading
    // widget by identity looked right and was not: a page rebuilds its command
    // row into a new instance every time it builds, so every rebuild cleared the
    // measurement, the post-frame read put it back, and that setState scheduled
    // the next rebuild — a page listening to the app state fed itself frames
    // until the window stopped answering.
    if (oldWidget.leadingWidth != widget.leadingWidth) _leadingExtent = null;
  }

  @override
  void dispose() {
    _chrome?.removeActions(this);
    super.dispose();
  }

  /// The capsule a page draws for itself when the classic title bar owns the
  /// window's strip.
  ///
  /// Same material, pill height, radius, button cells and hover language as the
  /// capsule the frame floats in Inline mode; only the owner differs. It also
  /// wears the same theme: the player canvas is forced dark, and resolving the
  /// capsule against *that* theme would turn it into dark glass the moment a
  /// listener switches title bar styles, on the same page and next to the same
  /// white strip.
  ///
  /// A leading text command keeps its hairline and its measured width exactly as
  /// it does in the floating capsule. No classic page hands one over today —
  /// settings pages keep their command in the page header there — so the branch
  /// is the widget's shape, not a live path.
  Widget _pageCapsule(
    BuildContext context,
    WindowChromeCapsuleStyle capsule,
    ThemeData chromeTheme,
  ) {
    if (widget.leading != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _measureLeading(_pageLeadingKey),
      );
    }
    return Theme(
      data: chromeTheme,
      child: Builder(
        builder: (BuildContext context) => _WindowChromeButtonTheme(
          child: capsule.surface(
            context: context,
            key: const ValueKey('desktop-player-actions'),
            child: SizedBox(
              height: kWindowChromeHeight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (widget.leading != null) ...<Widget>[
                    SizedBox(
                      width: _leadingWidth,
                      child: Center(
                        child: OverflowBox(
                          maxWidth: widget.leadingWidth,
                          alignment: Alignment.center,
                          child: KeyedSubtree(
                            key: _pageLeadingKey,
                            child: widget.leading!,
                          ),
                        ),
                      ),
                    ),
                    const _WindowChromeActionDivider(),
                  ],
                  for (final Widget child in widget.children)
                    SizedBox(
                      width: kWindowChromeButtonWidth,
                      height: kWindowChromeHeight,
                      child: child,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The television toolbar: the player's own pill, read from ten feet. It keeps
  /// the player's ink, its 24 dp glyphs and its own hairline ring instead of the
  /// capsule's 18 dp window language.
  Widget _pageToolbar(BuildContext context) => DecoratedBox(
    key: const ValueKey('desktop-player-actions'),
    decoration: BoxDecoration(
      color: context.colors.onPlayer.withValues(alpha: .045),
      borderRadius: BorderRadius.circular(28 * AppleShape.scaleOf(context)),
      border: Border.all(color: context.colors.onPlayer.withValues(alpha: .18)),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (widget.leading != null) ...<Widget>[
            widget.leading!,
            const _WindowChromeActionDivider(),
          ],
          for (var i = 0; i < widget.children.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: 2),
            widget.children[i],
          ],
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final layout = WindowChromeScope.maybeLayoutOf(context);
    final reveal = layout?.reveal;
    final double width = _width;
    final bool television = TvScope.isActive(context);
    if (television) {
      _register(null, 0, false);
      // A television reads its controls from ten feet, so it keeps the player's
      // own toolbar and does not need a root-overlay portal.
      return _pageToolbar(context);
    }
    final bool inlinePortal = layout?.inline == true && reveal != null;
    if (!inlinePortal) {
      _register(null, 0, false);
      // A classic title bar owns the window's strip, so the page draws the
      // capsule itself.
      final Widget page = _pageCapsule(
        context,
        layout?.capsule ?? WindowChromeCapsuleStyle.defaults,
        layout?.chromeTheme ?? Theme.of(context),
      );
      // Keep the portal mounted while the title-bar style changes. Removing a
      // shown OverlayPortal from the tree leaves its controller attached to the
      // root overlay, and reattaching it during the next mode switch can race
      // overlay and semantics updates. The page owns the visible controls here,
      // while the persistent portal contributes an empty overlay.
      return OverlayPortal(
        controller: _portal,
        overlayLocation: OverlayChildLocation.rootOverlay,
        overlayChildBuilder: (_) => const SizedBox.shrink(),
        child: page,
      );
    }
    final WindowChromeScope activeLayout = layout!;
    final Animation<double> activeReveal = reveal;
    final bool routeCurrent = ModalRoute.isCurrentOf(context) ?? true;
    _register(
      activeLayout.controller,
      width,
      routeCurrent && (widget.active ?? true),
    );
    if (widget.leading != null) {
      // Read back what the command needs, so a command that changes its own
      // label ("导入 ZIP" → "正在导入…") follows. The reading is taken against
      // the declared width, so it cannot depend on the row it produces, and it
      // only rebuilds when the answer actually changed.
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _measureLeading(_inlineLeadingKey),
      );
    }
    final WindowChromeController chrome = activeLayout.controller;
    // Repaints for the capsule's own unfold, for a handover's frames, and
    // whenever the set that owns the extension changes.
    final Listenable signals = Listenable.merge(<Listenable?>[
      activeReveal,
      chrome.handover,
      chrome,
    ]);
    return OverlayPortal(
      controller: _portal,
      overlayLocation: OverlayChildLocation.rootOverlay,
      overlayChildBuilder: (context) => Positioned(
        top: kWindowChromeTop,
        right: kWindowChromeEnd + kWindowChromeButtonWidth * 3,
        // A routed set that is no longer current must be gone at once: a dialog
        // over the player hides its buttons, it does not play them out. A set
        // whose own page is leaving (an embedded subview) is still current here,
        // so its exit does play.
        child: Offstage(
          offstage: !routeCurrent,
          child: Theme(
            data: activeLayout.chromeTheme ?? Theme.of(context),
            child: Listener(
              onPointerDown: (event) =>
                  activeLayout.controller.pointerDown(event.pointer),
              onPointerUp: (event) =>
                  activeLayout.controller.pointerUp(event.pointer),
              onPointerCancel: (event) =>
                  activeLayout.controller.pointerUp(event.pointer),
              child: AnimatedBuilder(
                animation: signals,
                builder: (context, _) {
                  // A set that does not own the extension paints nothing: the
                  // previous owner walks out first and the next one only then
                  // arrives, so two sets never share this slot.
                  final double presence = chrome.presenceOf(this);
                  final double progress = (1 - activeReveal.value) * presence;
                  final bool interactive =
                      (widget.playerDriven
                          ? activeLayout.controller.playerPresented
                          : true) &&
                      progress >= .95 &&
                      routeCurrent &&
                      (widget.active ?? true);
                  return ExcludeFocus(
                    excluding: !interactive,
                    child: ExcludeSemantics(
                      excluding: !interactive,
                      child: IgnorePointer(
                        ignoring: !interactive,
                        child: SizedBox(
                          key: const ValueKey('desktop-player-actions'),
                          width: width * math.max(0, progress),
                          height: kWindowChromeHeight,
                          child: ClipRRect(
                            // 动作区只接到胶囊的左半端：左上角是胶囊的圆角，
                            // 左下角只沿用它一半（动作区会被向右裁切）。
                            borderRadius: BorderRadius.horizontal(
                              left: Radius.circular(
                                AppleShape.capsuleRadiusOf(context),
                              ),
                            ),
                            child: ClipRect(
                              child: OverflowBox(
                                alignment: Alignment.centerRight,
                                minWidth: width,
                                maxWidth: width,
                                minHeight: kWindowChromeHeight,
                                maxHeight: kWindowChromeHeight,
                                child: Transform.translate(
                                  key: const ValueKey(
                                    'window-chrome-actions-slide',
                                  ),
                                  offset: Offset(width * (1 - progress), 0),
                                  child: Opacity(
                                    key: const ValueKey(
                                      'window-chrome-actions-fade',
                                    ),
                                    opacity: progress.clamp(0.0, 1.0),
                                    child: _WindowChromeButtonTheme(
                                      child: SizedBox(
                                        width: width,
                                        height: kWindowChromeHeight,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (widget.leading != null) ...[
                                              SizedBox(
                                                width: _leadingWidth,
                                                child: Center(
                                                  // Measured against the width
                                                  // the page declared, never
                                                  // against the row it happens
                                                  // to sit in: measuring inside
                                                  // the row would let the row's
                                                  // width decide the reading that
                                                  // decides the row.
                                                  child: OverflowBox(
                                                    maxWidth:
                                                        widget.leadingWidth,
                                                    alignment: Alignment.center,
                                                    child: KeyedSubtree(
                                                      key: _inlineLeadingKey,
                                                      child: widget.leading!,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                              const _WindowChromeActionDivider(),
                                            ],
                                            for (final child in widget.children)
                                              SizedBox(
                                                width: kWindowChromeButtonWidth,
                                                height: kWindowChromeHeight,
                                                child: child,
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
      // Keep the artwork/lyrics canvas steady throughout the unfold.
      child: SizedBox(width: width, height: 52),
    );
  }
}

/// The faint hairline that keeps a text command separate from the icons.
class _WindowChromeActionDivider extends StatelessWidget {
  const _WindowChromeActionDivider();

  @override
  Widget build(BuildContext context) => SizedBox(
    key: const ValueKey('window-chrome-action-divider'),
    width: kWindowChromeActionDivider,
    height: kWindowChromeHeight,
    child: Center(
      child: SizedBox(
        width: .5,
        height: 18,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(
              context,
            ).colorScheme.onSurface.withValues(alpha: .18),
          ),
        ),
      ),
    ),
  );
}

/// Keeps the collapse affordance level with the caption, independently of the
/// player's entrance transform. Other layouts retain their normal toolbar.
class WindowChromeCollapse extends StatefulWidget {
  const WindowChromeCollapse({super.key, required this.child});

  final Widget child;

  @override
  State<WindowChromeCollapse> createState() => _WindowChromeCollapseState();
}

class _WindowChromeCollapseState extends State<WindowChromeCollapse> {
  late final _portal = OverlayPortalController()..show();

  @override
  Widget build(BuildContext context) {
    final layout = WindowChromeScope.maybeLayoutOf(context);
    final reveal = layout?.reveal;
    if (TvScope.isActive(context)) return widget.child;
    final bool inlinePortal = layout?.inline == true && reveal != null;
    if (!inlinePortal) {
      // Keep the controller attached to one portal while the title-bar style
      // changes. The page child remains visible in classic and TV layouts,
      // while the persistent portal has no overlay content.
      return OverlayPortal(
        controller: _portal,
        overlayLocation: OverlayChildLocation.rootOverlay,
        overlayChildBuilder: (_) => const SizedBox.shrink(),
        child: widget.child,
      );
    }
    final WindowChromeScope activeLayout = layout!;
    final Animation<double> activeReveal = reveal;
    final bool routeCurrent = ModalRoute.isCurrentOf(context) ?? true;
    return OverlayPortal(
      controller: _portal,
      overlayLocation: OverlayChildLocation.rootOverlay,
      overlayChildBuilder: (context) => Positioned(
        top: kWindowChromeTop,
        left: 16,
        child: Offstage(
          offstage: !routeCurrent,
          child: Listener(
            onPointerDown: (event) =>
                activeLayout.controller.pointerDown(event.pointer),
            onPointerUp: (event) =>
                activeLayout.controller.pointerUp(event.pointer),
            onPointerCancel: (event) =>
                activeLayout.controller.pointerUp(event.pointer),
            child: AnimatedBuilder(
              animation: activeReveal,
              builder: (context, child) {
                final double progress = 1 - activeReveal.value;
                final bool active =
                    activeLayout.controller.playerPresented &&
                    progress > 0 &&
                    routeCurrent;
                return ExcludeFocus(
                  excluding: !active,
                  child: ExcludeSemantics(
                    excluding: !active,
                    child: IgnorePointer(
                      ignoring: !active,
                      child: Opacity(
                        opacity: progress.clamp(0.0, 1.0),
                        child: child,
                      ),
                    ),
                  ),
                );
              },
              // No `chromeTheme` here: the theme describes the capsule material,
              // and this command paints none. Wrapping it in that theme was how
              // the arrow ended up with the light chrome theme's near-black ink
              // on top of dark cover art — the page supplies its own adaptive
              // colour and a shadow for the glyph instead.
              child: SizedBox(
                width: kWindowChromeButtonWidth,
                height: kWindowChromeHeight,
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
      child: const SizedBox(width: kWindowChromeButtonWidth, height: 52),
    );
  }
}

class _WindowChromeButtonTheme extends StatelessWidget {
  const _WindowChromeButtonTheme({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // One hover language for everything the capsule paints: icon buttons on the
    // player's top bar and the text commands a settings page puts beside them
    // share the same fill, the same square corners and the same 40 dp band.
    WidgetStateProperty<Color?> fill(Color Function(double alpha) tint) =>
        WidgetStateProperty.resolveWith(
          (states) => tint(
            states.contains(WidgetState.pressed)
                ? .13
                : states.contains(WidgetState.hovered)
                ? .07
                : 0,
          ),
        );
    final foreground = WidgetStateProperty.resolveWith(
      (states) => scheme.onSurfaceVariant.withValues(
        alpha: states.contains(WidgetState.disabled) ? .4 : 1,
      ),
    );
    return TextButtonTheme(
      data: TextButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(
            Size(0, kWindowChromeHeight),
          ),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12),
          ),
          shape: const WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.zero),
          ),
          // Heavier than a page's text button: these commands sit on the window's
          // own chrome next to 18 dp window glyphs, and the regular label weight
          // read thin against them on a translucent band.
          textStyle: WidgetStatePropertyAll(
            (Theme.of(context).textTheme.labelLarge ?? const TextStyle())
                .copyWith(fontWeight: FontWeight.w600),
          ),
          foregroundColor: foreground,
          backgroundColor: fill(
            (alpha) => scheme.onSurface.withValues(alpha: alpha),
          ),
          overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        ),
      ),
      child: IconButtonTheme(
        data: IconButtonThemeData(
          style: ButtonStyle(
            fixedSize: const WidgetStatePropertyAll(
              Size(kWindowChromeButtonWidth, kWindowChromeHeight),
            ),
            minimumSize: const WidgetStatePropertyAll(Size.zero),
            maximumSize: const WidgetStatePropertyAll(
              Size(kWindowChromeButtonWidth, kWindowChromeHeight),
            ),
            iconSize: const WidgetStatePropertyAll(18),
            padding: const WidgetStatePropertyAll(EdgeInsets.zero),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.standard,
            shape: const WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: BorderRadius.zero),
            ),
            foregroundColor: foreground,
            backgroundColor: fill(
              (alpha) => scheme.onSurface.withValues(alpha: alpha),
            ),
            overlayColor: const WidgetStatePropertyAll(Colors.transparent),
          ),
        ),
        child: child,
      ),
    );
  }
}
