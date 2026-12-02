import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../audio/audio_engine.dart';
import '../state/app_state.dart';
import '../visualizer/apple_like_waves_core.dart';
import '../visualizer/apple_like_waves_samples.dart';

/// Apple-like audio capsules driven by the live playback clock.
///
/// Displays attached to the same playback state share a 2048-sample FFT for
/// each animation frame. Each display runs its own [SpectrumBands] envelope
/// and capsule springs for its requested band count.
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
  /// Engines that publish PCM report the rate used to map FFT bins to bands.
  static const double defaultSampleRate = 48000;

  @override
  State<AppleLikeWaves> createState() => _AppleLikeWavesState();
}

/// One input window for all visible waveforms following an AppState.
class _PlaybackSpectrum {
  static final _byState = Expando<_PlaybackSpectrum>();

  static _PlaybackSpectrum acquire(AppState state) {
    final spectrum = _byState[state] ??= _PlaybackSpectrum();
    spectrum._readers++;
    return spectrum;
  }

  final _window = AnalysisSampleWindow(windowSize: SpectrumBands.fftSize);
  final _fft = RealFFT(SpectrumBands.fftSize);
  CircularBuffer? _syntheticHistory;
  AudioEngine? _engine;
  String? trackId;
  double sampleRate = AppleLikeWaves.defaultSampleRate;
  int revision = 0;
  int _readers = 0;
  List<double>? _magnitudes;

  void release() {
    if (--_readers == 0) {
      _magnitudes = null;
      _syntheticHistory = null;
      _engine = null;
    }
  }

  void _endFrame(Duration _) => _magnitudes = null;

  List<double> read(AppState state) {
    final track = state.current!;
    final engine = state.audioEngine;
    final source = engine is AnalysisSampleSource
        ? engine as AnalysisSampleSource
        : null;
    final reportedRate = source?.analysisSampleRate ?? 0.0;
    final rate = reportedRate.isFinite && reportedRate > 0.5
        ? math.max(1.0, reportedRate)
        : AppleLikeWaves.defaultSampleRate;
    final inputChanged =
        !identical(engine, _engine) ||
        track.id != trackId ||
        rate != sampleRate;
    final cached = _magnitudes;
    if (!inputChanged && cached != null) return cached;

    final wasReal = _window.usingRealSamples;
    final real = _window.pull(source);
    if (inputChanged || real != wasReal) {
      _engine = engine;
      trackId = track.id;
      sampleRate = rate;
      _syntheticHistory = null;
      revision++;
    }
    final List<double> samples;
    if (real) {
      samples = _window.samples;
    } else {
      _window.fillSynthetic(
        startSeconds:
            state.precisePosition.inMicroseconds /
            Duration.microsecondsPerSecond,
        sampleRate: rate,
        seed: (track.coverSeed * 31 + track.id.hashCode) & 0x7fffffff,
        level: state.volume,
      );
      final history = _syntheticHistory ??= CircularBuffer(
        SpectrumBands.fftSize,
      );
      history.push(_window.samples);
      samples = history.snapshot();
    }
    // Tickers have individual elapsed clocks. Expire at the frame boundary,
    // even when two consecutive frames have the same reported timestamp.
    if (cached == null) {
      SchedulerBinding.instance.addPostFrameCallback(_endFrame);
    }
    return _magnitudes = _fft.computeMagnitudes(samples);
  }
}

enum _WavePhase { idle, playing, settling }

