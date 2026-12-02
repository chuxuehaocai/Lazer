import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/data/models.dart';
import 'package:lazer_nextgen/state/app_state.dart';
import 'package:lazer_nextgen/widgets/apple_like_waves.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A native session publishing a steady tone: what `lazer_audio_read_samples`
/// hands back once a source is open.
class _ToneEngine with AnalysisSampleSource implements AudioEngine {
  _ToneEngine({this.frequency = 1000});

  final double frequency;
  double rate = 44100;
  int reads = 0;
  VoidCallback? afterRead;

  @override
  bool hasAnalysisSamples = true;

  @override
  double get analysisSampleRate => rate;

  @override
  int readAnalysisSamples(Float32List out) {
    reads++;
    final int count = math.min(out.length, 2048);
    for (int index = 0; index < count; index++) {
      out[index] = .5 * math.sin(2 * math.pi * frequency * index / rate);
    }
    afterRead?.call();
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

/// Playback transport with no analysis capability.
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

class _PlaybackState extends AppState {
  _PlaybackState(this.engine, {this.playing = true, this.audioReady = true})
    : super(audioEngine: engine);

  AudioEngine engine;
  Track track = _track;

  @override
  AudioEngine get audioEngine => engine;

  @override
  bool playing;

  @override
  bool audioReady;

  void report({required bool playing, bool ready = true}) {
    this.playing = playing;
    audioReady = ready;
    notifyListeners();
  }

  @override
  Track get current => track;

  @override
  Duration get precisePosition => const Duration(seconds: 42);

  @override
  double get volume => .8;
}

Future<void> _mount(
  WidgetTester tester,
  AppState state, {
  bool reduceMotion = false,
  bool visible = true,
  bool tickerEnabled = true,
  Color color = Colors.blue,
  List<int> bandCounts = const [6],
}) => tester.pumpWidget(
  MediaQuery(
    data: MediaQueryData(disableAnimations: reduceMotion),
    child: Visibility.maintain(
      visible: visible,
      child: TickerMode(
        enabled: tickerEnabled,
        child: Center(
          child: SizedBox(
            width: 80,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final count in bandCounts)
                  AppleLikeWaves(
                    key: ValueKey(count),
                    state: state,
                    bandCount: count,
                    color: color,
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  ),
);

Future<void> _frames(WidgetTester tester, int count) async {
  for (int frame = 0; frame < count; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

List<double> _heights(WidgetTester tester, [int index = 0]) {
  final RenderCustomPaint waves = tester.renderObject(
    find.byType(CustomPaint).at(index),
  );
  final canvas = TestRecordingCanvas();
  waves.paint(TestRecordingPaintingContext(canvas), Offset.zero);
  return [
    for (final call in canvas.invocations)
      if (call.invocation.memberName == #drawRRect)
        (call.invocation.positionalArguments.first as RRect).height,
  ];
}

double _peak(WidgetTester tester) => _heights(tester).reduce(math.max);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('each animated frame reads the engine PCM', (tester) async {
    final _ToneEngine engine = _ToneEngine();
    final AppState state = _PlaybackState(engine);
    addTearDown(state.dispose);
    await _mount(tester, state);
    expect(find.byKey(const ValueKey<String>('apple-like-waves')), findsOne);
    await _frames(tester, 4);
    expect(engine.reads, greaterThanOrEqualTo(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a 12-bar header and a later 3-bar row read one window per frame',
    (tester) async {
      final engine = _ToneEngine(frequency: 120);
      final state = _PlaybackState(engine);
      addTearDown(state.dispose);
      await _mount(tester, state, bandCounts: [12]);
      await _frames(tester, 16);
      await _mount(tester, state, bandCounts: [12, 3]);

      final start = engine.reads;
      for (var i = 0; i < 8; i++) {
        await tester.pump(
          i.isEven ? const Duration(milliseconds: 16) : Duration.zero,
        );
        expect(engine.reads, start + i + 1);
      }
      await _frames(tester, 24);
      final playingReads = engine.reads;
      expect(playingReads, start + 32);
      final header = _heights(tester);
      final row = _heights(tester, 1);
      expect(header, hasLength(12));
      expect(row, hasLength(3));
      expect(header.reduce(math.max), greaterThan(4));
      expect(row.reduce(math.max), greaterThan(4));

      state.report(playing: false);
      await _frames(tester, 4);
      expect(engine.reads, playingReads);
      for (final (index, before) in [header, row].indexed) {
        expect(
          _heights(tester, index).reduce(math.max),
          inExclusiveRange(4, before.reduce(math.max)),
        );
      }
      state.report(playing: true);
      await _frames(tester, 3);
      expect(engine.reads, playingReads + 3);
      // Removing the header leaves the row's own ticker and envelope active.
      await _mount(tester, state, bandCounts: [3]);
      final beforeSingle = engine.reads;
      await _frames(tester, 2);
      expect(engine.reads, beforeSingle + 2);
      expect(_heights(tester), hasLength(3));
    },
  );

  testWidgets(
    'a new engine, track or sample rate invalidates a frame already read',
    (tester) async {
      final engine = _ToneEngine();
      final nextEngine = _ToneEngine(frequency: 120);
      final state = _PlaybackState(engine);
      addTearDown(state.dispose);
      await _mount(tester, state, bandCounts: [12, 3]);
      await _frames(tester, 2);
      // The header reads the old input, then the row reaches the changed input
      // before the same frame ends. Subsequent stable frames share one read.
      Future<void> changeAfterHeader(VoidCallback change) async {
        engine.afterRead = () {
          engine.afterRead = null;
          change();
        };
        await _frames(tester, 1);
      }

      final start = engine.reads;
      await changeAfterHeader(() => engine.rate = 48000);
      expect(engine.reads, start + 2);
      await changeAfterHeader(() {
        state.track = const Track(
          id: 'next',
          title: 'Next',
          artist: 'Artist',
          album: 'Album',
          duration: Duration(minutes: 2),
          coverSeed: 7,
        );
      });
      expect(engine.reads, start + 4);
      await changeAfterHeader(() => state.engine = nextEngine);
      expect(engine.reads, start + 5);
      expect(nextEngine.reads, 1);
      await _frames(tester, 3);
      expect(engine.reads, start + 5);
      expect(nextEngine.reads, 4);
    },
  );

  testWidgets('playing without a PCM tap leaves the capsules at rest', (
    tester,
  ) async {
    final state = _PlaybackState(_OpaqueEngine());
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets(
    'loss of live PCM clears the previous spectrum until it returns',
    (tester) async {
      final engine = _ToneEngine();
      final state = _PlaybackState(engine);
      addTearDown(state.dispose);
      await _mount(tester, state);
      await _frames(tester, 12);
      expect(_peak(tester), greaterThan(4));
      engine.hasAnalysisSamples = false;
      await _frames(tester, 2);
      expect(_heights(tester), List<double>.filled(6, 4));
      engine.hasAnalysisSamples = true;
      await _frames(tester, 12);
      expect(_peak(tester), greaterThan(4));
    },
  );

  testWidgets('an idle session rests flat and stops reading the engine', (
    tester,
  ) async {
    final _ToneEngine engine = _ToneEngine();
    final AppState state = _PlaybackState(
      engine,
      playing: false,
      audioReady: false,
    );
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 3);
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(engine.reads, 0);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('pause paints the spring return and the exact resting frame', (
    tester,
  ) async {
    final engine = _ToneEngine();
    final state = _PlaybackState(engine);
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    final playing = _peak(tester);
    final reads = engine.reads;
    expect(playing, greaterThan(8));

    state.report(playing: false);
    await tester.pump();
    expect(_peak(tester), closeTo(playing, .1));
    await _frames(tester, 4);
    final falling = _peak(tester);
    expect(falling, inExclusiveRange(4, playing));
    state.report(playing: false);
    await _frames(tester, 4);
    expect(_peak(tester), inExclusiveRange(4, falling));

    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(tester.binding.transientCallbackCount, 0);
    expect(engine.reads, reads);
  });

  testWidgets(
    'spring frames repaint the same CustomPaint through the final resting frame',
    (tester) async {
      final state = _PlaybackState(_ToneEngine());
      addTearDown(state.dispose);
      await _mount(tester, state);
      final canvas = find.byType(CustomPaint);
      final config = tester.widget<CustomPaint>(canvas);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.descendant(
          of: find.byType(AppleLikeWaves),
          matching: find.byType(RepaintBoundary),
        ),
      );
      Layer picture() => boundary.debugLayer!.firstChild!;
      final firstPicture = picture();
      await _frames(tester, 24);
      expect(tester.widget<CustomPaint>(canvas), same(config));
      expect(picture(), isNot(same(firstPicture)));
      final playing = _peak(tester);
      expect(playing, greaterThan(8));

      state.report(playing: false);
      await _frames(tester, 4);
      expect(_peak(tester), inExclusiveRange(4, playing));
      final fallingPicture = picture();
      await tester.pump(const Duration(seconds: 2));
      expect(tester.widget<CustomPaint>(canvas), same(config));
      final restingPicture = picture();
      expect(restingPicture, isNot(same(fallingPicture)));
      expect(_heights(tester), List<double>.filled(6, 4));
      await tester.pump(const Duration(milliseconds: 16));
      expect(picture(), same(restingPicture));

      await _mount(tester, state, color: Colors.red);
      expect(
        tester
            .widget<CustomPaint>(canvas)
            .painter!
            .shouldRepaint(config.painter!),
        isTrue,
      );
      expect(canvas, paints..rrect(color: Colors.red));
      state.report(playing: true);
      await _frames(tester, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.binding.transientCallbackCount, 0);
    },
  );

  testWidgets('buffering and a quick replay retarget the moving capsules', (
    tester,
  ) async {
    final engine = _ToneEngine();
    final state = _PlaybackState(engine);
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    final playing = _peak(tester);
    final reads = engine.reads;

    // The engine can stop being ready before the transport reports pause.
    state.report(playing: true, ready: false);
    await _frames(tester, 3);
    final buffering = _peak(tester);
    expect(buffering, inExclusiveRange(4, playing));
    state.report(playing: false, ready: false);
    await _frames(tester, 2);
    state.report(playing: true, ready: false);
    await _frames(tester, 1);
    final falling = _peak(tester);
    expect(falling, inExclusiveRange(4, buffering));
    expect(engine.reads, reads);

    state.report(playing: true);
    await _frames(tester, 1);
    expect(_peak(tester), closeTo(falling, (falling - 4) * .3));
    expect(engine.reads, greaterThan(reads));
    await _frames(tester, 60);
    expect(_peak(tester), closeTo(playing, .1));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
  });

  testWidgets('a frame gap before the pause leaves the return visible', (
    tester,
  ) async {
    final engine = _ToneEngine();
    final state = _PlaybackState(engine);
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    final playing = _peak(tester);
    final reads = engine.reads;

    // The next frame is a second late, but playback paused only 16 ms ago.
    Timer(
      const Duration(milliseconds: 984),
      () => state.report(playing: false),
    );
    await tester.pump(const Duration(seconds: 1));
    final firstPauseFrame = _peak(tester);
    expect(firstPauseFrame, greaterThan(4 + (playing - 4) * .8));
    await _frames(tester, 4);
    expect(_peak(tester), inExclusiveRange(4, firstPauseFrame));
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(engine.reads, reads);
  });

  testWidgets('a delayed frame finishes a visible pause on time', (
    tester,
  ) async {
    final state = _PlaybackState(_ToneEngine());
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    final playing = _peak(tester);

    state.report(playing: false);
    await tester.pump(const Duration(milliseconds: 180));
    expect(_peak(tester), inExclusiveRange(4, 4 + (playing - 4) / 2));
    await tester.pump(const Duration(seconds: 2));
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('Reduce Motion ends a settling frame and keeps playback static', (
    tester,
  ) async {
    final engine = _ToneEngine();
    final state = _PlaybackState(engine);
    addTearDown(state.dispose);
    await _mount(tester, state);
    await _frames(tester, 24);
    state.report(playing: false);
    await _frames(tester, 3);
    expect(_peak(tester), greaterThan(4));

    await _mount(tester, state, reduceMotion: true);
    expect(_heights(tester), List<double>.filled(6, 4));
    expect(tester.binding.transientCallbackCount, 0);
    state.report(playing: true);
    await tester.pump();
    final staticHeights = _heights(tester);
    final reads = engine.reads;
    await _frames(tester, 6);
    expect(_heights(tester), staticHeights);
    expect(engine.reads, reads);
    expect(tester.binding.transientCallbackCount, 0);

    await _mount(tester, state);
    await _frames(tester, 4);
    expect(engine.reads, greaterThan(reads));
    expect(_peak(tester), greaterThan(4));
  });

  testWidgets(
    'a hidden app drops the tail and an unfocused window can animate',
    (tester) async {
      final engine = _ToneEngine();
      final state = _PlaybackState(engine);
      addTearDown(state.dispose);
      await _mount(tester, state);
      await _frames(tester, 24);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      final reads = engine.reads;
      await _frames(tester, 2);
      expect(engine.reads, greaterThan(reads));

      state.report(playing: false);
      await _frames(tester, 3);
      expect(_peak(tester), greaterThan(4));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(tester.binding.transientCallbackCount, 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(_heights(tester), List<double>.filled(6, 4));
      expect(tester.binding.transientCallbackCount, 0);
    },
  );

  for (final hide in [true, false]) {
    final gate = hide ? 'Visibility' : 'TickerMode';
    testWidgets('$gate parks retained waves and resumes from live state', (
      tester,
    ) async {
      final engine = _ToneEngine();
      final state = _PlaybackState(engine);
      addTearDown(state.dispose);
      await _mount(tester, state);
      await _frames(tester, 24);
      await _mount(tester, state, visible: !hide, tickerEnabled: hide);
      final reads = engine.reads;
      await _frames(tester, 4);
      expect(engine.reads, reads);
      expect(tester.binding.transientCallbackCount, 0);

      state.report(playing: false);
      await _mount(tester, state);
      expect(_heights(tester), List<double>.filled(6, 4));
      expect(tester.binding.transientCallbackCount, 0);
      state.report(playing: true);
      await _frames(tester, 4);
      expect(_peak(tester), greaterThan(4));
      expect(engine.reads, greaterThan(reads));

      state.report(playing: false);
      await _frames(tester, 2);
      expect(_peak(tester), greaterThan(4));
      await _mount(tester, state, visible: !hide, tickerEnabled: hide);
      await _mount(tester, state);
      expect(_heights(tester), List<double>.filled(6, 4));
      expect(tester.binding.transientCallbackCount, 0);
    });
  }
}
