import 'dart:math' as math;
import 'dart:typed_data';

/// Describes a short PCM tone used to exercise the native audio path.
///
/// The waveform is deliberately deterministic. It combines the requested
/// harmonics and applies a short attack/release envelope so the generated file
/// has a real transient and a measurable steady-state spectrum.
class SyntheticWaveSpec {
  const SyntheticWaveSpec({
    this.duration = const Duration(milliseconds: 900),
    this.sampleRate = 48000,
    this.channels = 1,
    this.frequencyHz = 440,
    this.harmonics = const <double>[1.0, 0.45, 0.2],
    this.amplitude = 0.65,
    this.attack = const Duration(milliseconds: 20),
    this.release = const Duration(milliseconds: 80),
    this.phase = 0,
  });

  final Duration duration;
  final int sampleRate;
  final int channels;
  final double frequencyHz;
  final List<double> harmonics;
  final double amplitude;
  final Duration attack;
  final Duration release;
  final double phase;

  int get frameCount => sampleRate * duration.inMicroseconds ~/ 1000000;

  void validate() {
    if (duration <= Duration.zero) {
      throw ArgumentError.value(duration, 'duration', 'must be positive');
    }
    if (sampleRate < 8000 || sampleRate > 384000) {
      throw ArgumentError.value(
        sampleRate,
        'sampleRate',
        'must be between 8000 and 384000 Hz',
      );
    }
    if (channels != 1 && channels != 2) {
      throw ArgumentError.value(channels, 'channels', 'must be 1 or 2');
    }
    if (!frequencyHz.isFinite || frequencyHz <= 0) {
      throw ArgumentError.value(
        frequencyHz,
        'frequencyHz',
        'must be finite and positive',
      );
    }
    if (harmonics.isEmpty || harmonics.any((double value) => !value.isFinite)) {
      throw ArgumentError.value(
        harmonics,
        'harmonics',
        'must contain at least one finite coefficient',
      );
    }
    for (int index = 0; index < harmonics.length; index++) {
      final double harmonicFrequency = frequencyHz * (index + 1);
      if (harmonicFrequency >= sampleRate / 2) {
        throw ArgumentError.value(
          harmonics,
          'harmonics',
          'harmonic ${index + 1} reaches the Nyquist frequency',
        );
      }
    }
    if (!amplitude.isFinite || amplitude < 0 || amplitude > 1) {
      throw ArgumentError.value(
        amplitude,
        'amplitude',
        'must be between 0 and 1',
      );
    }
    if (attack < Duration.zero || release < Duration.zero) {
      throw ArgumentError('attack and release must be non-negative');
    }
    if (attack + release > duration) {
      throw ArgumentError('attack and release cannot exceed duration together');
    }
    if (!phase.isFinite) {
      throw ArgumentError.value(phase, 'phase', 'must be finite');
    }
  }
}

/// Builds a complete RIFF/WAVE file containing signed little-endian PCM16.
Uint8List encodeSyntheticWave(SyntheticWaveSpec spec) {
  spec.validate();
  final int frames = spec.frameCount;
  final int dataBytes = frames * spec.channels * 2;
  final Uint8List result = Uint8List(44 + dataBytes);
  final ByteData bytes = ByteData.sublistView(result);
  _writeAscii(result, 0, 'RIFF');
  bytes.setUint32(4, 36 + dataBytes, Endian.little);
  _writeAscii(result, 8, 'WAVE');
  _writeAscii(result, 12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little);
  bytes.setUint16(22, spec.channels, Endian.little);
  bytes.setUint32(24, spec.sampleRate, Endian.little);
  bytes.setUint32(28, spec.sampleRate * spec.channels * 2, Endian.little);
  bytes.setUint16(32, spec.channels * 2, Endian.little);
  bytes.setUint16(34, 16, Endian.little);
  _writeAscii(result, 36, 'data');
  bytes.setUint32(40, dataBytes, Endian.little);

  final int attackFrames =
      spec.sampleRate * spec.attack.inMicroseconds ~/ 1000000;
  final int releaseFrames =
      spec.sampleRate * spec.release.inMicroseconds ~/ 1000000;
  final double phase = spec.phase * 2 * math.pi;
  for (int frame = 0; frame < frames; frame++) {
    final double time = frame / spec.sampleRate;
    final double envelope = _envelope(
      frame,
      frames,
      attackFrames,
      releaseFrames,
    );
    double sample = 0;
    for (int harmonic = 0; harmonic < spec.harmonics.length; harmonic++) {
      sample +=
          spec.harmonics[harmonic] *
          math.sin(
            phase + 2 * math.pi * spec.frequencyHz * (harmonic + 1) * time,
          );
    }
    sample = (sample * spec.amplitude * envelope).clamp(-1.0, 1.0);
    final int pcm = (sample * 32767).round();
    for (int channel = 0; channel < spec.channels; channel++) {
      bytes.setInt16(
        44 + (frame * spec.channels + channel) * 2,
        pcm,
        Endian.little,
      );
    }
  }
  return result;
}

double _envelope(
  int frame,
  int totalFrames,
  int attackFrames,
  int releaseFrames,
) {
  final double attack = attackFrames <= 0
      ? 1
      : math.min(1, frame / attackFrames);
  final int framesToEnd = totalFrames - frame - 1;
  final double release = releaseFrames <= 0
      ? 1
      : math.min(1, framesToEnd / releaseFrames);
  return math.min(attack, release).clamp(0.0, 1.0);
}

void _writeAscii(Uint8List target, int offset, String value) {
  for (int index = 0; index < value.length; index++) {
    target[offset + index] = value.codeUnitAt(index);
  }
}
