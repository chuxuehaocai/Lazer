// Sample selection for the Apple Like Waves visualizer.
//
// The presentation layer (`apple_like_waves.dart`) owns the ticker and the
// painter; `apple_like_waves_core.dart` owns the FFT and the capsule springs.
// What sits between them is this file: which 2048 samples one frame analyses.
//
// That decision is worth isolating because it has two very different answers.
// An engine that owns its decoder publishes the block it just processed, and
// those are the samples the listener actually hears. An engine whose decoder
// lives inside the platform has no tap at all, and the component still has to
// move. Keeping both paths in one named place — with the synthetic one called
// `fillSynthetic` rather than a sine wave smuggled into the analyser — is what
// keeps a decoration from passing itself off as a measurement.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../audio/audio_engine.dart';

/// Picks the PCM window one visualizer frame analyses.
///
/// Both buffers are allocated once and reused: a frame loop must not hand the
/// analyser a fresh list sixty times a second.
class AnalysisSampleWindow {
  AnalysisSampleWindow({this.windowSize = 2048, this.syntheticLength = 256})
    : assert(windowSize > 0, 'windowSize must be positive'),
      assert(syntheticLength > 0, 'syntheticLength must be positive'),
      _real = Float64List(windowSize),
      _synthetic = Float64List(syntheticLength),
      _scratch = Float32List(windowSize);

  /// Samples per analysed window: the size [SpectrumAnalyzer] runs its FFT on.
  final int windowSize;

  /// Length of the decorative fallback window.
  ///
  /// Only the fallback is this short: it is a generated tone, so the analyser's
  /// ring buffer carries it, while real PCM arrives as a complete window.
  final int syntheticLength;

  /// Reused window of engine PCM.
  final Float64List _real;

  /// Reused window of generated samples.
  final Float64List _synthetic;

  /// Reused destination for the engine's float32 copy.
  final Float32List _scratch;

  bool _usingReal = false;
  int _readCount = 0;

  /// The window to pass to `SpectrumAnalyzer.pushSamples`.
  ///
  /// Valid until the next [pull] or [fillSynthetic]; the contents are
  /// overwritten in place.
  List<double> get samples => _usingReal ? _real : _synthetic;

  /// Whether [samples] carries engine PCM rather than the decorative shape.
  bool get usingRealSamples => _usingReal;

  /// Engine samples in the current window, or 0 while the fallback is in use.
  int get realSampleCount => _usingReal ? _readCount : 0;

  /// Reads the newest engine window into [samples].
  ///
  /// Returns true when [source] supplied PCM. False means the caller must fill
  /// the fallback with [fillSynthetic]; a source that reports a full window of
  /// zeros is real silence and returns true, which is how a quiet passage stays
  /// distinguishable from an engine that cannot publish samples at all.
  bool pull(AnalysisSampleSource? source) {
    _usingReal = false;
    _readCount = 0;
    if (source == null || !source.hasAnalysisSamples) return false;
    final int count = source.readAnalysisSamples(_scratch);
    if (count <= 0) return false;
    final int limit = math.min(count, windowSize);
    // A window that is not full yet describes the most recent samples, so it
    // belongs at the end of the array: the FFT's last bin is the newest audio.
    final int offset = windowSize - limit;
    _real.fillRange(0, offset, 0);
    for (int index = 0; index < limit; index++) {
      _real[offset + index] = _scratch[index];
    }
    _readCount = limit;
    _usingReal = true;
    return true;
  }

  /// Fills the fallback window with the decorative shape this component has
  /// always drawn.
  ///
  /// A beat-modulated three-partial tone whose pitch follows the track and whose
  /// level follows the volume: it looks like the reference component in the
  /// places this app cannot analyse, and it is generated here rather than played,
  /// so it says nothing about the audio. Callers reach it only after [pull]
  /// reported that the engine had nothing to give.
  void fillSynthetic({
    required double startSeconds,
    required double sampleRate,
    required int seed,
    required double level,
  }) {
    _usingReal = false;
    _readCount = 0;
    final double rate = sampleRate.isFinite && sampleRate > 0
        ? sampleRate
        : 48000.0;
    final double start = startSeconds.isFinite ? startSeconds : 0.0;
    final double fundamental = 76.0 + seed % 86;
    final double tempo = 0.72 + (seed % 37) / 100.0;
    final double gain = level.clamp(0.0, 1.0).toDouble();
    for (int index = 0; index < syntheticLength; index++) {
      final double time = start + index / rate;
      final double beat = math.max(0.0, math.sin(2 * math.pi * tempo * time));
      final double envelope = (0.24 + 0.76 * beat) * gain;
      _synthetic[index] =
          envelope *
          (0.52 * math.sin(2 * math.pi * fundamental * time) +
              0.30 * math.sin(2 * math.pi * fundamental * 2.01 * time) +
              0.18 * math.sin(2 * math.pi * fundamental * 4.03 * time));
    }
  }

  /// Forgets the last window, so the next frame starts from a clean state.
  void reset() {
    _usingReal = false;
    _readCount = 0;
  }
}
