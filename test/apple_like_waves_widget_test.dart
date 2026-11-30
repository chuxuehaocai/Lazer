import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/widgets/apple_like_waves.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A native session publishing a steady tone: what `lazer_audio_read_samples`
/// hands back once a source is open.
class _ToneEngine with AnalysisSampleSource implements AudioEngine {
  static const double rate = 44100;
  static const double frequency = 1000;
  int reads = 0;

  @override
  bool get hasAnalysisSamples => true;

  @override
  double get analysisSampleRate => rate;

  @override
  int readAnalysisSamples(Float32List out) {
    reads++;
    final int count = math.min(out.length, 2048);
    for (int index = 0; index < count; index++) {
      out[index] = .5 * math.sin(2 * math.pi * frequency * index / rate);
    }
    return count;
  }

  @override
  bool get active => true;
  @override
  Duration get position => const Duration(seconds: 30);
  @override
  Duration? get duration => const Duration(minutes: 3);
  @override
  Stream<void> get completed => const Stream<void>.empty();
  @override
  Future<void> pause() async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setUrl(String url) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> stop() async {}
  @override
  void dispose() {}
}

/// An engine without a PCM tap: just_audio, media_kit, `mpv`.
class _OpaqueEngine implements AudioEngine {
  int volumeWrites = 0;

  @override
  bool get active => true;
  @override
  Duration get position => const Duration(seconds: 30);
  @override
  Duration? get duration => const Duration(minutes: 3);
  @override
  Stream<void> get completed => const Stream<void>.empty();
  @override
  Future<void> pause() async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setUrl(String url) async {}
  @override
  Future<void> setVolume(double volume) async => volumeWrites++;
  @override
  Future<void> stop() async {}
  @override
  void dispose() {}
}

const Track _track = Track(
  id: 'waves-track',
  title: 'Waves',
  artist: 'Artist',
  album: 'Album',
  duration: Duration(minutes: 3),
  coverSeed: 5,
);

/// A playing session, so the widget's ticker runs without a real decoder.
class _PlayingState extends AppState {
  _PlayingState(AudioEngine engine) : super(audioEngine: engine);

  @override
  bool get playing => true;

  @override
  bool get audioReady => true;

  @override
  Track? get current => _track;

  @override
  Duration get precisePosition => const Duration(seconds: 42);

  @override
  double get volume => .8;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('each animated frame reads the engine PCM', (tester) async {
    final _ToneEngine engine = _ToneEngine();
    final AppState state = _PlayingState(engine);
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: AppleLikeWaves(state: state, bandCount: 6),
      ),
    );
    expect(find.byKey(const ValueKey<String>('apple-like-waves')), findsOne);
    for (int frame = 0; frame < 4; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(engine.reads, greaterThanOrEqualTo(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an engine without a tap keeps animating on the fallback', (
    tester,
  ) async {
    final _OpaqueEngine engine = _OpaqueEngine();
    final AppState state = _PlayingState(engine);
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: AppleLikeWaves(state: state, bandCount: 6),
      ),
    );
    for (int frame = 0; frame < 4; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byKey(const ValueKey<String>('apple-like-waves')), findsOne);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an idle session rests flat and stops reading the engine', (
    tester,
  ) async {
    final _ToneEngine engine = _ToneEngine();
    final AppState state = _IdleState(engine);
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(
        showSemanticsDebugger: false,
        home: AppleLikeWaves(state: state, bandCount: 6),
      ),
    );
    for (int frame = 0; frame < 3; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(engine.reads, 0);
    expect(tester.takeException(), isNull);
  });
}

/// A session with a track loaded but not playing.
class _IdleState extends AppState {
  _IdleState(AudioEngine engine) : super(audioEngine: engine);

  @override
  bool get playing => false;

  @override
  bool get audioReady => false;

  @override
  Track? get current => _track;

  @override
  Duration get precisePosition => Duration.zero;

  @override
  double get volume => .8;
}
