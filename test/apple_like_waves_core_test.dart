import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/visualizer/apple_like_waves_core.dart';

void main() {
  group('Alwave tuning and band layout', () {
    test('uses the upstream default profile', () {
      final profile = TuningProfile.defaultProfile;
      expect(profile.baseEdges, [20, 81, 170, 527, 1500, 4500, 10000]);
      expect(profile.gains, [0.706, 0.706, 0.433, 0.433, 0.339, 0.3]);
      expect(profile.exponents, [1.15, 0.85, 0.75, 0.85, 0.7, 0.75]);
      expect(profile.punch, [3.45, 2.07, 3.45, 11.5, 1.38, 1.38]);
      expect(profile.referenceKernel, [0.5, 0.3, 0.2]);
      expect(profile.spring.duration, 0.325);
      expect(profile.spring.damping, 0.83);
      expect(profile.spring.widthExpansion, 0.145);
    });

    test('builds six and thirty-six frequency bands', () {
      const double binWidth = 48000 / 2048;
      final six = BandLayout.make(6, binWidth);
      final thirtySix = BandLayout.make(36, binWidth);

      expect(six.count, 6);
      expect(six.edges, BandLayout.defaultBaseEdges);
      expect(thirtySix.count, 36);
      expect(thirtySix.edges.first, greaterThanOrEqualTo(39));
      expect(thirtySix.edges.last, closeTo(10000, 0.001));
      for (var index = 0; index < thirtySix.count; index++) {
        expect(thirtySix.widths[index], greaterThan(0));
        expect(thirtySix.densityScale[index], greaterThan(0));
      }
    });

    test('calculates recommended band count from width', () {
      expect(SpectrumAnalyzer.recommendedBandCount(100), 6);
      expect(SpectrumAnalyzer.recommendedBandCount(168), 6);
      expect(SpectrumAnalyzer.recommendedBandCount(195), 6);
      expect(SpectrumAnalyzer.recommendedBandCount(196), 7);
      expect(SpectrumAnalyzer.recommendedBandCount(224), 8);
      expect(SpectrumAnalyzer.recommendedBandCount(252), 9);
    });
  });

  group('PCM and FFT', () {
    test('ring buffer returns chronological, zero-padded samples', () {
      final buffer = CircularBuffer(8);
      buffer.push([1, 2, 3]);
      expect(buffer.snapshot(), [0, 0, 0, 0, 0, 1, 2, 3]);
      buffer.push([4, 5, 6, 7, 8, 9]);
      expect(buffer.snapshot(), [2, 3, 4, 5, 6, 7, 8, 9]);
      buffer.reset();
      expect(buffer.snapshot(), [0, 0, 0, 0, 0, 0, 0, 0]);
    });

    test('2048-point FFT locates and normalizes a bin-centered sine', () {
      const sampleRate = 48000.0;
      const frequency = 1171.875;
      final samples = List<double>.generate(
        2048,
        (index) => math.sin(2 * math.pi * frequency * index / sampleRate),
      );
      final magnitudes = RealFFT().computeMagnitudes(samples);
      expect(magnitudes, hasLength(1024));

      var peakBin = 0;
      var peakMagnitude = 0.0;
      for (var index = 0; index < magnitudes.length; index++) {
        if (magnitudes[index] > peakMagnitude) {
          peakBin = index;
          peakMagnitude = magnitudes[index];
        }
      }
      expect(peakBin, 50);
      expect(peakMagnitude, closeTo(1, 0.05));
    });

    test('analyzer outputs normalized values and honors input gain', () {
      const sampleRate = 48000.0;
      final samples = List<double>.generate(
        2048,
        (index) => math.sin(2 * math.pi * 1000 * index / sampleRate) * 0.02,
      );
      final baseline = SpectrumAnalyzer(inputGain: 1);
      final muted = SpectrumAnalyzer(inputGain: 0);
      final boosted = SpectrumAnalyzer(inputGain: 2);
      baseline.pushSamples(samples);
      muted.pushSamples(samples);
      boosted.pushSamples(samples);

      final baselineOutput = baseline.step(1 / 60);
      final mutedOutput = muted.step(1 / 60);
      final boostedOutput = boosted.step(1 / 60);
      expect(baselineOutput, hasLength(6));
      expect(baselineOutput.every((value) => value >= 0 && value <= 1), isTrue);
      expect(mutedOutput.every((value) => value == 0), isTrue);
      expect(boostedOutput[3], greaterThan(baselineOutput[3]));
    });

    test('independent band envelopes can consume the same FFT result', () {
      final samples = List<double>.generate(
        SpectrumBands.fftSize,
        (i) =>
            .007 * math.sin(2 * math.pi * 240 * i / 44100) +
            .01 * math.sin(2 * math.pi * 5800 * i / 44100),
      );
      final magnitudes = RealFFT().computeMagnitudes(samples);
      for (final count in [12, 3]) {
        final bands = SpectrumBands(bandCount: count, sampleRate: 44100);
        final separate = SpectrumAnalyzer(bandCount: count, sampleRate: 44100);
        for (var frame = 0; frame < 5; frame++) {
          separate.pushSamples(samples);
          expect(
            bands.stepMagnitudes(magnitudes, 1 / 60),
            separate.step(1 / 60),
          );
        }
      }
    });

    test('thirty-six-band analyzer keeps every output in range', () {
      final analyzer = SpectrumAnalyzer(bandCount: 36);
      analyzer.pushSamples(
        List<double>.generate(
          2048,
          (index) => math.sin(2 * math.pi * 880 * index / 48000),
        ),
      );
      final values = analyzer.step(1 / 60);
      expect(values, hasLength(36));
      expect(values.every((value) => value >= 0 && value <= 1), isTrue);
    });
  });

  group('capsule spring dynamics', () {
    test('spring solver has a small overshoot and settles', () {
      final solver = CapsuleSpringSolver.fromDuration(0.325);
      var position = 0.0;
      var velocity = 0.0;
      var maximum = 0.0;
      final omega = 2 * math.pi / solver.response;
      for (var frame = 0; frame < 120; frame++) {
        final result = CapsuleSpringSolver.solve(
          position: position,
          velocity: velocity,
          target: 1,
          omega: omega,
          zeta: solver.dampingFraction,
          dt: 1 / 120,
        );
        position = result.position;
        velocity = result.velocity;
        maximum = math.max(maximum, position);
      }
      expect(maximum, greaterThan(1));
      expect(maximum, lessThan(1.03));
      expect(position, closeTo(1, 0.01));
    });

    test('follower supports resizing and reaches its targets', () {
      final follower = CapsuleSpringFollower(count: 2);
      follower.step(targets: [1, 0.5], dt: 1 / 60);
      expect(follower.positions, hasLength(2));
      follower.setCount(3);
      expect(follower.positions, hasLength(3));
      for (var frame = 0; frame < 180; frame++) {
        follower.step(targets: [1, 0.5, 0.25], dt: 1 / 60);
      }
      expect(follower.isSettled([1, 0.5, 0.25]), isTrue);
      follower.reset();
      expect(follower.positions, [0, 0, 0]);
    });
  });
}
