import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:lazer_nextgen/utils/media_requests.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _at = Duration(seconds: 42);
const _timeout = Duration(seconds: 8);
const _headers = {
  'User-Agent': 'signed-provider/1',
  'Origin': 'https://provider.invalid',
  'Referer': 'https://provider.invalid/watch',
  'Range': 'bytes=0-', // A provider hint must not override the one-byte probe.
};

class _RealHttp extends HttpOverrides {}

Track _track(String id) => Track(
  id: id,
  title: 'Song $id',
  artist: 'Artist',
  album: 'Album',
  duration: const Duration(minutes: 3),
  coverSeed: 1,
);

class _Catalog extends Catalog {
  final ids = <String>[];
  late (String, Map<String, String>) Function(Track, int) resolve;

  @override
  Future<String?> audioUrlFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool Function()? isCancelled,
  }) async {
    ids.add(track.id);
    final (url, headers) = resolve(track, ids.length);
    MediaRequestRules.rememberStream(url, headers);
    return url;
  }

  @override
  Future<HomeFeed?> loadHome({int? userId}) async => null;
  @override
  Future<GatewayLyrics?> lyricsFor(Track track) async => null;
}

class _Engine implements AudioEngine {
  final urls = <String>[];
  final seeks = <Duration>[];
  final played = Completer<void>();
  @override
  bool active = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 3);
  @override
  Stream<void> get completed => const Stream<void>.empty();
  @override
  Future<void> setUrl(String url) async {
    urls.add(url);
    active = true;
  }

  @override
  Future<void> seek(Duration value) async {
    seeks.add(value);
    position = value;
  }

  @override
  Future<void> play() async {
    if (!played.isCompleted) played.complete();
  }

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async => active = false;
  @override
  Future<void> setVolume(double volume) async {}
  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tracks = [_track('4242'), _track('4243')];
  late String rejected, fresh;
  late _Catalog catalog;
  late _Engine engine;
  late AppState state;
  late List<HttpRequest> probes;
  late Set<int> notifiedFailures;
  late FutureOr<int> Function(HttpRequest) respond;
  late Completer<void> pausedWrite;

  void startupTest(String name, Future<void> Function() body) {
    test(
      name,
      () => HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        await PlaybackQueueStore().save(
          tracks,
          0,
          1,
          playing: true,
          position: _at,
        );
        final prefs = await SharedPreferences.getInstance();
        pausedWrite = Completer<void>();
        final store = PlaybackQueueStore(
          write: (value) async {
            await prefs.setString(playbackQueueKey, value);
            if (!pausedWrite.isCompleted &&
                jsonDecode(value)['playing'] == false) {
              pausedWrite.complete();
            }
          },
        );

        final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => cdn.close(force: true));
        final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
        final base =
            'http://127.0.0.1:${cdn.port}/videoplayback?expire=$expiry';
        rejected = '$base&sig=fixture';
        fresh = '$base&sig=fresh';
        probes = [];
        respond = (_) => HttpStatus.forbidden;
        cdn.listen((request) async {
          probes.add(request);
          final response = request.response;
          response.statusCode = await respond(request);
          if (response.statusCode == HttpStatus.partialContent) {
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 0-0/512',
            );
            response.contentLength = 1;
            response.add([0]);
          }
          await response.close();
        });

        catalog = _Catalog()
          ..resolve = (_, n) => (n == 1 ? rejected : fresh, _headers);
        engine = _Engine();
        state = AppState(
          catalog: catalog,
          audioEngine: engine,
          queueStore: store,
        );
        notifiedFailures = <int>{};
        state.addListener(() {
          final event = state.playbackFailure;
          if (event != null) notifiedFailures.add(event.id);
        });
        addTearDown(state.dispose);
        await body();
      }, _RealHttp()),
    );
  }

  for (final status in [401, 403, 404, 410]) {
    startupTest(
      'HTTP $status re-resolves once and resumes only the fresh URL',
      () async {
        respond = (r) => r.requestedUri.toString() == fresh
            ? HttpStatus.partialContent
            : status;
        await state.bootstrap();
        await engine.played.future.timeout(_timeout);

        expect(probes.map((r) => r.requestedUri.toString()), [rejected, fresh]);
        for (final r in probes) {
          expect(r.method, 'GET');
          expect(r.headers.value('Range'), 'bytes=0-0');
          for (final name in ['User-Agent', 'Origin', 'Referer']) {
            expect(r.headers.value(name), _headers[name], reason: name);
          }
        }
        expect(catalog.ids, ['4242', '4242']);
        expect(engine.urls, [fresh]);
        expect(engine.seeks, [_at]);
        expect(notifiedFailures, isEmpty);
        expect(state.current?.id, '4242');
        expect(state.playing, isTrue);
      },
    );
  }

  startupTest(
    'an unchanged 403 reports the rejected track; later Play retries normally',
    () async {
      catalog.resolve = (_, _) => (rejected, _headers);
      await state.bootstrap();
      await Future.any([
        pausedWrite.future,
        engine.played.future,
      ]).timeout(_timeout);

      expect(catalog.ids, ['4242', '4242']);
      expect(probes.map((r) => r.requestedUri.toString()), [rejected]);
      expect(engine.urls, isEmpty);
      expect(engine.seeks, isEmpty);
      final failure = state.playbackFailure;
      expect(failure, isNotNull);
      expect(failure!.httpStatus, 403);
      expect(failure.trackId, '4242');
      expect(failure.trackTitle, 'Song 4242');
      expect(failure.position, _at);
      expect(failure.message, isNot(contains('sig=fixture')));
      expect(notifiedFailures, {failure.id});
      expect(state.playbackError, isNotNull);
      expect(state.current?.id, '4242');
      expect(state.position, _at);
      expect(state.playing, isFalse);
      final saved = (await PlaybackQueueStore().load())!;
      expect(saved.tracks.map((t) => t.id), ['4242', '4243']);
      expect(saved.index, 0);
      expect(saved.position, _at);
      expect(saved.playing, isFalse);

      respond = (_) => HttpStatus.partialContent;
      state.play();
      await engine.played.future.timeout(_timeout);
      expect(catalog.ids, ['4242', '4242', '4242']);
      expect(probes, hasLength(1), reason: 'explicit Play does not preflight');
      expect(engine.urls, [rejected]);
      expect(engine.seeks, [_at]);
      expect(state.playbackFailure, isNull);
      expect(state.playing, isTrue);
    },
  );

  startupTest(
    'dialog Retry rechecks a rejected signature before opening audio',
    () async {
      catalog.resolve = (_, _) => (rejected, _headers);
      respond = (r) => r.requestedUri.toString() == fresh
          ? HttpStatus.partialContent
          : HttpStatus.forbidden;
      await state.bootstrap();
      await pausedWrite.future.timeout(_timeout);
      final first = state.playbackFailure!;
      expect(first.httpStatus, 403);

      await state.retryPlayback(first).timeout(_timeout);
      final again = state.playbackFailure!;
      expect(again.id, isNot(first.id));
      expect(again.httpStatus, 403);
      expect(again.trackId, first.trackId);
      expect(again.position, _at);
      expect(notifiedFailures, {first.id, again.id});
      expect(state.position, _at);
      expect(state.playing, isFalse);
      expect(engine.urls, isEmpty);
      expect(engine.seeks, isEmpty);
      expect(engine.played.isCompleted, isFalse);
      expect(probes.map((r) => r.requestedUri.toString()), [
        rejected,
        rejected,
      ]);
      expect(catalog.ids, List.filled(4, first.trackId));

      catalog.resolve = (_, _) => (fresh, _headers);
      // The first dialog must not act on the second failure of the same track.
      await state.retryPlayback(first);
      expect(catalog.ids, hasLength(4));
      await state.retryPlayback(again).timeout(_timeout);
      await engine.played.future.timeout(_timeout);
      expect(probes.map((r) => r.requestedUri.toString()), [
        rejected,
        rejected,
        fresh,
      ]);
      expect(catalog.ids, List.filled(5, first.trackId));
      expect(engine.urls, [fresh]);
      expect(engine.seeks, [_at]);
      expect(state.playing, isTrue);
      expect(state.playbackFailure, isNull);
    },
  );

  startupTest(
    'changed provider headers can repair the same signed URL',
    () async {
      final replacement = {..._headers, 'User-Agent': 'signed-provider/2'};
      catalog.resolve = (_, n) => (rejected, n == 1 ? _headers : replacement);
      respond = (r) =>
          r.headers.value('User-Agent') == replacement['User-Agent']
          ? HttpStatus.partialContent
          : HttpStatus.forbidden;
      await state.bootstrap();
      await engine.played.future.timeout(_timeout);
      expect(probes.map((r) => r.headers.value('User-Agent')), [
        'signed-provider/1',
        'signed-provider/2',
      ]);
      expect(engine.urls, [rejected]);
      expect(engine.seeks, [_at]);
      expect(notifiedFailures, isEmpty);
    },
  );

  startupTest(
    'a late 403 cannot park or seek the newly selected track',
    () async {
      final requested = Completer<void>();
      final release = Completer<int>();
      respond = (_) {
        if (!requested.isCompleted) requested.complete();
        return release.future;
      };
      addTearDown(() {
        if (!release.isCompleted) release.complete(HttpStatus.forbidden);
      });
      final boot = state.bootstrap();
      await requested.future.timeout(_timeout);
      // A queued seek waits for the old open, giving this test a completion
      // barrier after the 403 without sleeps or access to private player state.
      final oldOpen = state.seekTo(_at);
      state.playTrackAt(1);
      release.complete(HttpStatus.forbidden);
      await Future.wait([
        boot,
        oldOpen,
        engine.played.future,
      ]).timeout(_timeout);

      expect(catalog.ids, ['4242', '4243']);
      expect(probes.map((r) => r.requestedUri.toString()), [rejected]);
      expect(engine.urls, [fresh]);
      expect(engine.seeks, isEmpty);
      expect(state.current?.id, '4243');
      expect(state.position, Duration.zero);
      expect(state.playing, isTrue);
      expect(state.playbackError, isNull);
      expect(notifiedFailures, isEmpty);
    },
  );

  startupTest('a non-expiring HTTP stream resumes without a probe', () async {
    final plain = '${Uri.parse(rejected).origin}/videoplayback';
    catalog.resolve = (_, _) => (plain, _headers);
    await state.bootstrap();
    await engine.played.future.timeout(_timeout);
    expect(probes, isEmpty);
    expect(engine.urls, [plain]);
    expect(engine.seeks, [_at]);
  });
}
