@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
// The browser test instantiates the same registered plugin as the app.
// ignore: depend_on_referenced_packages
import 'package:just_audio_web/just_audio_web.dart';
import 'package:lazer_nextgen/audio/audio_engine.dart';
import 'package:lazer_nextgen/audio/engine_factory_web.dart';
import 'package:lazer_nextgen/audio/synthetic_wave_pcm.dart';
import 'package:lazer_nextgen/audio/web_playback_analysis.dart';
import 'package:web/web.dart' as web;

// Run on Chrome with --autoplay-policy=no-user-gesture-required and
// --mute-audio in the browser launcher so CI can advance the media clock.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    JustAudioPlatform.instance = JustAudioPlugin();
    // The Flutter browser test has no generated plugin registrant. Answer the
    // Web audio_session configuration lookup so the first play can start.
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_session'),
      (_) async => null,
    );
    await AudioSession.instance;
  });

  test('reads the playing media, including a full window of silence', () async {
    final originalCreate = web.document.getProperty<JSFunction>(
      'createElement'.toJS,
    );
    final observed = _observeAudioElements();
    final player = _player();
    final url = _audioUrl();
    final samples = Float32List(2048);

    await player.setUrl(url);
    expect(
      web.document
          .getProperty<JSFunction>('createElement'.toJS)
          .strictEquals(observed.create)
          .toDart,
      isTrue,
    );
    final element = observed.elements.single;
    expect(element.src, url);
    expect(player.hasAnalysisSamples, isFalse);
    expect(player.analysisSampleRate, 0);
    expect(player.readAnalysisSamples(samples), 0);
    expect(observed.captures, isEmpty);

    await player.setVolume(0.2);
    unawaited(player.play());
    await _waitFor(() => element.currentTime > 0.15, 'media clock to advance');
    expect(observed.captures, isEmpty);
    expect(await _expectTone(player, 440), closeTo(0.4, 0.025));
    expect(observed.captures, [element]);
    expect(element.srcObject, isNull);
    expect(element.volume, closeTo(0.2, 0.00001));

    await player.seek(const Duration(milliseconds: 2200));
    await _waitFor(
      () =>
          element.currentTime > 2.35 &&
          player.readAnalysisSamples(samples) == samples.length &&
          samples.every((sample) => sample.abs() < 0.00001),
      'decoded silence',
    );
    expect(player.hasAnalysisSamples, isTrue);
    expect(player.analysisSampleRate, greaterThan(0));

    await player.pause();
    expect(player.hasAnalysisSamples, isFalse);
    expect(player.readAnalysisSamples(samples), 0);
    await player.stop();
    expect(player.analysisSampleRate, 0);

    await player.setUrl(url, initialPosition: const Duration(seconds: 4));
    expect(observed.elements, hasLength(2));
    final reopened = observed.elements.last;
    unawaited(player.play());
    await _expectTone(player, 880);
    expect(observed.captures.last, reopened);
    await player.dispose();
    expect(player.hasAnalysisSamples, isFalse);
    expect(player.readAnalysisSamples(samples), 0);
    observed.restore();
    expect(
      web.document
          .getProperty<JSFunction>('createElement'.toJS)
          .strictEquals(originalCreate)
          .toDart,
      isTrue,
    );
  });

  test('concurrent players keep separate elements for the same URL', () async {
    final observed = _observeAudioElements();
    final first = _player();
    final second = _player();
    final url = _audioUrl();
    await Future.wait([
      first.setUrl(url),
      second.setUrl(url, initialPosition: const Duration(seconds: 4)),
    ]);
    expect(observed.elements, hasLength(2));
    unawaited(first.play());
    unawaited(second.play());
    await Future.wait([_expectTone(first, 440), _expectTone(second, 880)]);
    expect(observed.captures, hasLength(2));
    await first.stop();
    expect(first.hasAnalysisSamples, isFalse);
    await _expectTone(second, 880);
  });

  test('waits for an audio track added after capture starts', () async {
    final observed = _observeAudioElements(delayTrack: true);
    final player = _player();
    await player.setUrl(_audioUrl());
    unawaited(player.play());
    final element = observed.elements.single;
    await _waitFor(() => element.currentTime > 0.1, 'media clock to advance');
    expect(player.hasAnalysisSamples, isFalse);
    expect(observed.captures, [element]);
    await _expectTone(player, 440);
    expect(observed.captures, [element]);
  });

  test(
    'the Web engine exposes PCM and applies the listening gain once',
    () async {
      final selection = await createAudioEngine();
      final engine = selection.engine;
      addTearDown(() async {
        await engine.stop();
        engine.dispose();
      });
      final samples = engine as AnalysisSampleSource;
      await engine.setUrl(_audioUrl());
      expect(samples.hasAnalysisSamples, isFalse);
      await engine.setVolume(0.25);
      await engine.play();
      expect(await _expectTone(samples, 440), closeTo(0.1, 0.01));

      await engine.setVolume(0);
      final silent = Float32List(2048);
      expect(samples.readAnalysisSamples(silent), silent.length);
      expect(silent, everyElement(0));
      await engine.pause();
      expect(samples.hasAnalysisSamples, isFalse);
    },
  );

  test(
    'a denied capture leaves transport and the original output intact',
    () async {
      final observed = _observeAudioElements(denyCapture: true);
      final player = _player();
      final url = _audioUrl();
      await player.setUrl(url);
      final element = observed.elements.single;
      unawaited(player.play());
      await _waitFor(
        () => element.currentTime > 0.15,
        'media clock to advance',
      );
      expect(player.hasAnalysisSamples, isFalse);
      expect(player.analysisSampleRate, 0);
      expect(player.readAnalysisSamples(Float32List(2048)), 0);
      expect(observed.captures, [element]);
      expect(element.src, url);
      expect(element.srcObject, isNull);
      expect(element.paused, isFalse);
      await _waitFor(() => element.currentTime > 0.35, 'continued playback');
    },
  );
}

