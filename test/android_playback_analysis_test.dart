import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_platform_interface/method_channel_just_audio.dart';
import 'package:lazer_nextgen/audio/android_playback_analysis.dart';

const _main = 'com.ryanheise.just_audio.methods';
const _codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final source = AudioSource.uri(Uri.parse('https://fixture.invalid/song'));
  late JustAudioPlatform originalPlatform;
  late _AndroidHost host;
  late List<AudioPlayer> players;

  AudioPlayer track(AudioPlayer player) {
    players.add(player);
    return player;
  }

  setUp(() {
    originalPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = MethodChannelJustAudio();
    host = _AndroidHost(messenger);
    players = [];
  });

  tearDown(() async {
    await Future.wait(players.map((player) => player.dispose()));
    host.close();
    JustAudioPlatform.instance = originalPlatform;
  });

  test('simultaneous activations read each Android player’s PCM', () async {
    final primary = track(AndroidAnalysisPlayer()) as AndroidAnalysisPlayer;
    final secondary = track(AndroidAnalysisPlayer()) as AndroidAnalysisPlayer;
    final ordinary = track(AudioPlayer(handleInterruptions: false));
    expect(await primary.readAnalysisWindow(), isNull);

    await Future.wait([
      primary.setAudioSource(source),
      secondary.setAudioSource(AudioSource.uri(source.uri)),
      ordinary.setAudioSource(AudioSource.uri(source.uri)),
    ]);
    expect(host.captureFlags, [true, true, null]);
    expect(await primary.readAnalysisWindow(), isNull);
    expect(host.readCount, 0);

    await Future.wait([primary.play(), secondary.play()]);
    final first = (await primary.readAnalysisWindow())!;
    final second = (await secondary.readAnalysisWindow())!;
    expect(first.sampleRate, 44100);
    expect(first.samples, [0.125, -0.125]);
    expect(second.sampleRate, 48000);
    expect(second.samples, [0.25, -0.25]);
  });

  test('a seek drops a pending PCM response', () async {
    final player = track(AndroidAnalysisPlayer()) as AndroidAnalysisPlayer;
    await player.setAudioSource(source);
    await player.play();

    final readReply = Completer<Map<String, Object>?>();
    final seekReply = Completer<void>();
    host.pendingRead = readReply;
    host.pendingSeek = seekReply;
    final staleRead = player.readAnalysisWindow();
    final seek = player.seek(const Duration(seconds: 4));
    expect(await player.readAnalysisWindow(), isNull);
    seekReply.complete();
    await seek;
    readReply.complete({
      'sampleRate': 44100,
      'samples': Float32List.fromList([0.125]),
    });
    expect(await staleRead, isNull);
    host.pendingRead = null;
    expect(await player.readAnalysisWindow(), isNotNull);
  });

  test(
    'pause and a late reply from a stopped player clear the window',
    () async {
      final player = track(AndroidAnalysisPlayer()) as AndroidAnalysisPlayer;
      await player.setAudioSource(source, preload: false);
      await player.play();
      await player.processingStateStream.firstWhere(
        (state) => state == ProcessingState.ready,
      );
      expect(host.captureFlags, [true]);
      expect(await player.readAnalysisWindow(), isNotNull);

      await player.pause();
      expect(await player.readAnalysisWindow(), isNull);
      await player.play();

      final nativeReply = Completer<Map<String, Object>?>();
      host.pendingRead = nativeReply;
      final staleRead = player.readAnalysisWindow();
      await player.stop();
      await player.play();
      await player.processingStateStream.firstWhere(
        (state) => state == ProcessingState.ready,
      );
      expect(host.captureFlags, [true, true]);
      host.pendingRead = null;
      nativeReply.complete({
        'sampleRate': 44100,
        'samples': Float32List.fromList([0.125]),
      });
      expect(await staleRead, isNull);
      expect((await player.readAnalysisWindow())!.sampleRate, 48000);
    },
  );
}

class _AndroidHost {
  _AndroidHost(this.messenger) {
    _mock(_main, (call) async {
      if (call.method == 'init') {
        final arguments = call.arguments as Map<Object?, Object?>;
        captureFlags.add(arguments['lazerPlaybackPcm']);
        _initPlayer(arguments['id'] as String, captureFlags.length);
      }
      return <String, Object>{};
    });
  }

  final TestDefaultBinaryMessenger messenger;
  final channels = <String>[];
  final captureFlags = <Object?>[];
  Completer<Map<String, Object>?>? pendingRead;
  Completer<void>? pendingSeek;
  int readCount = 0;

  void _mock(String name, Future<Object?> Function(MethodCall) handler) {
    channels.add(name);
    messenger.setMockMethodCallHandler(MethodChannel(name), handler);
  }

  void _initPlayer(String id, int number) {
    final events = 'com.ryanheise.just_audio.events.$id';
    _mock(events, (_) async => null);
    _mock('com.ryanheise.just_audio.data.$id', (_) async => null);
    _mock('$_main.$id', (call) async {
      switch (call.method) {
        case 'load':
          await messenger.handlePlatformMessage(
            events,
            _codec.encodeSuccessEnvelope({
              'processingState': ProcessingStateMessage.ready.index,
              'updateTime': DateTime.now().millisecondsSinceEpoch,
              'updatePosition': 0,
              'bufferedPosition': 10000000,
              'currentIndex': 0,
              'duration': 10000000,
            }),
            (_) {},
          );
          return {'duration': 10000000};
        case 'seek':
          await pendingSeek?.future;
          return <String, Object>{};
        case 'readAnalysisWindow':
          readCount++;
          final pending = pendingRead;
          if (pending != null) return pending.future;
          return {
            'sampleRate': number == 1 ? 44100 : 48000,
            'samples': Float32List.fromList([number / 8, -number / 8]),
          };
        default:
          return <String, Object>{};
      }
    });
  }

  void close() {
    for (final name in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
  }
}
