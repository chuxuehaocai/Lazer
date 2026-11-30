import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../audio/audio_engine.dart';
import '../state/app_state.dart';
import '../visualizer/apple_like_waves_core.dart';
import '../visualizer/apple_like_waves_samples.dart';

/// Apple-like audio capsules driven by the live playback clock.
///
/// The upstream component separates signal analysis from presentation. The app
/// keeps that boundary here as well. [SpectrumAnalyzer] owns the 2048-sample
/// FFT and envelope chain, while this widget advances the same capsule spring
/// from the current track and playback state.
///
/// The analysed window is the engine's own PCM whenever an engine can publish
/// it ([AnalysisSampleSource]): the native `lazer-audio` session taps the block
/// it has just processed, so the capsules follow what the listener hears. An
/// engine whose decoder lives inside the platform (`just_audio`, media_kit,
/// `mpv`), and a native session running bit-perfect/DoP/native DSD, publish
/// nothing; only then does [AnalysisSampleWindow.fillSynthetic] supply the
/// decorative shape, which is generated and never presented as a measurement.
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

  /// Sample rate assumed when no engine reports one.
  ///
  /// Engines that publish PCM report the rate they negotiated, and the FFT is
  /// rebuilt for it; this is the fallback for the synthetic path only.
  static const double defaultSampleRate = 48000;

  @override
  State<AppleLikeWaves> createState() => _AppleLikeWavesState();
}

class _AppleLikeWavesState extends State<AppleLikeWaves>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late SpectrumAnalyzer _analyzer;
  late CapsuleSpringFollower _follower;
  final AnalysisSampleWindow _window = AnalysisSampleWindow();
  double _sampleRate = AppleLikeWaves.defaultSampleRate;
  List<double> _positions = const <double>[];
  Duration? _lastElapsed;
  String? _trackId;
  int _trackSeed = 0;

  int get _count => math.max(1, widget.bandCount);

  /// The engine's PCM tap, when this launch has one. The app's engine surface is
  /// engine-agnostic, so the capability is asked for rather than assumed.
  AnalysisSampleSource? get _sampleSource {
    final AudioEngine? engine = widget.state.audioEngine;
    return engine is AnalysisSampleSource
        ? engine as AnalysisSampleSource
        : null;
  }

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
      _settle();
    }
  }

  /// Parks every capsule at its resting height.
  ///
  /// Without this a paused track keeps painting the last frame it animated, so
  /// the header of a list would show a frozen song. The rebuild is skipped while
  /// the framework is already building this widget (`didUpdateWidget`), because
  /// that frame repaints it anyway and `setState` is not allowed there.
  void _settle() {
    _analyzer.reset();
    _follower.reset();
    _window.reset();
    _lastElapsed = null;
    if (_positions.every((double value) => value == 0)) return;
    _positions = List<double>.filled(_count, 0);
    if (!mounted ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks) {
      return;
    }
    setState(() {});
  }

  /// The clock rate of the samples about to be analysed.
  double get _reportedSampleRate {
    final double rate = _sampleSource?.analysisSampleRate ?? 0;
    return rate.isFinite && rate > 0.5
        ? rate
        : AppleLikeWaves.defaultSampleRate;
  }

  /// Rebuilds the analyser when the engine negotiated a different clock.
  ///
  /// Band edges are frequencies but the FFT works in bins, and the bin width is
  /// `rate / 2048`: analysing a 44.1 kHz stream at an assumed 48 kHz moves every
  /// capsule to the wrong frequency. The cost is one frame of spring state at a
  /// track boundary, where the waveform restarts anyway.
  void _syncSampleRate() {
    final double rate = _reportedSampleRate;
    if ((rate - _sampleRate).abs() < 0.5) return;
    _sampleRate = rate;
    _analyzer = SpectrumAnalyzer(
      bandCount: _count,
      sampleRate: rate,
      reactivity: widget.reactivity,
    );
  }

  void _createSignalState() {
    // A different [AppState] can mean a different engine, and therefore a
    // different clock: pick the rate up before the analyser is built.
    _sampleRate = _reportedSampleRate;
    _analyzer = SpectrumAnalyzer(
      bandCount: _count,
      sampleRate: _sampleRate,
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
    _window.reset();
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

    _syncSampleRate();
    _analyzer.pushSamples(_samplesFor(state));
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

  /// The PCM window for this frame: engine samples first, decorative shape last.
  List<double> _samplesFor(AppState state) {
    if (_window.pull(_sampleSource)) return _window.samples;
    final track = state.current;
    final bool audible = track != null && state.playing && state.audioReady;
    _window.fillSynthetic(
      startSeconds: audible
          ? state.precisePosition.inMicroseconds /
                Duration.microsecondsPerSecond
          : 0,
      sampleRate: _sampleRate,
      seed: _trackSeed,
      level: audible ? state.volume : 0,
    );
    return _window.samples;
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
