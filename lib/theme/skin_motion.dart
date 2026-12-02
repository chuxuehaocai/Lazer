import 'dart:math' as math;

import 'package:flutter/animation.dart';

import '../animation/apple_spring.dart';

/// Timed transforms offered by a skin. Each role bounds its endpoint so a
/// malformed theme cannot hide a control or move it outside its hit target.
enum SkinMotionRole {
  press(.75, 1),
  release(1, 1),
  hoverPeak(0, .5),
  hoverRest(0, .5),
  hoverExit(0, 0),
  menuWidth(1, 1.6),
  pageFade(1, 1);

  const SkinMotionRole(this.min, this.max);
  final double min;
  final double max;
}

class _OutQuint extends Curve {
  const _OutQuint();

  @override
  double transformInternal(double t) => 1 - math.pow(1 - t, 5).toDouble();
}

class _OutElastic extends Curve {
  const _OutElastic();

  // The endpoint correction is used by osu-framework's DefaultEasingFunction.
  @override
  double transformInternal(double t) =>
      1 - math.pow(2, -10 * t) * math.cos(2 * math.pi * t / .3) - t / 2048;
}

enum SkinEasing {
  linear(Curves.linear),
  outQuint(_OutQuint()),
  outElastic(_OutElastic());

  const SkinEasing(this.curve);
  final Curve curve;
}

class SkinMotionStep {
  const SkinMotionStep(this.target, this.duration, this.easing);

  final double target;
  final Duration duration;
  final SkinEasing easing;

  Map<String, Object> toJson() => {
    'to': target,
    'ms': duration.inMilliseconds,
    'curve': easing.name,
  };

  static Map<SkinMotionRole, SkinMotionStep> parse(Object? raw) {
    if (raw is! Map) return const {};
    final steps = <SkinMotionRole, SkinMotionStep>{};
    for (final role in SkinMotionRole.values) {
      final spec = raw[role.name];
      if (spec is! Map) continue;
      final ms = spec['ms'];
      final to = spec['to'] ?? role.max;
      final easing = SkinEasing.values
          .where((e) => e.name == spec['curve'])
          .firstOrNull;
      if (ms is! num ||
          !ms.isFinite ||
          to is! num ||
          !to.isFinite ||
          easing == null ||
          (role == SkinMotionRole.pageFade &&
              easing == SkinEasing.outElastic)) {
        continue;
      }
      steps[role] = SkinMotionStep(
        to.clamp(role.min, role.max).toDouble(),
        Duration(milliseconds: ms.clamp(1, 4000).round()),
        easing,
      );
    }
    return Map.unmodifiable(steps);
  }
}

/// Sample both stages on one clock. A long frame that crosses the peak must
/// immediately show the correct point on the settling curve.
class SkinMotionSimulation extends Simulation {
  SkinMotionSimulation(this.from, this.to, this.step, {this.then})
    : seconds = _seconds(step),
      tailSeconds = then == null ? 0 : _seconds(then);

  final double from, to, seconds, tailSeconds;
  final SkinMotionStep step;
  final SkinMotionStep? then;

  static double _seconds(SkinMotionStep step) =>
      MotionTiming.scale(step.duration).inMicroseconds /
      Duration.microsecondsPerSecond;

  @override
  double x(double time) {
    final tail = then;
    if (time > seconds && tail != null) {
      final t = ((time - seconds) / tailSeconds).clamp(0.0, 1.0);
      return to + (tail.target - to) * tail.easing.curve.transform(t);
    }
    final t = (time / seconds).clamp(0.0, 1.0);
    return from + (to - from) * step.easing.curve.transform(t);
  }

  @override
  double dx(double time) => (x(time + .0001) - x(time)) / .0001;

  @override
  bool isDone(double time) => time >= seconds + tailSeconds;
}
