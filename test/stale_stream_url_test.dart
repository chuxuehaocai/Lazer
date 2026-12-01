import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';

/// The platform error mpv reports for a stream it cannot open.
class _OpenFailure implements Exception {
  _OpenFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Engine implements AudioEngine {
  final urls = <String>[];
  bool running = false;
  bool playing = false;

  /// Fails the next [setUrl] the way a dead plugin proxy does.
  int rejectLoads = 0;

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
    if (rejectLoads > 0) {
      rejectLoads--;
      throw _OpenFailure('MPV: [error] stream: Failed to open $url');
    }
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
    running = false;
    playing = false;
  }

  @override
  void dispose() {}
}

/// Resolves a fresh address per call, like a plugin proxy that restarts.
class _Catalog extends Catalog {
  _Catalog({this.failResolve = false});

  final bool failResolve;
  int resolves = 0;
  final served = <String>[];

  @override
  Future<HomeFeed?> loadHome({int? userId}) async => null;
  @override
  Future<GatewayLyrics?> lyricsFor(Track track) async => const GatewayLyrics();

  @override
  Future<String?> audioUrlFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool Function()? isCancelled,
  }) async {
    resolves++;
    if (failResolve) throw StateError('the plugin is still starting');
    final String url = resolves == 1
        ? 'http://127.0.0.1:52741/videoplayback?itag=140&expire=1'
        : 'https://cdn.test/fresh.m4a';
    served.add(url);
    return url;
  }
}

class _Library extends LocalLibrary {
  @override
  Future<String?> playbackUrl(Track track, {AudioQuality? quality}) async =>
      null;
}

Track _track(String id) => Track(
  id: id,
  title: id,
  artist: '',
  album: '',
  coverSeed: 0,
  duration: const Duration(minutes: 3),
);

Future<void> _settle([int turns = 10]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  group('isLoopbackStreamUrl', () {
    test('recognises plugin proxy addresses', () {
      expect(
        isLoopbackStreamUrl('http://127.0.0.1:52741/videoplayback'),
        isTrue,
      );
      expect(isLoopbackStreamUrl('http://localhost:8080/audio'), isTrue);
      expect(isLoopbackStreamUrl('http://[::1]:52741/a'), isTrue);
      expect(isLoopbackStreamUrl('https://127.0.0.2/x'), isTrue);
    });

    test('leaves files and ordinary streams alone', () {
      expect(isLoopbackStreamUrl('https://cdn.example.com/a.mp3'), isFalse);
      expect(isLoopbackStreamUrl('file:///C:/music/a.flac'), isFalse);
      expect(isLoopbackStreamUrl('C:/music/a.flac'), isFalse);
      expect(isLoopbackStreamUrl('asset:///a.mp3'), isFalse);
    });
  });

  test('a dead loopback stream is re-resolved before it is reported', () async {
    final engine = _Engine()..rejectLoads = 1;
    final catalog = _Catalog();
    final library = _Library();
    final state = AppState(
      catalog: catalog,
      audioEngine: engine,
      localLibrary: library,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
      engine.dispose();
    });

    state.playQueue(<Track>[_track('plugin-1')]);
    await _settle();
    // The plugin proxy address failed to open; the platform must ask the
    // provider again instead of reopening the address it already knows is dead.
    await Future<void>.delayed(const Duration(milliseconds: 260));
    await _settle();

    expect(catalog.resolves, 2);
    expect(catalog.served, <String>[
      'http://127.0.0.1:52741/videoplayback?itag=140&expire=1',
      'https://cdn.test/fresh.m4a',
    ]);
    expect(engine.urls, <String>['https://cdn.test/fresh.m4a']);
    expect(state.playing, isTrue);
    expect(state.playbackError, isNull);
    state.pause();
  });

  test('a terminal restore failure reports the track and preserves the queue', () async {
    final catalog = _Catalog(failResolve: true);
    final library = _Library();
    final store = PlaybackQueueStore(
      read: () async => jsonEncode(<String, Object>{
        'index': 0,
        'tracks': <Object>[_track('11').toJson()],
        'playing': true,
        'positionMs': 0,
      }),
      write: (_) async {},
    );
    final state = AppState(
      catalog: catalog,
      audioEngine: _Engine(),
      localLibrary: library,
      queueStore: store,
    );
    addTearDown(() {
      state.dispose();
      library.dispose();
    });

    await state.bootstrap();
    await _settle();
    await Future<void>.delayed(const Duration(milliseconds: 260));
    await _settle();

    // The song survives, the rail stays on it, and nothing claims to be playing.
    expect(state.current?.id, '11');
    expect(state.queue.map((Track track) => track.id), <String>['11']);
    expect(state.playing, isFalse);
    expect(state.position, Duration.zero);
    expect(state.playbackFailure?.trackId, '11');
    expect(state.playbackError, isNotNull);
    expect(catalog.resolves, greaterThan(0));
  });
}