WebAnalysisPlayer _player() {
  final player = WebAnalysisPlayer();
  addTearDown(player.dispose);
  return player;
}

String _audioUrl() {
  // The one WAV contains a tone, digital silence, and a different tone. This
  // checks that seeking or reopening never reads an earlier element's samples.
  const segment = Duration(seconds: 2);
  Uint8List tone(double frequency, double amplitude) => encodeSyntheticWave(
    SyntheticWaveSpec(
      duration: segment,
      frequencyHz: frequency,
      amplitude: amplitude,
      harmonics: const [1.0],
    ),
  );
  final first = tone(440, 0.4);
  final silence = tone(440, 0);
  final last = tone(880, 0.4);
  final wave = BytesBuilder(copy: false)
    ..add(first)
    ..add(Uint8List.sublistView(silence, 44))
    ..add(Uint8List.sublistView(last, 44));
  final bytes = wave.takeBytes();
  ByteData.sublistView(bytes)
    ..setUint32(4, bytes.length - 8, Endian.little)
    ..setUint32(40, bytes.length - 44, Endian.little);
  final url = web.URL.createObjectURL(
    web.Blob([bytes.toJS].toJS, web.BlobPropertyBag(type: 'audio/wav')),
  );
  addTearDown(() => web.URL.revokeObjectURL(url));
  return url;
}

Future<double> _expectTone(
  AnalysisSampleSource source,
  double frequency,
) async {
  final samples = Float32List(1024);
  var peak = 0.0;
  await _waitFor(() {
    if (source.readAnalysisSamples(samples) != samples.length) return false;
    int crossings = 0;
    peak = samples.first.abs();
    for (var i = 1; i < samples.length; i++) {
      if (samples[i - 1] <= 0 && samples[i] > 0) crossings++;
      peak = math.max(peak, samples[i].abs());
    }
    final resolution = source.analysisSampleRate / samples.length;
    return peak > 0.02 &&
        (crossings * resolution - frequency).abs() < resolution;
  }, '$frequency Hz from the playing audio');
  return peak;
}

Future<void> _waitFor(bool Function() condition, String description) async {
  final clock = Stopwatch()..start();
  while (!condition()) {
    if (clock.elapsed > const Duration(seconds: 4)) {
      fail('Timed out waiting for $description');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

({
  JSFunction create,
  List<web.HTMLAudioElement> elements,
  List<web.HTMLAudioElement> captures,
  void Function() restore,
})
_observeAudioElements({bool denyCapture = false, bool delayTrack = false}) {
  final document = web.document;
  final original = document['createElement'] as JSFunction;
  final elements = <web.HTMLAudioElement>[];
  final captures = <web.HTMLAudioElement>[];
  final observed = ((JSObject receiver, JSString tag, [JSAny? options]) {
    final result = options == null
        ? original.callAsFunction(receiver, tag)
        : original.callAsFunction(receiver, tag, options);
    if (tag.toDart == 'audio') {
      final audio = result as web.HTMLAudioElement;
      // The capture runs before the element's output mute. Mute the fixture
      // itself so the test also runs on headless hosts without an audio device.
      audio.muted = true;
      elements.add(audio);
      final capture = audio['captureStream'] as JSFunction;
      audio['captureStream'] = (() {
        captures.add(audio);
        if (denyCapture) throw StateError('Capture denied');
        final stream = capture.callAsFunction(audio) as web.MediaStream;
        if (!delayTrack) return stream;
        final delayed = web.MediaStream();
        Timer(const Duration(milliseconds: 100), () {
          delayed.addTrack(stream.getAudioTracks().toDart.single);
          delayed.dispatchEvent(web.Event('addtrack'));
        });
        return delayed;
      }).toJS;
    }
    return result;
  }).toJSCaptureThis;
  document.setProperty('createElement'.toJS, observed);
  void restore() => document.delete('createElement'.toJS);
  addTearDown(restore);
  return (
    create: observed,
    elements: elements,
    captures: captures,
    restore: restore,
  );
}
