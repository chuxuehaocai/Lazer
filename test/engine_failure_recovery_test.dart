import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/automix_audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';

/// Minimal `just_audio` player: one open at a time, gated or rejected on demand.
class _Player implements AudioPlayer {
  final states = StreamController<ProcessingState>.broadcast();
  final buffers = StreamController<Duration>.broadcast();
  final urls = <String>[];
  int loads = 0;
  int stops = 0;
  int plays = 0;
  @override
  bool playing = false;
  int disposals = 0;

  /// Makes the next open wait forever, like an mpv stream that failed to open.
  Completer<void>? pendingLoad;

  /// Makes the next open fail with an error no retry classification accepts.
  Object? rejectLoad;

  @override
  Duration position = Duration.zero;
  @override
  Duration get duration => const Duration(seconds: 20);
  @override
  Duration get bufferedPosition => duration;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Stream<ProcessingState> get processingStateStream => states.stream;
  @override
  Stream<Duration> get bufferedPositionStream => buffers.stream;

  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    loads++;
    urls.add(url);
    await pendingLoad?.future;
    final Object? reject = rejectLoad;
    if (reject != null) {
      rejectLoad = null;
      throw reject;
    }
    return duration;
  }

  @override
  Future<void> play() async {
    plays++;
    playing = true;
  }

  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> stop() async {
    stops++;
    playing = false;
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    this.position = position ?? Duration.zero;
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> dispose() async {
    disposals++;
    await states.close();
    await buffers.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An error the retry classification knows nothing about, like the platform
/// error mpv reports when it cannot open a stream.
class _OpenFailure implements Exception {
  _OpenFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Catalog extends Catalog {
  @override
  Future<HomeFeed?> loadHome({int? userId}) async => null;
  @override
  Future<String?> audioUrlFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool Function()? isCancelled,
  }) async => 'https://cdn.test/${track.id}.mp3';
  @override
  Future<GatewayLyrics?> lyricsFor(Track track) async => const GatewayLyrics();
}

class _Library extends LocalLibrary {
  @override
  Future<String?> playbackUrl(Track track, {AudioQuality? quality}) async =>
      null;
}

/// Playback engine that reports terminal failures the way the native and
/// `just_audio` engines do.
class _Engine implements AudioEngine, FailureReportingAudioEngine {
  final StreamController<AudioFailure> _failures =
      StreamController<AudioFailure>.broadcast();
  final urls = <String>[];
  bool running = false;
  bool playing = false;
  int stops = 0;

  @override
  Stream<AudioFailure> get failures => _failures.stream;
  @override
  AudioFailure? get pendingFailure => null;

  void fail(String message) => _failures.add(
    AudioFailure(message, AudioFailureKind.unknown),
  );

  @override
  bool get active => running;
  @override
  Duration position = Duration.zero;
  @override
  Duration? get duration => const Duration(minutes: 3);
  @override
  Stream<void> get completed => const Stream.empty();

  @override
  Future<void> setUrl(String url) async {
    urls.add(url);
    running = true;
  }

  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> seek(Duration value) async => position = value;
  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> stop() async {
    stops++;
    running = false;
    playing = false;
  }

  @override
  void dispose() {
    unawaited(_failures.close());
  }
}

Track _track(String id) => Track(
  id: id,
  title: id,
  artist: '',
  album: '',
  coverSeed: 0,
  duration: const Duration(minutes: 3),
);

/// Lets every pending microtask and timer callback run.
Future<void> _settle([int turns = 8]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  test('an open the platform never answers cannot own the engine lane', () async {
    final created = <_Player>[];
    final engine = AutoMixAudioEngine(
      playerFactory: () {
        final player = _Player();
        created.add(player);
        return player;
      },
      openTimeout: const Duration(milliseconds: 30),
    );
    addTearDown(engine.dispose);

    // mpv fails to open the stream and never completes the load future it
    // handed out. The open must not park the serialized lane forever.
    created.first.pendingLoad = Completer<void>();
    await expectLater(
      engine.setQueue(<String>['https://audio.test/a']),
      throwsA(isA<TimeoutException>()),
    );

    // Everything the app sends next still runs: stop, then a fresh source.
    await engine.stop().timeout(const Duration(seconds: 5));
    final int queueId = await engine
        .setQueue(<String>['https://audio.test/b'])
        .timeout(const Duration(seconds: 5));
    expect(queueId, greaterThan(0));
    expect(engine.active, isTrue);
    expect(created.length, greaterThanOrEqualTo(4), reason: 'decoders rebuilt');
    expect(created[2].urls, <String>['https://audio.test/b']);
    await engine.play();
    await _settle();
    expect(created[2].playing, isTrue);
  });

  test('a rejected source frees the lane and the next open uses new decoders', () async {
    final created = <_Player>[];
    final engine = AutoMixAudioEngine(
      playerFactory: () {
        final player = _Player();
        created.add(player);
        return player;
      },
      openTimeout: const Duration(milliseconds: 30),
    );
    addTearDown(engine.dispose);

    created.first.rejectLoad = _OpenFailure(
      'MPV: [error] stream: Failed to open https://audio.test/a',
    );
    await expectLater(
      engine.setQueue(<String>['https://audio.test/a']),
      throwsA(isA<_OpenFailure>()),
    );
    await engine.setQueue(<String>['https://audio.test/b']).timeout(
      const Duration(seconds: 5),
    );
    expect(engine.active, isTrue);
    expect(created.length, greaterThanOrEqualTo(4));
    expect(created[2].urls, <String>['https://audio.test/b']);
  });

  test('an engine failure stays retryable and the queue keeps playing', () async {
    final engine = _Engine();
    final library = _Library();
    final state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      localLibrary: library,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
      engine.dispose();
    });

    state.playQueue(<Track>[_track('1')]);
    await _settle();
    expect(engine.urls, hasLength(1));
    expect(state.playing, isTrue);

    engine.fail(
      'MPV: [error] stream: Failed to open http://127.0.0.1:52741/videoplayback',
    );
    await _settle();
    expect(state.playbackError, isNotNull);
    expect(state.playing, isFalse);

    // The retry action has to open the source again, not stay parked.
    await state.retryPlayback();
    await _settle();
    expect(engine.urls, hasLength(2));
    expect(state.playbackError, isNull);
    expect(state.playing, isTrue);

    // A second failure is not a permanent lock either: Play recovers by itself.
    engine.fail('decode error');
    await _settle();
    expect(state.playbackError, isNotNull);
    state.play();
    await _settle();
    expect(engine.urls, hasLength(3));
    expect(state.playing, isTrue);
    state.pause();
  });

  test('a failed source does not stop the queue from moving on', () async {
    final engine = _Engine();
    final library = _Library();
    final state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      localLibrary: library,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
      engine.dispose();
    });

    state.playQueue(<Track>[_track('1'), _track('2')]);
    await _settle();
    engine.fail('MPV: [error] stream: Failed to open https://cdn.test/1.mp3');
    await _settle();
    expect(state.playbackError, isNotNull);

    // Selecting the next song is a load the listener asked for: it reopens and
    // plays instead of being refused because of the previous failure.
    state.playTrackAt(1);
    await _settle();
    expect(engine.urls.last, contains('2.mp3'));
    expect(state.playing, isTrue);
    expect(state.playbackError, isNull);
    state.pause();
  });
}
