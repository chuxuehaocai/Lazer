import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../state/app_state.dart';
import '../visualizer/apple_like_waves_core.dart';

/// Apple-like audio capsules driven by the live playback clock.
///
/// The upstream component separates signal analysis from presentation. The app
/// keeps that boundary here as well. [SpectrumAnalyzer] owns the 2048-sample
/// FFT and envelope chain, while this widget advances the same capsule spring
/// from the current track position and playback state.
class AppleLikeWaves extends StatefulWidget {
  const AppleLikeWaves({
    super.key,
    required this.state,
    this.bandCount = 6,
    this.height = 26,
    this.color,
    this.reactivity = 1.0,
  });

  final AppState state;
  final int bandCount;
  final double height;
  final Color? color;
  final double reactivity;

  @override
  State<AppleLikeWaves> createState() => _AppleLikeWavesState();
}

class _AppleLikeWavesState extends State<AppleLikeWaves>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late SpectrumAnalyzer _analyzer;
  late CapsuleSpringFollower _follower;
  List<double> _positions = const <double>[];
  Duration? _lastElapsed;
  String? _trackId;
  int _trackSeed = 0;

  int get _count => math.max(1, widget.bandCount);

  @override
  void initState() {
    super.initState();
    _createSignalState();
    widget.state.addListener(_stateChanged);
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant AppleLikeWaves oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_stateChanged);
      widget.state.addListener(_stateChanged);
    }
    if (oldWidget.state != widget.state ||
        oldWidget.bandCount != widget.bandCount) {
      _createSignalState();
    }
    _syncTicker();
  }

  void _stateChanged() {
    if (!mounted) return;
    _syncTicker();
  }

  void _syncTicker() {
    final bool active =
        widget.state.current != null &&
        widget.state.playing &&
        widget.state.audioReady;
    if (active && !_ticker.isActive) {
      _ticker.start();
    } else if (!active && _ticker.isActive) {
      _ticker.stop();
      _lastElapsed = null;
    }
  }

  void _createSignalState() {
    _analyzer = SpectrumAnalyzer(
      bandCount: _count,
      reactivity: widget.reactivity,
    );
    _follower = CapsuleSpringFollower(
      count: _count,
      solver: CapsuleSpringSolver.fromDuration(
        TuningProfile.defaultProfile.spring.duration,
        dampingFraction: TuningProfile.defaultProfile.spring.damping,
      ),
    );
    _positions = List<double>.filled(_count, 0);
    _lastElapsed = null;
    _trackId = null;
    _trackSeed = 0;
  }

  void _onTick(Duration elapsed) {
    if (!mounted) return;
    final Duration? previous = _lastElapsed;
    _lastElapsed = elapsed;
    final double dt = previous == null
        ? 1.0 / 60.0
        : (elapsed - previous).inMicroseconds / Duration.microsecondsPerSecond;
    final double frameDt = dt.clamp(0.001, 0.1).toDouble();
    final AppState state = widget.state;
    final track = state.current;
    if (track?.id != _trackId) {
      _trackId = track?.id;
      _trackSeed = track == null
          ? 0
          : ((track.coverSeed * 31 + track.id.hashCode) & 0x7fffffff);
      _analyzer.reset();
      _follower.reset();
    }

    _analyzer.pushSamples(_samplesFor(state, frameDt));
    final List<double> targets = state.playing && track != null
        ? _analyzer.step(frameDt)
        : List<double>.filled(_count, 0);
    _follower.solver = state.playing
        ? CapsuleSpringSolver.fromDuration(
            TuningProfile.defaultProfile.spring.duration,
            dampingFraction: TuningProfile.defaultProfile.spring.damping,
          )
        : CapsuleSpringSolver.fromDuration(
            TuningProfile.defaultProfile.spring.pauseDuration,
            dampingFraction: TuningProfile.defaultProfile.spring.pauseDamping,
          );
    _positions = List<double>.of(_follower.step(targets: targets, dt: frameDt));
    setState(() {});
  }

  List<double> _samplesFor(AppState state, double dt) {
    final List<double> samples = List<double>.filled(256, 0);
    final track = state.current;
    if (track == null || !state.playing || !state.audioReady) return samples;

    final double start =
        state.precisePosition.inMicroseconds / Duration.microsecondsPerSecond;
    final int seed = _trackSeed;
    final double fundamental = 76.0 + seed % 86;
    final double tempo = 0.72 + (seed % 37) / 100.0;
    final double level = (state.volume * (0.72 + 0.28 * math.sin(start * 0.37)))
        .clamp(0.0, 1.0);
    for (int index = 0; index < samples.length; index++) {
      final double time = start + index / _analyzer.sampleRate;
      final double beat = math.max(0.0, math.sin(2 * math.pi * tempo * time));
      final double envelope = (0.24 + 0.76 * beat) * level;
      samples[index] =
          envelope *
          (0.52 * math.sin(2 * math.pi * fundamental * time) +
              0.30 * math.sin(2 * math.pi * fundamental * 2.01 * time) +
              0.18 * math.sin(2 * math.pi * fundamental * 4.03 * time));
    }
    return samples;
  }

  @override
  void dispose() {
    widget.state.removeListener(_stateChanged);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color ink =
        widget.color ??
        Theme.of(context).colorScheme.onSurface.withValues(alpha: .84);
    return SizedBox(
      key: const ValueKey<String>('apple-like-waves'),
      height: widget.height,
      width: double.infinity,
      child: ExcludeSemantics(
        child: CustomPaint(
          painter: _AppleLikeWavesPainter(
            positions: _positions,
            color: ink,
            widthExpansion: TuningProfile.defaultProfile.spring.widthExpansion,
          ),
        ),
      ),
    );
  }
}

class _AppleLikeWavesPainter extends CustomPainter {
  const _AppleLikeWavesPainter({
    required this.positions,
    required this.color,
    required this.widthExpansion,
  });

  final List<double> positions;
  final Color color;
  final double widthExpansion;

  @override
  void paint(Canvas canvas, Size size) {
    if (positions.isEmpty || size.isEmpty) return;
    const double spacing = 3.0;
    final double capsuleWidth = math.min(4.0, size.width / positions.length);
    final double totalWidth =
        positions.length * capsuleWidth +
        math.max(0, positions.length - 1) * spacing;
    final double originX = (size.width - totalWidth) * .5;
    final double centerY = size.height * .5;
    final double maxHeight = size.height * .9;
    final Paint paint = Paint()..color = color;

    for (int index = 0; index < positions.length; index++) {
      final double value = positions[index].clamp(0.0, 1.0).toDouble();
      final double height = capsuleWidth + (maxHeight - capsuleWidth) * value;
      final double width = capsuleWidth * (1 + widthExpansion * value);
      final double centerX =
          originX + index * (capsuleWidth + spacing) + capsuleWidth * .5;
      final RRect capsule = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(centerX, centerY),
          width: width,
          height: height,
        ),
        Radius.circular(width * .5),
      );
      canvas.drawRRect(capsule, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _AppleLikeWavesPainter oldDelegate) =>
      oldDelegate.positions != positions ||
      oldDelegate.color != color ||
      oldDelegate.widthExpansion != widthExpansion;
}
