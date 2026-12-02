import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/visualizer/apple_like_waves_core.dart';
import 'package:lazer_nextgen/visualizer/apple_like_waves_samples.dart';

/// An engine that publishes a tone: the shape the native session reports.
class _ToneSource with AnalysisSampleSource {
  _ToneSource({this.frequency = 1000, this.rate = 44100, this.amplitude = .5});

  final double frequency;
  final double rate;
  final double amplitude;
  int reads = 0;

  @override
  bool get hasAnalysisSamples => true;

  @override
  double get analysisSampleRate => rate;

  @override
  int readAnalysisSamples(Float32List out) {
    reads++;
    final int count = math.min(out.length, 2048);
    for (int index = 0; index < count; index++) {
      out[index] = amplitude * math.sin(2 * math.pi * frequency * index / rate);
    }
    return count;
  }
}

/// An engine that is open but has nothing to publish from its DSP chain.
class _EmptySource with AnalysisSampleSource {
  @override
  bool get hasAnalysisSamples => true;
}

List<double> _bands(List<double> window, {required double sampleRate}) {
  final SpectrumAnalyzer analyzer = SpectrumAnalyzer(
    sampleRate: sampleRate,
    reactivity: 1,
  );
  List<double> bands = const <double>[];
  // The envelope chain keeps history; a few frames make it settle so the
  // assertion reads the steady state of that window rather than its attack.
  for (int frame = 0; frame < 12; frame++) {
    analyzer.pushSamples(window);
    bands = analyzer.step(1 / 60);
  }
  return bands;
}

int _peakBand(List<double> bands) {
  int peak = 0;
  for (int index = 1; index < bands.length; index++) {
    if (bands[index] > bands[peak]) peak = index;
  }
  return peak;
}

void main() {
  group('real PCM window', () {
    test('takes the engine samples and pads a short window at the front', () {
      final window = AnalysisSampleWindow(windowSize: 8);
      final source = _ToneSource(frequency: 500, rate: 44100, amplitude: .25);
      expect(window.pull(source), isTrue);
      expect(window.usingRealSamples, isTrue);
      expect(window.realSampleCount, 8);
      expect(window.samples, hasLength(8));
      expect(
        window.samples.last,
        closeTo(
          source.amplitude * math.sin(2 * math.pi * 500 * 7 / 44100),
          1e-6,
        ),
      );
      expect(source.reads, 1);
    });

    test('a short read is left-padded with silence', () {
      final window = AnalysisSampleWindow(windowSize: 8);
      final partial = _PartialSource(<double>[1, 2, 3]);
      expect(window.pull(partial), isTrue);
      expect(window.samples, <double>[0, 0, 0, 0, 0, 1, 2, 3]);
    });

    test('losing a source clears the last samples', () {
      final window = AnalysisSampleWindow(windowSize: 8);
      for (final source in [null, _EmptySource()]) {
        expect(window.pull(_PartialSource([1, 2, 3])), isTrue);
        expect(window.pull(source), isFalse);
        expect(window.realSampleCount, 0);
        expect(window.samples, List<double>.filled(8, 0));
      }
    });

    test('real silence is still real samples, not a fallback', () {
      final window = AnalysisSampleWindow(windowSize: 8);
      expect(window.pull(_SilentSource()), isTrue);
      expect(window.usingRealSamples, isTrue);
      expect(window.realSampleCount, 8);
      expect(window.samples.every((double value) => value == 0), isTrue);
    });
  });

  group('spectrum of the selected window', () {
    test('real PCM drives the band that carries its frequency', () {
      final window = AnalysisSampleWindow();
      final source = _ToneSource(frequency: 1000, rate: 44100);
      expect(window.pull(source), isTrue);
      final List<double> bands = _bands(
        window.samples,
        sampleRate: source.analysisSampleRate,
      );
      // 1 kHz sits in the 527-1500 Hz capsule.
      expect(_peakBand(bands), 3);
      expect(bands[3], greaterThan(.05));
      expect(bands.every((double value) => value >= 0 && value <= 1), isTrue);
    });

    test('the engine-published rate decides where 500 Hz lands', () {
      final window = AnalysisSampleWindow();
      final source = _ToneSource(frequency: 500, rate: 44100);
      expect(window.pull(source), isTrue);
      // 170-527 Hz when analysed at the rate it was recorded at.
      expect(_peakBand(_bands(window.samples, sampleRate: 44100)), 2);
      // The same window read at 48 kHz moves past the 527 Hz edge: this is why
      // the visualizer takes the rate from the engine instead of assuming it.
      expect(_peakBand(_bands(window.samples, sampleRate: 48000)), 3);
    });
  });
}

/// Reads [values] and stops: fewer samples than the window asks for.
class _PartialSource with AnalysisSampleSource {
  _PartialSource(this.values);

  final List<double> values;

  @override
  bool get hasAnalysisSamples => true;

  @override
  double get analysisSampleRate => 44100;

  @override
  int readAnalysisSamples(Float32List out) {
    final int count = math.min(values.length, out.length);
    for (int index = 0; index < count; index++) {
      out[index] = values[index];
    }
    return count;
  }
}

/// Publishes a full window of zeros: the engine is playing a quiet passage.
class _SilentSource with AnalysisSampleSource {
  @override
  bool get hasAnalysisSamples => true;

  @override
  double get analysisSampleRate => 44100;

  @override
  int readAnalysisSamples(Float32List out) {
    out.fillRange(0, out.length, 0);
    return math.min(out.length, 2048);
  }
}