class _AppleLikeWavesState extends State<AppleLikeWaves>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static final SpringSettings _spring = TuningProfile.defaultProfile.spring;
  static final CapsuleSpringSolver _playSpring =
      CapsuleSpringSolver.fromDuration(
        _spring.duration,
        dampingFraction: _spring.damping,
      );
  static final CapsuleSpringSolver _pauseSpring =
      CapsuleSpringSolver.fromDuration(
        _spring.pauseDuration,
        dampingFraction: _spring.pauseDamping,
      );

  late final Ticker _ticker;
  final _repaint = _WaveRepaint();
  _PlaybackSpectrum? _spectrum;
  SpectrumBands? _bands;
  int _inputRevision = -1;
  late CapsuleSpringFollower _follower;
  late List<double> _resting;
  _WavePhase _phase = _WavePhase.idle;
  bool _motionEnabled = false;
  Duration? _lastElapsed;
  late final _pauseClock = WidgetsBinding.instance.samplingClock.stopwatch();
  String? _trackId;

  int get _count => math.max(1, widget.bandCount);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _createSignalState();
    widget.state.addListener(_syncTicker);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motionEnabled =
        TickerMode.valuesOf(context).enabled &&
        Visibility.of(context) &&
        !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    _syncTicker();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _syncTicker();

  @override
  void didUpdateWidget(covariant AppleLikeWaves oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_syncTicker);
      widget.state.addListener(_syncTicker);
    }
    if (oldWidget.state != widget.state ||
        oldWidget.bandCount != widget.bandCount) {
      _createSignalState();
    } else if (oldWidget.reactivity != widget.reactivity) {
      _bands?.reactivity = math.max(0.0, widget.reactivity);
    }
    _syncTicker();
  }

  void _stopReading() {
    _spectrum?.release();
    _spectrum = null;
  }

  void _syncTicker() {
    if (!_motionEnabled || !WidgetsBinding.instance.framesEnabled) {
      if (_phase != _WavePhase.idle) _finishAtRest();
      return;
    }
    final AppState state = widget.state;
    if (state.current != null && state.playing && state.audioReady) {
      if (_phase == _WavePhase.playing) return;
      _phase = _WavePhase.playing;
      _spectrum = _PlaybackSpectrum.acquire(state);
      _inputRevision = -1;
      _follower.solver = _playSpring;
      _lastElapsed = null;
      if (!_ticker.isActive) _ticker.start();
    } else if (_phase == _WavePhase.playing) {
      // The sample tap goes idle immediately. The same spring keeps its last
      // position and velocity until it reaches rest or playback resumes.
      _stopReading();
      _phase = _WavePhase.settling;
      _follower.solver = _pauseSpring;
      _pauseClock
        ..reset()
        ..start();
    }
  }

  void _finishAtRest() {
    _stopReading();
    _ticker.stop();
    _phase = _WavePhase.idle;
    _lastElapsed = null;
    _follower.reset();
    _repaint.changed();
  }

  void _createSignalState() {
    _stopReading();
    _bands = null;
    _ticker.stop();
    _phase = _WavePhase.idle;
    _follower = CapsuleSpringFollower(count: _count, solver: _playSpring);
    _resting = List<double>.filled(_count, 0);
    _lastElapsed = null;
    _trackId = null;
  }

  void _onTick(Duration elapsed) {
    // audioReady also reflects the engine's current readiness between notices.
    _syncTicker();
    if (_phase == _WavePhase.idle) return;
    final Duration? previous = _lastElapsed;
    _lastElapsed = elapsed;
    double dt = previous == null
        ? 0
        : (elapsed - previous).inMicroseconds / Duration.microsecondsPerSecond;

    if (_phase == _WavePhase.settling) {
      // A pause can arrive near the end of a long gap between frames. Only
      // the part after the pause belongs to the returning spring.
      if (_pauseClock.isRunning) {
        _pauseClock.stop();
        final sincePause =
            _pauseClock.elapsedMicroseconds /
            Duration.microsecondsPerSecond /
            timeDilation;
        dt = math.min(dt, sincePause);
      }
      _follower.step(targets: _resting, dt: dt, limitFrameGap: false);
      if (_follower.isSettled(_resting)) {
        _finishAtRest();
        return;
      }
    } else {
      final spectrum = _spectrum!;
      final magnitudes = spectrum.read(widget.state);
      var bands = _bands;
      if (bands == null || bands.sampleRate != spectrum.sampleRate) {
        _bands = bands = SpectrumBands(
          bandCount: _count,
          sampleRate: spectrum.sampleRate,
          reactivity: widget.reactivity,
        );
      } else if (_inputRevision != spectrum.revision) {
        bands.reset();
      }
      _inputRevision = spectrum.revision;
      if (_trackId != spectrum.trackId) {
        _trackId = spectrum.trackId;
        _follower.reset();
      }
      final double frameDt = previous == null ? 1 / 60 : dt.clamp(0.001, 0.1);
      _follower.step(
        targets: bands.stepMagnitudes(magnitudes, frameDt),
        dt: frameDt,
      );
    }
    _repaint.changed();
  }

  @override
  void dispose() {
    _stopReading();
    WidgetsBinding.instance.removeObserver(this);
    widget.state.removeListener(_syncTicker);
    _ticker.dispose();
    _repaint.dispose();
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
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _AppleLikeWavesPainter(
              repaint: _repaint,
              follower: _follower,
              color: ink,
              widthExpansion: _spring.widthExpansion,
            ),
          ),
        ),
      ),
    );
  }
}

class _WaveRepaint extends ChangeNotifier {
  void changed() => notifyListeners();
}

class _AppleLikeWavesPainter extends CustomPainter {
  const _AppleLikeWavesPainter({
    required super.repaint,
    required this.follower,
    required this.color,
    required this.widthExpansion,
  });

  final CapsuleSpringFollower follower;
  final Color color;
  final double widthExpansion;

  @override
  void paint(Canvas canvas, Size size) {
    final positions = follower.positions;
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
      oldDelegate.follower != follower ||
      oldDelegate.color != color ||
      oldDelegate.widthExpansion != widthExpansion;
}
