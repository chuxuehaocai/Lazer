import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../state/app_state.dart';

/// Presents terminal playback failures independently of the developer console.
/// Place around the Navigator child in MaterialApp.builder.
class PlaybackErrorHost extends StatefulWidget {
  const PlaybackErrorHost({
    super.key,
    required this.state,
    required this.navigatorKey,
    required this.child,
  });

  final AppState state;
  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  State<PlaybackErrorHost> createState() => _PlaybackErrorHostState();
}

class _PlaybackErrorHostState extends State<PlaybackErrorHost> {
  DialogRoute<bool>? _route;
  PlaybackFailureEvent? _shown;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_changed);
    _changed(); // Bootstrap may already have parked the restored queue.
  }

  @override
  void didUpdateWidget(PlaybackErrorHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_changed);
      widget.state.addListener(_changed);
    }
    _changed();
  }

  void _changed() {
    if (_scheduled || !mounted) return;
    if (identical(widget.state.playbackFailure, _shown) &&
        (_route == null ||
            _route!.navigator == widget.navigatorKey.currentState)) {
      return;
    }
    _scheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final event = widget.state.playbackFailure;
      final navigator = widget.navigatorKey.currentState;
      final route = _route;
      if (route != null) {
        if (!identical(event, _shown) || route.navigator != navigator) {
          // Never pop an unrelated route that opened above our dialog.
          _remove(route);
        }
        return;
      }
      if (event != null && navigator != null && navigator.mounted) {
        unawaited(_present(navigator, widget.state, event));
      } else if (event != null) {
        // Wait for the next real frame (e.g. localization becoming ready).
        // Do not pump frames indefinitely while there is no navigator.
        binding.addPostFrameCallback((_) {
          if (mounted) _changed();
        });
      }
    });
    binding.ensureVisualUpdate();
  }

  static void _remove(DialogRoute<bool> route) {
    final navigator = route.navigator;
    if (navigator != null && navigator.mounted && route.isActive) {
      navigator.removeRoute(route);
    }
  }

  Future<void> _present(
    NavigatorState navigator,
    AppState owner,
    PlaybackFailureEvent event,
  ) async {
    late final DialogRoute<bool> route;
    void respond(bool retry) {
      if (!mounted ||
          !identical(_route, route) ||
          !route.isCurrent ||
          !identical(widget.state, owner) ||
          !identical(owner.playbackFailure, event)) {
        return;
      }
      navigator.pop(retry);
    }

    route = DialogRoute<bool>(
      context: navigator.context,
      builder: (context) => AlertDialog(
        key: const ValueKey('playback-error-dialog'),
        title: Text(context.tr('播放失败')),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (event.trackTitle.isNotEmpty) ...[
              Text(
                event.trackTitle,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
            ],
            Text(context.tr(event.message)),
            if (event.httpStatus case final status?) ...[
              const SizedBox(height: 8),
              Text(
                context
                    .tr('HTTP 状态：{status}')
                    .replaceAll('{status}', '$status'),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey('playback-error-dismiss'),
            onPressed: () => respond(false),
            child: Text(context.tr('关闭')),
          ),
          FilledButton(
            key: const ValueKey('playback-error-retry'),
            onPressed: () => respond(true),
            child: Text(context.tr('重试')),
          ),
        ],
      ),
    );
    _shown = event;
    _route = route;
    final retry = await navigator.push(route);
    if (mounted &&
        identical(widget.state, owner) &&
        identical(widget.navigatorKey.currentState, navigator) &&
        identical(owner.playbackFailure, event)) {
      if (retry == true) {
        unawaited(owner.retryPlayback(event));
      } else {
        owner.clearPlaybackError(
          event,
        ); // Includes Escape, Back and the barrier.
      }
    }
    // The popped route can still be painting its reverse transition. Wait for
    // its overlay entries to leave before presenting a newer occurrence.
    await route.completed;
    if (!mounted) return;
    _route = null;
    _shown = null;
    _changed();
  }

  @override
  void dispose() {
    widget.state.removeListener(_changed);
    final route = _route;
    if (route != null) {
      // A replacement builder may keep the navigator. Remove exactly our own
      // route after teardown, outside the navigator's build lock.
      WidgetsBinding.instance.addPostFrameCallback((_) => _remove(route));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
