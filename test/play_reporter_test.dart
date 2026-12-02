import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/listening/play_reporter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/music_gateway.dart';

class _Gateway extends TestMusicGateway {
  @override
  Future<FixtureLoginStatus> fixtureLoginWithCookie(String value) async =>
      FixtureLoginStatus(
        profile: FixtureProfile(userId: int.parse(value), nickname: 'Listener'),
      );

  @override
  Set<MusicCapability> get capabilities => {MusicCapability.scrobble};
  final reports = <(String, int, bool)>[];
  bool offline = false;
  Completer<void>? uploading;

  @override
  Future<void> scrobble(
    MusicId song, {
    required Duration played,
    bool submission = true,
    DateTime? time,
  }) async {
    if (offline) throw StateError('offline');
    await uploading?.future;
    reports.add((song.value, played.inSeconds, submission));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Gateway gateway;
  late PlayReporter reporter;
  late bool resolving;
  late int submissions;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    gateway = _Gateway();
    await gateway.loginWithCookie('7');
    resolving = false;
    submissions = 0;
    reporter = PlayReporter(
      GatewayRegistry()..add(gateway),
      isResolving: () => resolving,
      onSubmission: (_) async {
        submissions++;
      },
    );
    addTearDown(reporter.dispose);
  });

  Track song(String name, int seconds) => Track(
    id: gateway.id(MusicEntityKind.song, name).cacheKey,
    title: name,
    artist: '',
    album: '',
    duration: Duration(seconds: seconds),
    coverSeed: 0,
  );

  test(
    'a seek or pause adds no time and a replay starts a fresh count',
    () async {
      final track = song('short', 20);
      void sample(int at) => reporter.sample(track, Duration(seconds: at));
      sample(0);
      sample(5);
      sample(17); // seek
      sample(2); // seek back
      await reporter.flush(force: true); // pause
      expect(gateway.reports, [('short', 0, false)]);
      sample(2);
      sample(7);
      sample(12);
      reporter.endSession();
      sample(0);
      await reporter.flush();
      expect(gateway.reports, [
        ('short', 0, false),
        ('short', 10, true),
        ('short', 0, false),
      ]);
      expect(submissions, 1);
    },
  );

  test(
    'long tracks qualify at 30 seconds and concurrent flushes upload once',
    () async {
      final track = song('long', 180);
      for (var at = 0; at <= 30; at += 5) {
        reporter.sample(track, Duration(seconds: at));
      }
      resolving = true;
      await reporter.flush();
      expect(gateway.reports, isEmpty);
      gateway.uploading = Completer<void>();
      final first = reporter.flush(force: true);
      await Future<void>.delayed(Duration.zero);
      final second = reporter.flush(force: true);
      gateway.uploading!.complete();
      await Future.wait([first, second]);
      expect(gateway.reports, [('long', 0, false), ('long', 30, true)]);
      expect(submissions, 1);
    },
  );

  test(
    'offline reports survive restart and wait for their original account',
    () async {
      final prefs = await SharedPreferences.getInstance();
      const key = 'lazer_play_uploads';
      final stored = {
        'account': gateway.cacheNamespace,
        'songId': song('saved', 15).id,
        'kind': 'play',
        'seconds': 8,
      };
      await prefs.setString(key, jsonEncode([stored]));
      gateway.offline = true;
      reporter.sample(song('new', 90), Duration.zero);
      await Future<void>.delayed(Duration.zero);
      reporter.restore(prefs); // Bootstrap can finish after the first sample.
      await reporter.flush();
      expect(jsonDecode(prefs.getString(key)!), hasLength(2));
      reporter.dispose();

      final restored = PlayReporter(
        GatewayRegistry()..add(gateway),
        isResolving: () => false,
        onSubmission: (_) async {},
      )..restore(prefs);
      addTearDown(restored.dispose);
      gateway.offline = false;
      await gateway.loginWithCookie('8');
      await restored.flush();
      expect(gateway.reports, isEmpty);
      await gateway.loginWithCookie('7');
      await restored.flush();
      expect(gateway.reports, [('saved', 8, true), ('new', 0, false)]);
      expect(jsonDecode(prefs.getString(key)!), isEmpty);
    },
  );
}
