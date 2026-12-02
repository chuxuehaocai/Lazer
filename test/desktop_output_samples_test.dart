import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:lazer_nextgen/audio/desktop_output_samples.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('missing capture library leaves the lifecycle inert', () {
    final samples = DesktopOutputSamples(libraryPath: 'missing-lazer-tap');
    final out = Float32List.fromList(<double>[1]);
    samples.reset();
    expect(samples.hasAnalysisSamples, isFalse);
    expect(samples.analysisSampleRate, 0);
    expect(samples.readAnalysisSamples(out), 0);
    expect(out, <double>[1]);
    samples.stop();
    samples.start();
    samples.dispose();
    samples.dispose();
    samples.start();
    expect(samples.hasAnalysisSamples, isFalse);
  });

  // Point to the bundled tap and libmpv when running with a desktop output.
  final library = Platform.environment['LAZER_DESKTOP_PCM_LIBRARY'];
  test(
    'captures local libmpv playback, resets, and restarts after idle',
    () async {
      const firstHz = 719;
      const secondHz = 1379;
      JustAudioMediaKit.ensureInitialized(
        libmpv: Platform.environment['LAZER_DESKTOP_PCM_MPV'],
      );
      final files = Directory.systemTemp.createTempSync('lazer_desktop_pcm');
      final samples = DesktopOutputSamples(libraryPath: library);
      final first = _newPlayer();
      final second = _newPlayer();
      addTearDown(() async {
        samples.dispose();
        await first.dispose();
        await second.dispose();
        files.deleteSync(recursive: true);
      });

      await first.setFilePath(_writeTone(files, firstHz, 44100));
      await second.setFilePath(_writeTone(files, secondHz, 48000));
      await first.setVolume(.35);
      await second.setVolume(.35);
      unawaited(first.play());
      final pcm = Float32List(4096);
      await _waitForTone(samples, pcm, firstHz);
      expect(samples.analysisSampleRate, 48000);

      unawaited(second.play());
      await _waitForTone(samples, pcm, firstHz, alsoHz: secondHz);
      samples.reset();
      expect(samples.readAnalysisSamples(pcm), 0);
      await _waitForTone(samples, pcm, firstHz, alsoHz: secondHz);

      samples.stop();
      expect(samples.hasAnalysisSamples, isFalse);
      expect(samples.readAnalysisSamples(pcm), 0);
      samples.start();
      await _waitForTone(samples, pcm, firstHz, alsoHz: secondHz);

      await Future<void>.delayed(const Duration(milliseconds: 1250));
      expect(samples.readAnalysisSamples(pcm), 0);
      await _waitForTone(samples, pcm, firstHz, alsoHz: secondHz);
      samples.dispose();
      expect(samples.hasAnalysisSamples, isFalse);
      expect(samples.readAnalysisSamples(pcm), 0);
    },
    skip: library == null || !(Platform.isWindows || Platform.isLinux),
  );
}

AudioPlayer _newPlayer() => AudioPlayer(
  handleInterruptions: false,
  handleAudioSessionActivation: false,
  androidApplyAudioAttributes: false,
);

String _writeTone(Directory directory, int hz, int rate) {
  final samples = rate * 12;
  final data = ByteData(44 + samples * 2);
  data.setUint32(0, 0x52494646);
  data.setUint32(4, data.lengthInBytes - 8, Endian.little);
  data.setUint32(8, 0x57415645);
  data.setUint32(12, 0x666d7420);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  data.setUint32(36, 0x64617461);
  data.setUint32(40, samples * 2, Endian.little);
  for (var i = 0; i < samples; i++) {
    data.setInt16(
      44 + i * 2,
      (8192 * math.sin(2 * math.pi * hz * i / rate)).round(),
      Endian.little,
    );
  }
  final wav = File('${directory.path}${Platform.pathSeparator}$hz.wav');
  wav.writeAsBytesSync(data.buffer.asUint8List());
  return wav.path;
}

double _magnitude(Float32List pcm, int count, double rate, int hz) {
  var real = 0.0;
  var imaginary = 0.0;
  final step = 2 * math.pi * hz / rate;
  for (var i = 0; i < count; i++) {
    real += pcm[i] * math.cos(step * i);
    imaginary += pcm[i] * math.sin(step * i);
  }
  return 2 * math.sqrt(real * real + imaginary * imaginary) / count;
}

Future<void> _waitForTone(
  DesktopOutputSamples source,
  Float32List pcm,
  int hz, {
  int? alsoHz,
}) async {
  final clock = Stopwatch()..start();
  var count = 0;
  var highest = 0.0;
  var highestSecond = 0.0;
  while (clock.elapsed < const Duration(seconds: 4)) {
    if (source.hasAnalysisSamples) {
      count = source.readAnalysisSamples(pcm);
      expect(count, lessThanOrEqualTo(2048));
      if (count >= 1024) {
        final rate = source.analysisSampleRate;
        final first = _magnitude(pcm, count, rate, hz);
        final second = alsoHz == null
            ? 1.0
            : _magnitude(pcm, count, rate, alsoHz);
        highest = math.max(highest, first);
        highestSecond = math.max(highestSecond, second);
        if (first > .002 && second > .002) return;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail(
    'No playback at $hz Hz / $alsoHz Hz ($count frames, peaks $highest / $highestSecond)',
  );
}
