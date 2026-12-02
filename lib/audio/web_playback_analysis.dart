import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:web/web.dart' as web;

import 'audio_engine.dart';

final _analysisOwner = Object();

/// Reads the audio rendered by this player's HTML element through a capture
/// stream. The element continues to own playback and the output device.
class WebAnalysisPlayer extends AudioPlayer with AnalysisSampleSource {
  WebAnalysisPlayer()
    : super(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        androidApplyAudioAttributes: false,
      ) {
    final platform = JustAudioPlatform.instance;
    if (platform is! _AnalysisPlatform) {
      JustAudioPlatform.instance = _AnalysisPlatform(platform);
    }
  }

  static const _sourceEvents = ['emptied', 'loadstart'];
  static const _mediaEvents = [
    ..._sourceEvents,
    'pause',
    'ended',
    'seeking',
    'waiting',
    'error',
  ];
  static const _idleTimeout = Duration(seconds: 1);

  web.HTMLAudioElement? _element;
  JSFunction? _resetListener;
  web.MediaStream? _stream;
  JSFunction? _trackAdded;
  _PlaybackCapture? _capture;
  bool _captureUnavailable = false;
  bool _disposed = false;
  int _generation = 0;
  Timer? _idleTimer;
  double _lastDemandMs = 0;

  // just_audio initializes the platform player inside an async load or play.
  // The zone ties the new element to this player even across concurrent loads.
  Future<T> _withOwner<T>(Future<T> Function() operation) =>
      runZoned(operation, zoneValues: {_analysisOwner: (this, _generation)});

  @override
  Future<Duration?> load() {
    _resetCapture();
    return _withOwner(super.load);
  }

  @override
  Future<void> play() => _withOwner(super.play);

  @override
  Future<Duration?> setClip({Duration? start, Duration? end, dynamic tag}) {
    _resetCapture();
    return _withOwner(() => super.setClip(start: start, end: end, tag: tag));
  }

  @override
  Future<void> stop() {
    _generation++;
    _setElement(null);
    return super.stop();
  }

  @override
  Future<void> dispose() {
    _disposed = true;
    _setElement(null);
    return super.dispose();
  }

  void _setElement(web.HTMLAudioElement? element) {
    final listener = _resetListener;
    if (listener != null) {
      for (final event in _mediaEvents) {
        _element?.removeEventListener(event, listener);
      }
      _resetListener = null;
    }
    _resetCapture();
    _element = element;
  }

  void _observeMediaChanges(web.HTMLAudioElement element) {
    if (_resetListener != null) return;
    final listener = ((web.Event event) {
      if (_sourceEvents.contains(event.type)) {
        _resetCapture();
      } else {
        _releaseCapture();
      }
    }).toJS;
    _resetListener = listener;
    for (final event in _mediaEvents) {
      element.addEventListener(event, listener);
    }
  }

  void _resetCapture() {
    _captureUnavailable = false;
    _releaseCapture();
  }

  void _releaseCapture() {
    _idleTimer?.cancel();
    _idleTimer = null;
    _capture?.close();
    _capture = null;
    final stream = _stream;
    if (stream != null) {
      final listener = _trackAdded;
      if (listener != null) stream.removeEventListener('addtrack', listener);
      for (final track in stream.getTracks().toDart) {
        track.stop();
      }
    }
    _trackAdded = null;
    _stream = null;
  }

  web.MediaStream? _tryCaptureStream(web.HTMLAudioElement element) {
    try {
      final method = element['captureStream'] ?? element['mozCaptureStream'];
      if (method == null || !method.typeofEquals('function')) return null;
      return (method as JSFunction).callAsFunction(element) as web.MediaStream;
    } catch (_) {
      // Playable cross-origin resources can be inaccessible to captureStream.
      return null;
    }
  }

  _PlaybackCapture? _captureForReading() {
    final element = _element;
    if (element == null ||
        _captureUnavailable ||
        !playing ||
        web.document.hidden ||
        element.paused ||
        element.ended ||
        element.seeking ||
        element.readyState < web.HTMLMediaElement.HAVE_FUTURE_DATA) {
      return null;
    }
    // Visible waveform readers drive capture. A preloaded or paused player
    // never creates a Web Audio graph, and a hidden waveform gives up its tap.
    _lastDemandMs = web.window.performance.now();
    final current = _capture;
    if (current != null) return current;
    if (_trackAdded != null) return null;
    _observeMediaChanges(element);
    final stream = _stream ??= _tryCaptureStream(element);
    if (stream == null) {
      _captureUnavailable = true;
      return null;
    }
    _idleTimer ??= Timer.periodic(_idleTimeout, (_) {
      if (web.document.hidden ||
          web.window.performance.now() - _lastDemandMs >=
              _idleTimeout.inMilliseconds) {
        _releaseCapture();
      }
    });
    final tracks = stream.getAudioTracks().toDart;
    if (tracks.isEmpty) {
      // A capture stream can publish its track after captureStream returns.
      // The next visible read can connect it without creating another stream.
      final listener = ((web.Event _) {
        stream.removeEventListener('addtrack', _trackAdded);
        _trackAdded = null;
      }).toJS;
      _trackAdded = listener;
      stream.addEventListener('addtrack', listener);
      return null;
    }
    final track = tracks.first;
    final input = tracks.length == 1 ? stream : web.MediaStream([track].toJS);
    final capture = _PlaybackCapture.tryStart(input, track);
    if (capture == null) {
      _captureUnavailable = true;
      _releaseCapture();
    }
    return _capture = capture;
  }

