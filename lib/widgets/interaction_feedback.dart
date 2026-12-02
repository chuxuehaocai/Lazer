import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;

import '../animation/apple_spring.dart';
import '../theme/lazer_theme.dart';

/// Haptic or click feedback with an optional detent/boundary emphasis.
typedef FeedbackCallback = Future<void> Function({bool detent, bool boundary});

/// Supplies feedback preferences without listening to raw pointer events.
class InteractionFeedback extends InheritedWidget {
  const InteractionFeedback({
    super.key,
    required this.feedback,
    required super.child,
  });

  /// Kept as a callback so chrome widgets do not depend on the native app
  /// state graph.
  final FeedbackCallback feedback;
  static FeedbackCallback? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<InteractionFeedback>()?.feedback;
  @override
  bool updateShouldNotify(InteractionFeedback oldWidget) => false;
}

VoidCallback? feedbackAction(BuildContext context, VoidCallback? action) {
  if (action == null) return null;
  return () {
    final feedback = InteractionFeedback.of(context);
    if (feedback != null) unawaited(feedback());
    action();
  };
}

/// Spring feedback driven by the control's own gesture and keyboard state.
/// No extra recognizer is added, so a scroll cancellation, disabled control,
/// focus action or semantic activation keeps the underlying Material behavior.
class SpringPress extends StatefulWidget {
  const SpringPress({super.key, required this.builder, this.pressedScale = .97})
    : assert(pressedScale > 0 && pressedScale <= 1);

  final Widget Function(BuildContext context, WidgetStatesController states)
  builder;
  final double pressedScale;

  @override
  State<SpringPress> createState() => _SpringPressState();
}

class _SpringPressState extends State<SpringPress>
    with TickerProviderStateMixin {
  final WidgetStatesController _states = WidgetStatesController();
  late final AnimationController _press = AnimationController.unbounded(
    vsync: this,
    value: 0,
  );
  bool _reduceMotion = false;
  bool _pressed = false;
  bool _hovered = false;
  late final AnimationController _highlight = AnimationController(vsync: this);
  late LazerThemeTokens _skin;
  bool _retargetScheduled = false;

  @override
  void initState() {
    super.initState();
    _states.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _skin = LazerThemeTokens.of(context);
    _reduceMotion =
        MediaQuery.disableAnimationsOf(context) || !_skin.springControls;
    if (_reduceMotion) _press.value = 0;
    if (_reduceMotion || !_skin.motion.containsKey(SkinMotionRole.hoverRest)) {
      _highlight.value = 0;
    }
  }

  void _changed() {
    // Material may update disabled/selected state while it builds. Defer a
    // retarget from that phase so no ancestor is dirtied during child build.
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_retargetScheduled) return;
      _retargetScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _retargetScheduled = false;
        if (mounted) _retarget();
      });
      return;
    }
    _retarget();
  }

  void _retarget() {
    final states = _states.value;
    final enabled = !states.contains(WidgetState.disabled);
    final pressed = enabled && states.contains(WidgetState.pressed);
    final hovered = enabled && states.contains(WidgetState.hovered);
    if (pressed != _pressed) {
      _pressed = pressed;
      final step =
          _skin.motion[pressed ? SkinMotionRole.press : SkinMotionRole.release];
      final target = pressed && !_reduceMotion ? 1.0 : 0.0;
      if (!_reduceMotion && step != null) {
        _press.animateTo(
          target,
          duration: MotionTiming.scale(step.duration),
          curve: step.easing.curve,
        );
      } else {
        _press.springTo(
          target,
          spring: AppleSpring.responsive,
          reduceMotion: _reduceMotion,
        );
      }
    }
    if (hovered != _hovered) {
      _hovered = hovered;
      _animateHover(hovered);
    }
  }

  void _animateHover(bool hover) {
    final steps = _skin.motion;
    final first =
        steps[hover ? SkinMotionRole.hoverPeak : SkinMotionRole.hoverExit];
    final rest = steps[SkinMotionRole.hoverRest];
    if (_reduceMotion || first == null || rest == null) {
      _highlight.value = 0;
      return;
    }
    _highlight.animateWith(
      SkinMotionSimulation(
        _highlight.value,
        first.target,
        first,
        then: hover ? rest : null,
      ),
    );
  }

  @override
  void dispose() {
    _states.removeListener(_changed);
    _states.dispose();
    _highlight.dispose();
    _press.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([_press, _highlight]),
    child: widget.builder(context, _states),
    builder: (context, child) => Transform.scale(
      scale:
          1 -
          (1 -
                  (_skin.motion[SkinMotionRole.press]?.target ??
                      widget.pressedScale)) *
              _press.value,
      // Keep the original target reachable throughout the visual compression.
      transformHitTests: false,
      child: !_skin.motion.containsKey(SkinMotionRole.hoverRest)
          ? child
          : DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: ShapeDecoration(
                color: Colors.white.withValues(
                  alpha: _highlight.value.clamp(0.0, 1.0),
                ),
                shape:
                    _skin.cutShape ??
                    RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(_skin.controlRadius),
                    ),
              ),
              child: child,
            ),
    ),
  );
}
