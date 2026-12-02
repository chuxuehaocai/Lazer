import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// Outlined triangles rise behind the browsing surface. Only this painter
/// listens to the clock; playback controls and text never rebuild per tick.
class TriangleBackdrop extends StatefulWidget {
  const TriangleBackdrop({
    super.key,
    required this.color,
    required this.speed,
    required this.moving,
    this.header = false,
  });
  final Color color;
  final double speed;
  final bool moving;
  final bool header;

  @override
  State<TriangleBackdrop> createState() => _TriangleBackdropState();
}

class _TriangleBackdropState extends State<TriangleBackdrop>
    with SingleTickerProviderStateMixin {
  final _distance = ValueNotifier<double>(0);
  late final Ticker _ticker = createTicker(_advance);
  Duration _last = Duration.zero;
  bool _canMove = false;

  void _advance(Duration elapsed) {
    final dt = elapsed - _last;
    if (dt.inMicroseconds < 1000000 / 30) return;
    _last = elapsed;
    _distance.value +=
        widget.speed * dt.inMicroseconds / Duration.microsecondsPerSecond;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _canMove =
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(TriangleBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (_canMove && widget.moving) {
      if (!_ticker.isActive) {
        _last = Duration.zero;
        _ticker.start();
      }
    } else {
      _ticker.stop();
    }
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: CustomPaint(
      painter: widget.header
          ? _SliderHeaderPainter(widget.color, _distance)
          : _TrianglePainter(widget.color, _distance),
    ),
  );

  @override
  void dispose() {
    _ticker.dispose();
    _distance.dispose();
    super.dispose();
  }
}

/// One slider is the focal point. Its two end circles stay still so the eye
/// can follow the ball without motion behind the heading or the controls.
class _SliderHeaderPainter extends CustomPainter {
  _SliderHeaderPainter(this.color, this.distance) : super(repaint: distance);

  final Color color;
  final ValueNotifier<double> distance;
  static final _slider = Path()
    ..moveTo(39, 70)
    ..cubicTo(78, 70, 89, 26, 130, 26)
    ..cubicTo(150, 26, 166, 43, 184, 43);
  static final PathMetric _metric = _slider.computeMetrics().first;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width / 225, size.height / 94);
    canvas.save();
    canvas.translate(size.width - 225 * scale, (size.height - 94 * scale) / 2);
    canvas.scale(scale);
    final facets = Paint()..color = color.withValues(alpha: .11);
    for (final (x, y, side) in const [
      (12.0, 32.0, 8.0),
      (94.0, 80.0, 5.0),
      (202.0, 17.0, 10.0),
      (214.0, 68.0, 6.0),
    ]) {
      canvas.drawPath(
        Path()
          ..moveTo(x, y)
          ..relativeLineTo(side / 2, side * .866)
          ..relativeLineTo(-side, 0)
          ..close(),
        facets,
      );
    }
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 23
      ..color = color.withValues(alpha: .25);
    canvas.drawPath(_slider, stroke);
    stroke
      ..strokeWidth = 19
      ..color = color.withValues(alpha: .12);
    canvas.drawPath(_slider, stroke);
    stroke
      ..strokeWidth = 1.5
      ..color = color.withValues(alpha: .57);
    for (final end in const [Offset(39, 70), Offset(184, 43)]) {
      canvas.drawCircle(end, 8.4, stroke);
    }
    final leg = (distance.value % (2 * _metric.length)) / _metric.length;
    final along = (leg <= 1 ? leg : 2 - leg) * _metric.length;
    final ball = _metric.getTangentForOffset(along)!.position;
    canvas.drawCircle(ball, 6, Paint()..color = color.withValues(alpha: .88));
    canvas.drawCircle(
      ball,
      2,
      Paint()..color = Colors.white.withValues(alpha: .86),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SliderHeaderPainter old) =>
      old.color != color || old.distance != distance;
}

class _TrianglePainter extends CustomPainter {
  _TrianglePainter(this.color, this.distance) : super(repaint: distance);

  final Color color;
  final ValueNotifier<double> distance;

  // One stable field for resizing and reduced motion. The 100 px side,
  // equilateral geometry, horizontal density and speed distribution follow
  // TrianglesV2 in osu.Game. A faint fill helps the outlines on light surfaces.
  static final _particles = _seedParticles();
  static List<({double x, double phase, double speed})> _seedParticles() {
    final rng = math.Random(333);
    return List.generate(96, (_) {
      final z =
          math.sqrt(-2 * math.log(1 - rng.nextDouble())) *
          math.sin(2 * math.pi * rng.nextDouble());
      return (
        x: rng.nextDouble(),
        phase: rng.nextDouble(),
        speed: math.max(.5, .5 + .16 * z),
      );
    });
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    const side = 100.0;
    const height = side * .866;
    final span = size.height + height;
    final outline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = color.withValues(alpha: .18);
    final fill = Paint()..color = color.withValues(alpha: .035);
    final count = (size.width * .02).floor().clamp(1, _particles.length);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var i = 0; i < count; i++) {
      final particle = _particles[i];
      final x = particle.x * size.width;
      final y =
          (particle.phase * span - distance.value * particle.speed) % span -
          height;
      final path = Path()
        ..moveTo(x, y)
        ..lineTo(x + side / 2, y + height)
        ..lineTo(x - side / 2, y + height)
        ..close();
      canvas.drawPath(path, fill);
      canvas.drawPath(path, outline);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TrianglePainter old) =>
      old.color != color || old.distance != distance;
}
