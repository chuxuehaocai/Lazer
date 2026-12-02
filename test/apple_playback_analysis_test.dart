import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_platform_interface/method_channel_just_audio.dart';
import 'package:lazer_nextgen/audio/apple/apple_analysis_player.dart';

const _mainChannel = 'com.ryanheise.just_audio.methods';
const _tapChannel = 'dev.naominet.lazer/apple_analysis';
const _codec = StandardMethodCodec();
final _uri = Uri.parse('https://fixture.invalid/song');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late JustAudioPlatform originalPlatform;
  late _Host host;
  late List<AudioPlayer> players;

  T track<T extends AudioPlayer>(T player) {
    players.add(player);
    return player;
  }

  setUp(() {
    originalPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = MethodChannelJustAudio();
    host = _Host(messenger);
    players = [];
  });

  tearDown(() async {
    await Future.wait(players.map((player) => player.dispose()));
    host.close();
    JustAudioPlatform.instance = originalPlatform;
  });

  test(
    'two captures and an ordinary player activate on their own channels',
    () async {
      final primary = track(AppleAnalysisPlayer());
      final secondary = track(AppleAnalysisPlayer());
      final ordinary = track(AudioPlayer(handleInterruptions: false));
      expect(await primary.readAnalysisWindow(), isNull);

      await Future.wait([
        primary.setAudioSource(AudioSource.uri(_uri)),
        secondary.setAudioSource(AudioSource.uri(_uri), preload: false),
        ordinary.setAudioSource(AudioSource.uri(_uri)),
      ]);
      expect(await primary.readAnalysisWindow(), isNull);
      await Future.wait([primary.play(), secondary.play()]);

      expect(host.taps, hasLength(2));
      expect(host.taps.toSet(), hasLength(2));
      expect(host.ordinary, hasLength(1));
      final first = (await primary.readAnalysisWindow())!;
      final second = (await secondary.readAnalysisWindow())!;
      expect(first.sampleRate, 44100);
      expect(first.samples, [0.125, -0.125]);
      expect(second.sampleRate, 48000);
      expect(second.samples, [0.25, -0.25]);
    },
  );

  test('a reload and a seek invalidate any PCM read in flight', () async {
    final player = track(AppleAnalysisPlayer());
    await player.setAudioSource(AudioSource.uri(_uri));
    await player.play();
    expect(await player.readAnalysisWindow(), isNotNull);

    for (final method in ['load', 'seek']) {
      final pending = host.delayTransport(method);
      final before = host.invalidations;
      final previousWindow = Completer<Map<String, Object>>();
      host.pendingRead = previousWindow;
      final stale = player.readAnalysisWindow();
      final operation = method == 'load'
          ? player.setAudioSource(AudioSource.uri(_uri))
          : player.seek(const Duration(seconds: 4));
      await pending.started.future;
      expect(await player.readAnalysisWindow(), isNull);
      pending.finish.complete();
      await operation;
      expect(host.invalidations, before + 2);
      previousWindow.complete(_window(4));
      expect(await stale, isNull);
      host.pendingRead = null;
      expect(await player.readAnalysisWindow(), isNotNull);
    }
  });

  test(
    'pause and reactivation discard the previous playback response',
    () async {
      final player = track(AppleAnalysisPlayer());
      await player.setAudioSource(AudioSource.uri(_uri));
      await player.play();
      final pausedReply = Completer<Map<String, Object>>();
      host.pendingRead = pausedReply;
      final pausedWindow = player.readAnalysisWindow();
      await player.pause();
      expect(await player.readAnalysisWindow(), isNull);
      await player.play();
      pausedReply.complete(_window(1));
      expect(await pausedWindow, isNull);

      final stoppedReply = Completer<Map<String, Object>>();
      host.pendingRead = stoppedReply;
      final stoppedWindow = player.readAnalysisWindow();
      await player.stop();
      expect(host.disposed, [host.taps.single]);
      // The mock play completes immediately, so wait for the new load first.
      await player.load();
      await player.play();
      // The underlying just_audio UUID is reused when the player is reactivated.
      expect(host.taps, [host.taps.first, host.taps.first]);
      stoppedReply.complete(_window(1));
      expect(await stoppedWindow, isNull);
      host.pendingRead = null;
      expect((await player.readAnalysisWindow())!.sampleRate, 48000);
    },
  );

  test('a host without the private registry still plays normally', () async {
    messenger.setMockMethodCallHandler(const MethodChannel(_tapChannel), null);
    final player = track(AppleAnalysisPlayer());
    await player.setAudioSource(AudioSource.uri(_uri));
    await player.play();
    expect(host.ordinary, hasLength(1));
    expect(host.taps, isEmpty);
    expect(await player.readAnalysisWindow(), isNull);
  });
}

Map<String, Object> _window(int number) => {
  'sampleRate': number == 1 ? 44100 : 48000,
  'samples': Float32List.fromList([number / 8, -number / 8]),
};

class _PendingTransport {
  _PendingTransport(this.method);

  final String method;
  final started = Completer<void>();
  final finish = Completer<void>();
}

class _Host {
  _Host(this.messenger) {
    _mock(_mainChannel, (call) async {
      if (call.method == 'init') {
        final id = (call.arguments as Map<Object?, Object?>)['id'] as String;
        ordinary.add(id);
        _initPlayer(id);
      }
      return <String, Object>{};
    });
    _mock(_tapChannel, (call) async {
      switch (call.method) {
        case 'init':
          final id = (call.arguments as Map<Object?, Object?>)['id'] as String;
          taps.add(id);
          _waveforms[id] = taps.length;
          _initPlayer(id);
        case 'invalidate':
          ++invalidations;
        case 'read':
          final pending = pendingRead;
          if (pending != null) return pending.future;
          return _window(_waveforms[call.arguments]!);
        case 'dispose':
          final id = call.arguments as String;
          disposed.add(id);
          _waveforms.remove(id);
      }
      return null;
    });
  }

  final TestDefaultBinaryMessenger messenger;
  final _channels = <String>{};
  final taps = <String>[];
  final ordinary = <String>[];
  final disposed = <String>[];
  final _waveforms = <String, int>{};
  int invalidations = 0;
  Completer<Map<String, Object>>? pendingRead;
  _PendingTransport? _pendingTransport;

  _PendingTransport delayTransport(String method) =>
      _pendingTransport = _PendingTransport(method);

  void _mock(String name, Future<Object?> Function(MethodCall) handler) {
    _channels.add(name);
    messenger.setMockMethodCallHandler(MethodChannel(name), handler);
  }

  void _initPlayer(String id) {
    final events = 'com.ryanheise.just_audio.events.$id';
    _mock(events, (_) async => null);
    _mock('com.ryanheise.just_audio.data.$id', (_) async => null);
    _mock('$_mainChannel.$id', (call) async {
      final pending = _pendingTransport;
      if (pending != null && call.method == pending.method) {
        _pendingTransport = null;
        pending.started.complete();
        await pending.finish.future;
      }
      if (call.method == 'load') {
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
      }
      return <String, Object>{};
    });
  }

  void close() {
    for (final name in _channels) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
  }
}
