import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/diagnostics/playback_error_dialog.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/local/local_library.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _position = Duration(seconds: 42);
const _secret = 'fixture-signature-private';
final _dialog = find.byKey(
  const ValueKey('playback-error-dialog'),
  skipOffstage: false,
);
final _dismiss = find.byKey(const ValueKey('playback-error-dismiss'));
final _retry = find.byKey(const ValueKey('playback-error-retry'));
final _first = _track('4242', 'Restored song');
final _second = _track('4243', 'Selected song');

Track _track(String id, String title) => Track(
  id: id,
  title: title,
  artist: 'Artist',
  album: 'Album',
  coverSeed: 1,
  duration: const Duration(minutes: 3),
);

class _RealHttp extends HttpOverrides {}

class _EmptyLibrary extends LocalLibrary {
  @override
  Future<void> load() async {}
}

class _Catalog extends Catalog {
  final ids = <String>[];
  FutureOr<String?> Function(Track) stream = (track) => 'fixture://${track.id}';
  @override
  Future<String?> audioUrlFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool Function()? isCancelled,
  }) async {
    ids.add(track.id);
    return stream(track);
  }

  @override
  Future<HomeFeed?> loadHome({int? userId}) async => null;
  @override
  Future<GatewayLyrics?> lyricsFor(Track track) async => null;
}

class _Engine implements AudioEngine, FailureReportingAudioEngine {
  final reports = StreamController<AudioFailure>.broadcast(sync: true);
  final urls = <String>[];
  final seeks = <Duration>[];
  Completer<void>? nextPlay;
  int plays = 0;
  void fail() => reports.add(
    const AudioFailure(
      'MPV: failed to decode http://127.0.0.1/videoplayback?sig=$_secret',
      AudioFailureKind.decode,
    ),
  );
  @override
  Stream<AudioFailure> get failures => reports.stream;
  @override
  AudioFailure? get pendingFailure => null;
  @override
  bool active = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration get duration => _first.duration;
  @override
  Stream<void> get completed => const Stream.empty();
  @override
  Future<void> setUrl(String url) async {
    urls.add(url);
    position = Duration.zero;
    active = true;
  }

  @override
  Future<void> seek(Duration target) async {
    seeks.add(target);
    position = target;
  }

  @override
  Future<void> play() async {
    plays++;
    nextPlay?.complete();
    nextPlay = null;
  }

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async => active = false;
  @override
  Future<void> setVolume(double volume) async {}
  @override
  void dispose() => unawaited(reports.close());
}

class _Player {
  final catalog = _Catalog();
  final engine = _Engine();
  late final state = AppState(
    catalog: catalog,
    audioEngine: engine,
    localLibrary: _EmptyLibrary(),
  );
  final navigator = GlobalKey<NavigatorState>();

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        navigatorKey: navigator,
        builder: (_, child) => PlaybackErrorHost(
          state: state,
          navigatorKey: navigator,
          child: child!,
        ),
        home: const Scaffold(body: Text('Home')),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> select(Track track) async {
    final started = engine.nextPlay = Completer<void>();
    state.playQueue([track]);
    // A loaded source may still be applying volume before its first play.
    await started.future;
    await state.seekTo(_position);
  }

  void dispose() {
    state.dispose();
    state.localLibrary.dispose();
    engine.dispose();
  }
}

void _case(String name, Future<void> Function(WidgetTester, _Player) check) {
  testWidgets(name, (tester) async {
    SharedPreferences.setMockInitialValues({});
    final player = _Player();
    try {
      await check(tester, player);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      player.dispose();
      await tester.pump();
    }
  });
}

