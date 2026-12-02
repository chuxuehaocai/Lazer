import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lazer_nextgen/audio/android_playback_analysis.dart';
import 'package:lazer_nextgen/audio/playback_pcm.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('reads decoded MP3 and clock-aligned PCM from both players', (
    tester,
  ) async {
    final directory = await Directory.systemTemp.createTemp(
      'lazer-android-pcm',
    );
    final first = AndroidAnalysisPlayer();
    final second = AndroidAnalysisPlayer();
    addTearDown(() async {
      await Future.wait([first.dispose(), second.dispose()]);
      await directory.delete(recursive: true);
    });

    await first.setAsset('assets/easter_eggs/still_alive/sa1.mp3');
    await first.seek(const Duration(seconds: 8));
    unawaited(first.play());
    final mp3 = await _readWhen(
      first,
      (window) => window.samples.any((sample) => sample.abs() > .01),
    );
    expect(mp3.sampleRate, greaterThan(0));
    await first.pause();
    expect(await first.readAnalysisWindow(), isNull);

    final left = await _writeWav(directory, 'left', 24000, 375, 750);
    final right = await _writeWav(directory, 'right', 48000, 1125, 1125);
    await Future.wait([
      first.setFilePath(left.path),
      second.setFilePath(right.path),
    ]);
    unawaited(first.play());
    unawaited(second.play());
    final firstWindow = await _readWhen(first, (window) => _tone(window, 375));
    final secondWindow = await _readWhen(
      second,
      (window) => _tone(window, 1125),
    );
    expect(firstWindow.sampleRate, 24000);
    expect(secondWindow.sampleRate, 48000);
    expect(_tone(firstWindow, 1125), isFalse);
    expect(_tone(secondWindow, 375), isFalse);

    await first.seek(const Duration(seconds: 4));
    final afterSeek = await _readWhen(first, (window) => _tone(window, 750));
    expect(_tone(afterSeek, 375), isFalse);
    await first.stop();
    expect(await first.readAnalysisWindow(), isNull);
    expect(
      _tone(await _readWhen(second, (window) => _tone(window, 1125)), 1125),
      isTrue,
    );
  }, skip: !Platform.isAndroid);
}

Future<PlaybackPcmWindow> _readWhen(
  AndroidAnalysisPlayer player,
  bool Function(PlaybackPcmWindow) matches,
) async {
  final wait = Stopwatch()..start();
  while (wait.elapsed < const Duration(seconds: 4)) {
    final window = await player.readAnalysisWindow();
    if (window != null && window.samples.length == 2048 && matches(window)) {
      return window;
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail(
    'Expected decoded PCM at ${player.position} (${player.processingState})',
  );
}

bool _tone(PlaybackPcmWindow window, int frequency) {
  var real = 0.0;
  var imaginary = 0.0;
  final step = 2 * math.pi * frequency / window.sampleRate;
  for (var index = 0; index < window.samples.length; index++) {
    real += window.samples[index] * math.cos(index * step);
    imaginary += window.samples[index] * math.sin(index * step);
  }
  return math.sqrt(real * real + imaginary * imaginary) /
          window.samples.length >
      .15;
}

Future<File> _writeWav(
  Directory directory,
  String name,
  int sampleRate,
  int startTone,
  int endTone,
) async {
  final frames = sampleRate * 10;
  final bytes = Uint8List(44 + frames * 2);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  data.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 16, 'WAVEfmt '.codeUnits);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, 'data'.codeUnits);
  data.setUint32(40, frames * 2, Endian.little);
  for (var frame = 0; frame < frames; frame++) {
    final frequency = frame < 3 * sampleRate ? startTone : endTone;
    final sample = math.sin(2 * math.pi * frequency * frame / sampleRate);
    data.setInt16(44 + frame * 2, (sample * 16384).round(), Endian.little);
  }
  return File('${directory.path}/$name.wav').writeAsBytes(bytes);
}
