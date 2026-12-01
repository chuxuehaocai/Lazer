import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/audio_quality.dart';
import 'package:lazer_nextgen/data/catalog.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/gateway/gateway.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/state/playback_queue_store.dart';

const Track _track = Track(
  id: '4242',
  title: 'Auto resume fixture',
  artist: 'Test artist',
  album: 'Test album',
  duration: Duration(minutes: 4),
  coverSeed: 1,
);

class _Catalog extends Catalog {
  @override
  Future<GatewayLyrics?> lyricsFor(Track track) async => null;

  @override
  Future<String?> audioUrlFor(
    Track track, {
    AudioQuality quality = AudioQuality.exhigh,
    bool Function()? isCancelled,
  }) async => 'fixture://auto-resume';
}

class _Engine implements AudioEngine {
  @override
  bool active = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration? get duration => _track.duration;
  @override
  Stream<void> get completed => const Stream<void>.empty();
  int openCalls = 0;
  int playCalls = 0;

  @override
  Future<void> setUrl(String url) async {
    openCalls++;
    active = true;
  }

  @override
  Future<void> play() async => playCalls++;
  @override
  Future<void> pause() async {}
  @override
  Future<void> seek(Duration value) async => position = value;
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> stop() async => active = false;
  @override
  void dispose() {}
}

PlaybackQueueStore _playingSnapshot() {
  final String snapshot = jsonEncode(<String, Object?>{
    'index': 0,
    'tracks': <Object?>[_track.toJson()],
    'playing': true,
    'positionMs': const Duration(seconds: 42).inMilliseconds,
  });
  return PlaybackQueueStore(read: () async => snapshot, write: (_) async {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  test('the auto-resume switch persists across launches', () async {
    final AppState first = AppState(
      catalog: _Catalog(),
      queueStore: PlaybackQueueStore(read: () async => null, write: (_) async {}),
    );
    addTearDown(first.dispose);
    expect(first.autoResumePlayback, isTrue, reason: 'on by default');

    await first.setAutoResumePlayback(false);
    expect(first.autoResumePlayback, isFalse);
    expect(
      (await SharedPreferences.getInstance()).getBool(
        'lazer_auto_resume_playback',
      ),
      isFalse,
    );

    final AppState second = AppState(
      catalog: _Catalog(),
      queueStore: PlaybackQueueStore(read: () async => null, write: (_) async {}),
    );
    addTearDown(second.dispose);
    await second.bootstrap();
    expect(second.autoResumePlayback, isFalse);
  });

  test('a stored "off" restores the queue without starting playback', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'lazer_auto_resume_playback': false,
    });
    final _Engine engine = _Engine();
    final AppState state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      queueStore: _playingSnapshot(),
    );
    addTearDown(state.dispose);

    await state.bootstrap();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(state.autoResumePlayback, isFalse);
    expect(state.current?.id, _track.id, reason: 'the queue is still restored');
    expect(state.position, const Duration(seconds: 42));
    expect(state.playing, isFalse);
    expect(engine.openCalls, 0);
    expect(engine.playCalls, 0);
  });

  test('the default resumes the same snapshot', () async {
    final _Engine engine = _Engine();
    final AppState state = AppState(
      catalog: _Catalog(),
      audioEngine: engine,
      queueStore: _playingSnapshot(),
    );
    addTearDown(state.dispose);

    await state.bootstrap();
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
    while (engine.openCalls == 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(state.autoResumePlayback, isTrue);
    expect(state.current?.id, _track.id);
    expect(engine.openCalls, greaterThan(0));
    expect(state.playing, isTrue);
  });
}