void main() {
  _case('pending cold-start 403 shows once; Retry opens a fresh URL at 42s', (
    tester,
    p,
  ) async {
    // The process can restore its queue before there is a Navigator. Run
    // real socket I/O before mounting the same host used by the app shell.
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        await PlaybackQueueStore().save(
          [_first],
          0,
          1,
          playing: true,
          position: _position,
        );
        final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
        p.catalog.stream = (_) =>
            'http://127.0.0.1:${cdn.port}/videoplayback?expire=$expiry&sig=$_secret';
        var probes = 0;
        cdn.listen((request) {
          probes++;
          request.response.statusCode = HttpStatus.forbidden;
          unawaited(request.response.close());
        });
        final reported = Completer<void>();
        void observe() {
          if (!reported.isCompleted && p.state.playbackFailure != null) {
            reported.complete();
          }
        }

        p.state.addListener(observe);
        try {
          await p.state.bootstrap();
          await reported.future.timeout(const Duration(seconds: 8));
          expect(probes, 1);
          expect(p.catalog.ids, [_first.id, _first.id]);
          expect(p.engine.urls, isEmpty);
        } finally {
          p.state.removeListener(observe);
          await cdn.close(force: true);
        }
      }, _RealHttp()),
    );
    expect(tester.takeException(), isNull);
    expect(p.state.playbackFailure?.httpStatus, 403);
    await p.mount(tester);
    expect(_dialog, findsOneWidget);
    expect(
      find.descendant(of: _dialog, matching: find.text(_first.title)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _dialog, matching: find.textContaining('403')),
      findsWidgets,
    );
    expect(find.textContaining(_secret, findRichText: true), findsNothing);
    expect(find.textContaining('sig=', findRichText: true), findsNothing);
    await p.state.setHapticsEnabled(false);
    await tester.pumpAndSettle();
    expect(_dialog, findsOneWidget);

    p.catalog.stream = (_) => 'fixture://renewed';
    await tester.tap(_retry);
    await tester.pumpAndSettle();
    // Route animation is settled, but retry also awaits preferences retained
    // from the real-I/O bootstrap. Drive both queues until the engine plays.
    final clock = Stopwatch()..start();
    while (p.engine.plays == 0) {
      if (clock.elapsed > const Duration(seconds: 8)) {
        fail(
          'Retry did not play: resolves=${p.catalog.ids}, opened=${p.engine.urls}',
        );
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    expect(_dialog, findsNothing);
    expect(p.catalog.ids, [_first.id, _first.id, _first.id]);
    expect(p.engine.urls, ['fixture://renewed']);
    expect(p.engine.seeks, [_position]);
    expect(p.engine.plays, 1);
    expect(p.state.position, _position);
    expect(p.state.playing, isTrue);
    expect(p.state.playbackFailure, isNull);
  });

  _case(
    'dismissing an engine failure does not replay or reopen on notifications',
    (tester, p) async {
      await p.mount(tester);
      await p.select(_first);
      p.engine.fail();
      await tester.pumpAndSettle();
      expect(_dialog, findsOneWidget);
      expect(find.textContaining(_secret, findRichText: true), findsNothing);
      expect(find.textContaining('sig=', findRichText: true), findsNothing);
      final event = p.state.playbackFailure!;
      expect(event.message, isNot(contains(_secret)));
      expect(
        find.descendant(of: _dialog, matching: find.text(event.message)),
        findsOneWidget,
      );
      await p.state.setHapticsEnabled(false);
      await tester.pumpAndSettle();
      expect(_dialog, findsOneWidget);
      await tester.tap(_dismiss);
      await tester.pumpAndSettle();
      await p.state.setHapticsEnabled(true);
      await tester.pumpAndSettle();
      expect(_dialog, findsNothing);
      expect(p.state.playbackFailure, isNull);
      expect(p.state.current?.id, _first.id);
      expect(p.state.queue.map((t) => t.id), [_first.id]);
      expect(p.state.playing, isFalse);
      expect(p.state.position, _position);
      expect(p.engine.plays, 1);
      expect(p.engine.urls, ['fixture://${_first.id}']);
    },
  );

  _case('old dialog buttons cannot retry or dismiss another track failure', (
    tester,
    p,
  ) async {
    await p.mount(tester);
    await p.select(_first);
    p.engine.fail();
    await tester.pumpAndSettle();
    final oldRetry = tester.widget<ButtonStyleButton>(_retry).onPressed!;
    final oldDismiss = tester.widget<ButtonStyleButton>(_dismiss).onPressed!;
    await p.select(_second);
    p.engine.fail();
    await tester.pumpAndSettle();
    final event = p.state.playbackFailure!;
    expect(event.trackId, _second.id);
    oldRetry();
    oldDismiss();
    await tester.pumpAndSettle();
    expect(_dialog, findsOneWidget);
    expect(
      find.descendant(of: _dialog, matching: find.text(_second.title)),
      findsOneWidget,
    );
    expect(p.state.playbackFailure?.id, event.id);
    expect(p.catalog.ids, [_first.id, _second.id]);
    expect(p.engine.plays, 2);
    expect(p.state.playing, isFalse);
  });

  _case('device recovery and a superseded resolve never present a failure', (
    tester,
    p,
  ) async {
    await p.mount(tester);
    final reported = <String>[];
    p.state.addListener(() {
      final event = p.state.playbackFailure;
      if (event != null) reported.add(event.trackId);
    });
    await p.select(_first);
    p.engine.reports.add(
      const AudioFailure('output lost', AudioFailureKind.device),
    );
    await tester.pumpAndSettle();
    expect(p.engine.urls, ['fixture://${_first.id}', 'fixture://${_first.id}']);
    expect(_dialog, findsNothing);
    final slow = Completer<String?>();
    p.catalog.stream = (track) =>
        track.id == _first.id ? slow.future : 'fixture://replacement';
    p.state.playQueue([_first]);
    await tester.pump();
    // A seek on the opening track lets us await its late failure even after
    // the player's current generation and current open belong to the next one.
    final oldOpen = p.state.seekTo(_position);
    await p.select(_second);
    slow.completeError(StateError('stale resolve'));
    await oldOpen;
    await tester.pumpAndSettle();
    expect(_dialog, findsNothing);
    expect(reported, isEmpty);
    expect(p.engine.urls.last, 'fixture://replacement');
    expect(p.state.current?.id, _second.id);
    expect(p.state.playing, isTrue);
  });
}