  @override
  bool get hasAnalysisSamples => _captureForReading()?.ready ?? false;

  @override
  double get analysisSampleRate => _captureForReading()?.sampleRate ?? 0;

  @override
  int readAnalysisSamples(Float32List out) =>
      out.isEmpty ? 0 : (_captureForReading()?.read(out) ?? 0);
}

class _PlaybackCapture {
  _PlaybackCapture(this._context, this._input, this._analyser, this._track)
    : sampleRate = _context.sampleRate,
      _freshAfter = _context.currentTime + _windowSize / _context.sampleRate;

  static const _windowSize = 2048;
  final web.AudioContext _context;
  final web.MediaStreamAudioSourceNode _input;
  final web.AnalyserNode _analyser;
  final web.MediaStreamTrack _track;
  final double sampleRate;
  final double _freshAfter;
  final _buffer = JSFloat32Array.withLength(_windowSize);
  // The JS-owned buffer and its Dart view share storage on JS and Wasm.
  late final Float32List _samples = _buffer.toDart;

  static _PlaybackCapture? tryStart(
    web.MediaStream stream,
    web.MediaStreamTrack track,
  ) {
    web.AudioContext? context;
    try {
      context = web.AudioContext(
        web.AudioContextOptions(sinkId: web.AudioSinkOptions(type: 'none')),
      );
      final input = context.createMediaStreamSource(stream);
      final analyser = context.createAnalyser()..fftSize = _windowSize;
      // An analyser works with its output disconnected. Only the existing
      // media element sends audio to the listener.
      input.connect(analyser);
      if (context.state == 'suspended') _settle(context.resume());
      return _PlaybackCapture(context, input, analyser, track);
    } catch (_) {
      if (context != null) _settle(context.close());
      return null;
    }
  }

  static void _settle(JSPromise<JSAny?> operation) {
    unawaited(operation.toDart.then<void>((_) {}, onError: (Object _) {}));
  }

  bool get ready =>
      _context.state == 'running' &&
      _context.currentTime >= _freshAfter &&
      _track.readyState == 'live' &&
      !_track.muted;

  int read(Float32List out) {
    if (!ready) return 0;
    _analyser.getFloatTimeDomainData(_buffer);
    final length = math.min(out.length, _windowSize);
    out.setRange(0, length, _samples, _windowSize - length);
    return length;
  }

  void close() {
    _input.disconnect();
    _settle(_context.close());
  }
}

class _AnalysisPlatform extends JustAudioPlatform {
  _AnalysisPlatform(this._delegate);

  final JustAudioPlatform _delegate;
  final _players = <String, WebAnalysisPlayer>{};

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final binding = Zone.current[_analysisOwner];
    if (binding is! (WebAnalysisPlayer, int)) return _delegate.init(request);
    final (owner, generation) = binding;
    final (opening, element) = _observeElement(() => _delegate.init(request));
    final player = await opening;
    if (element != null &&
        !owner._disposed &&
        owner._generation == generation) {
      _players[request.id] = owner;
      owner._setElement(element);
    }
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) {
    _players.remove(request.id)?._setElement(null);
    return _delegate.disposePlayer(request);
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) {
    for (final player in _players.values) {
      player._setElement(null);
    }
    _players.clear();
    return _delegate.disposeAllPlayers(request);
  }
}

@JS('Object.getOwnPropertyDescriptor')
external JSObject? _getOwnPropertyDescriptor(
  JSObject object,
  JSString property,
);

@JS('Object.defineProperty')
external void _defineProperty(
  JSObject object,
  JSString property,
  JSObject value,
);

extension type _ElementObserver._(JSObject _) implements JSObject {
  external factory _ElementObserver({
    required JSFunction value,
    required bool configurable,
  });
}

/// just_audio_web 0.4.16 constructs its private, detached audio element
/// synchronously in init. Observe only that call, then restore the document
/// method before awaiting the platform result.
(Future<AudioPlayerPlatform>, web.HTMLAudioElement?) _observeElement(
  Future<AudioPlayerPlatform> Function() initialize,
) {
  final document = web.document;
  final property = 'createElement'.toJS;
  final previous = _getOwnPropertyDescriptor(document, property);
  final original = document.getProperty<JSFunction>(property);
  web.HTMLAudioElement? element;
  final observe = ((JSObject receiver, JSString tag, [JSAny? options]) {
    final created = options == null
        ? original.callAsFunction(receiver, tag)
        : original.callAsFunction(receiver, tag, options);
    if (tag.toDart == 'audio' && created != null) {
      element ??= created as web.HTMLAudioElement;
    }
    return created;
  }).toJSCaptureThis;
  try {
    _defineProperty(
      document,
      property,
      _ElementObserver(value: observe, configurable: true),
    );
  } catch (_) {
    return (initialize(), null);
  }
  try {
    return (initialize(), element);
  } finally {
    if (previous == null) {
      document.delete(property);
    } else {
      _defineProperty(document, property, previous);
    }
  }
}
