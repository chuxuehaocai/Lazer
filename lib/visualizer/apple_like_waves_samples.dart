import 'dart:math' as math;
import 'dart:typed_data';

import '../audio/audio_engine.dart';

/// A reusable FFT window containing the newest mono PCM from the player.
class AnalysisSampleWindow {
  AnalysisSampleWindow({int windowSize = 2048})
    : assert(windowSize > 0),
      samples = Float32List(windowSize);

  final Float32List samples;
  int _count = 0;
  bool get usingRealSamples => _count > 0;
  int get realSampleCount => _count;

  /// Align short reads to the end of the window and discard stale audio when
  /// the tap goes away. A full window of digital silence is a successful read.
  bool pull(AnalysisSampleSource? source) {
    final count = source != null && source.hasAnalysisSamples
        ? source.readAnalysisSamples(samples)
        : 0;
    if (count <= 0) {
      if (_count != 0) samples.fillRange(0, samples.length, 0);
      _count = 0;
      return false;
    }
    _count = math.min(count, samples.length);
    final offset = samples.length - _count;
    if (offset > 0) {
      samples.setRange(offset, samples.length, samples);
      samples.fillRange(0, offset, 0);
    }
    return true;
  }
}
