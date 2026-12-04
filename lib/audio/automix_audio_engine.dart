import '../utils/media_requests.dart';
import 'audio_operation_queue.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';

import 'audio_engine.dart';
import 'playback_http.dart';
import 'playback_pcm.dart';

/// The portable transition plan used when the full offline AutoMix renderer is
/// unavailable.  The Python project uses beat grids and stem analysis to find
/// a handoff; this plan keeps the same important invariant (an overlap with a
/// musical length) without requiring a Python runtime, model download, FFmpeg,
/// or Rubber Band on the target device.
class AutoMixTransitionPlanner {
  const AutoMixTransitionPlanner({this.maximum = const Duration(seconds: 5)});

  final Duration maximum;

  Duration duration({Duration? outgoing, Duration? incoming}) {
    final int maxMs = maximum.inMilliseconds.clamp(500, 30 * 1000);
    int upper = maxMs;
    if (outgoing != null && outgoing > Duration.zero) {
      upper = math.min(
        upper,
        math.max(100, (outgoing.inMilliseconds * .20).round()),
      );
    }
    if (incoming != null && incoming > Duration.zero) {
      upper = math.min(
        upper,
        math.max(100, (incoming.inMilliseconds * .25).round()),
      );
    }
    // Very short tracks are capped by their own duration, so the transition
    // can never consume the whole outgoing or incoming source.
    return Duration(milliseconds: upper);
  }

  /// Equal-power curves preserve perceived loudness when two tracks overlap.
  (double, double) gains(double progress) {
    final double p = progress.clamp(0, 1).toDouble();
    return (math.cos(p * math.pi / 2), math.sin(p * math.pi / 2));
  }
}

/// Two independently prepared decoders keep the next track playing while the
/// current track fades. The queue advances only after the overlap finishes.
class AutoMixAudioEngine
    with AnalysisSampleSource
    implements
        AudioEngine,
        AutoMixConfigurableAudioEngine,
        BufferedAudioEngine,
        StartupBufferReportingAudioEngine,
        BufferChangeReportingAudioEngine,
        SeekBoundaryReportingAudioEngine,
        QueueAudioEngine,
        QueuedSourceReportingAudioEngine,
        MixPresentingAudioEngine,
        FocusAwareAudioEngine,
        SessionPreparingAudioEngine,
        FailureReportingAudioEngine {
  AutoMixAudioEngine({
    bool enabled = true,
    AutoMixTransitionPlanner planner = const AutoMixTransitionPlanner(),
    AudioPlayer Function()? playerFactory,
    this._outputSamples,
    this.fallbackNotice,
    this.openTimeout = const Duration(seconds: 30),
  }) {
    _planner = planner;
    _enabled = enabled;
    _playerFactory = playerFactory ?? _defaultPlayer;
    _primary = _playerFactory();
    _secondary = _playerFactory();
    _active = _primary;
    _watch(_primary);
    _watch(_secondary);
  }

  static AudioPlayer _defaultPlayer() => AudioPlayer(
    handleInterruptions: false,
    handleAudioSessionActivation: false,
    androidApplyAudioAttributes: false,
    // Same rationale as JustAudioEngine: media_kit/libmpv receives request
    // headers natively, and just_audio's loopback proxy has been observed to
    // override mpv's own Range management on every seek (Failed to open
    // http://127.0.0.1:...). The web build never constructs this engine.
    useProxyForRequestHeaders: false,
  );

  /// How long one platform open may take before the decoder counts as dead.
  ///
  /// `just_audio` + mpv reports a failed open (`Failed to open …`) as a
  /// processing state of `idle` and then releases the platform player, while the
  /// load future it already handed out is never completed. Awaiting that future
  /// without a deadline parks the serialized lane for the rest of the session:
  /// every later open, stop, seek and volume change queues behind it and the
  /// player stops answering any control, with no error to show — which is the
  /// "mpv 报错之后完全无法继续播放" report. The deadline turns that silence into a
  /// failure the caller can retry, and the lane always drains.
  final Duration openTimeout;

  /// Upper bound on a transport call that can be parked by a dead decoder.
  static const Duration _transportTimeout = Duration(seconds: 8);

  late final AudioPlayer Function() _playerFactory;

  /// Whether both decoders have to be replaced before the next open.
  ///
  /// A failed open can leave the platform player released by the plugin. Reusing
  /// that instance is the second half of the same report ("nothing plays again
  /// after the error"), so the next open builds fresh decoders instead.
  bool _decodersStale = false;

  /// The attributes the OS session asked for, replayed onto rebuilt decoders.
  AndroidAudioAttributes? _androidAttributes;

  late AutoMixTransitionPlanner _planner;
  final String? fallbackNotice;
  late AudioPlayer _primary;
  late AudioPlayer _secondary;
  late AudioPlayer _active;
  AudioPlayer? _incoming;
  final PlaybackOutputSamples? _outputSamples;
  static const _pcmPollMicros = 32000;
  static const _pcmMaxAgeMicros = 160000;
  final _analysisClock = Stopwatch()..start();
  PlaybackPcmReader? _pcmReader;
  PlaybackPcmWindow? _pcmWindow;
  int _pcmRevision = 0;
  int _lastPcmRequest = -_pcmPollMicros;
  int _lastPcmArrival = 0;
  bool _pcmPending = false;
  bool _analysisSeeking = false;
  final List<StreamSubscription<Object?>> _subscriptions =
      <StreamSubscription<Object?>>[];
  Timer? _clock;
  final StreamController<void> _completed = StreamController<void>.broadcast();
  final StreamController<int> _advanced = StreamController<int>.broadcast();
  final StreamController<AudioFailure> _failures =
      StreamController<AudioFailure>.broadcast();
  final StreamController<void> _bufferChanges =
      StreamController<void>.broadcast();

  @override
  Future<bool> Function()? activateSession;
  @override
  Future<void> Function()? prepareSession;

  late bool _enabled;
  bool _disposed = false;
  bool _sourceLoaded = false;
  bool _activeCompleted = false;
  bool _playing = false;
  bool _transitioning = false;
  bool _presentedIncoming = false;
  bool _tickPending = false;
  Duration _transitionLength = Duration.zero;
  Duration _incomingStartPosition = Duration.zero;
  int _generation = 0;
  int _playGeneration = 0;
  int _queueId = 0;
  int _currentIndex = 0;
  int _queueBaseIndex = 0;
  List<String> _queueUrls = <String>[];
  String? _activeUrl;
  double _volume = 1;
  final AudioOperationQueue _operationQueue = AudioOperationQueue();
  Future<void> get _operations => _operationQueue.idle;

  bool get enabled => _enabled;

  Future<void> setEnabled(bool value) => setAutoMixEnabled(value);

  @override
  Future<void> setAutoMixEnabled(bool value, {Duration? duration}) {
    _enabled = value;
    if (duration != null) {
      _planner = AutoMixTransitionPlanner(
        maximum: Duration(
          milliseconds: duration.inMilliseconds.clamp(1000, 13000),
        ),
      );
    }
    return _serialize(
      () async {
        if (_disposed) return;
        // Keep the prepared successor: AppState still owns its queue index.
        // Turning off overlap must not discard an already accepted append.
        if (!_enabled) await _resetOverlap();
      },
      key: 'mix-settings',
      onSuperseded: () {},
    );
  }

  void _watch(AudioPlayer player) {
    _subscriptions.add(
      player.processingStateStream.listen((ProcessingState state) {
        if (state == ProcessingState.completed) _completedPlayer(player);
      }),
    );
    _subscriptions.add(
      player.bufferedPositionStream.listen((Duration _) {
        if (!_bufferChanges.isClosed) _bufferChanges.add(null);
      }),
    );
  }

  Future<T> _serialize<T>(
    Future<T> Function() operation, {
    Object? key,
    T Function()? onSuperseded,
    bool essential = false,
  }) => _operationQueue.run(
    operation,
    key: key,
    onSuperseded: onSuperseded ?? () => (T == bool ? false : null) as T,
    essential: essential,
  );

  Future<void> _load(AudioPlayer player, String url) async {
    final Uri uri = Uri.parse(url);
    final Future<void> opening = uri.scheme == 'file'
        ? player.setFilePath(uri.toFilePath())
        : withPlaybackHttp(
            () => player.setUrl(
              url,
              headers: MediaRequestRules.playbackHeaders(url),
            ),
          );
    try {
      await opening.timeout(openTimeout);
    } on TimeoutException {
      // The platform never answered. Release what it still holds, remember that
      // the decoders are unusable, and let the caller report the miss instead of
      // handing a dead load to the rest of the session.
      _decodersStale = true;
      unawaited(_stopQuietly(player));
      throw TimeoutException(
        'the audio platform did not open $url in '
        '${openTimeout.inSeconds}s',
        openTimeout,
      );
    } catch (_) {
      // A rejected source releases the platform player, and the instance that
      // rejected it may be the one mpv closed. Rebuild before the next open.
      _decodersStale = true;
      rethrow;
    }
  }

  /// Stops a decoder without letting a parked platform call own the lane.
  Future<void> _stopQuietly(AudioPlayer player) async {
    try {
      await player.stop().timeout(_transportTimeout);
    } on TimeoutException {
      _decodersStale = true;
    } catch (_) {
      // A decoder that already failed has nothing left to release.
    }
  }

  /// Pauses a decoder with the same deadline as a stop.
  Future<void> _pauseQuietly(AudioPlayer player) async {
    try {
      await player.pause().timeout(_transportTimeout);
    } on TimeoutException {
      _decodersStale = true;
    } catch (_) {
      // Nothing to pause on a released stream.
    }
  }

  /// Replaces both decoders with fresh platform players.
  ///
  /// Called on the serialized lane, before the next open, only when a failure
  /// left at least one decoder unusable. Replaying the OS session attributes and
  /// the listening gain keeps a rebuilt decoder indistinguishable from the
  /// original for the caller.
  Future<void> _rebuildDecoders() async {
    if (_disposed || !_decodersStale) return;
    _decodersStale = false;
    final AudioPlayer previousPrimary = _primary;
    final AudioPlayer previousSecondary = _secondary;
    for (final StreamSubscription<Object?> subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    _clock?.cancel();
    _clock = null;
    _incoming = null;
    _transitioning = false;
    _presentedIncoming = false;
    _sourceLoaded = false;
    _playing = false;
    _activeCompleted = false;
    _transitionLength = Duration.zero;
    _primary = _playerFactory();
    _secondary = _playerFactory();
    _active = _primary;
    _watch(_primary);
    _watch(_secondary);
    final AndroidAudioAttributes? attributes = _androidAttributes;
    if (attributes != null) {
      try {
        await Future.wait(<Future<void>>[
          _primary.setAndroidAudioAttributes(attributes),
          _secondary.setAndroidAudioAttributes(attributes),
        ]);
      } catch (_) {
        // The session attributes are best-effort; the source still opens.
      }
    }
    for (final AudioPlayer player in <AudioPlayer>[
      previousPrimary,
      previousSecondary,
    ]) {
      unawaited(player.dispose().catchError((Object _) {}));
    }
  }

  Future<void> applyAudioAttributes(AndroidAudioAttributes attributes) async {
    _androidAttributes = attributes;
    await Future.wait(<Future<void>>[
      _primary.setAndroidAudioAttributes(attributes),
      _secondary.setAndroidAudioAttributes(attributes),
    ]);
  }

  @override
  bool get active => _sourceLoaded;
  AudioPlayer get _presentedPlayer =>
      _presentedIncoming && _incoming != null ? _incoming! : _active;

  AudioPlayer? get _playingDecoder {
    if (_disposed || !_sourceLoaded || !_playing || _analysisSeeking) {
      return null;
    }
    final player = _presentedPlayer;
    return player.playing && player.processingState == ProcessingState.ready
        ? player
        : null;
  }

  @override
  bool get hasAnalysisSamples {
    final player = _playingDecoder;
    if (player == null) return false;
    if (_outputSamples case final output?) return output.hasAnalysisSamples;
    if (player is AnalysisSampleSource) {
      return (player as AnalysisSampleSource).hasAnalysisSamples;
    }
    return _latestDecoderPcm(player) != null;
  }

  @override
  double get analysisSampleRate {
    final player = _playingDecoder;
    if (player == null) return 0;
    if (_outputSamples case final output?) return output.analysisSampleRate;
    if (player is AnalysisSampleSource) {
      return (player as AnalysisSampleSource).analysisSampleRate;
    }
    return _latestDecoderPcm(player)?.sampleRate ?? 0;
  }

  @override
  int readAnalysisSamples(Float32List out) {
    final player = _playingDecoder;
    if (player == null) return 0;
    if (_outputSamples case final output?) {
      return output.readAnalysisSamples(out);
    }

    final int count;
    if (player is AnalysisSampleSource) {
      count = (player as AnalysisSampleSource).readAnalysisSamples(out);
    } else {
      final window = _latestDecoderPcm(player);
      if (window == null) return 0;
      count = math.min(out.length, window.samples.length);
      out.setRange(0, count, window.samples, window.samples.length - count);
    }
    if (count > 0) {
      // A decoder tap sits before its output volume. Desktop output is already
      // mixed and scaled, so it returns above without applying another gain.
      final gain = player.volume;
      for (var i = 0; i < count; i++) {
        out[i] *= gain;
      }
    }
    return count;
  }

  PlaybackPcmWindow? _latestDecoderPcm(AudioPlayer player) {
    if (player is! PlaybackPcmReader) return null;
    final reader = player as PlaybackPcmReader;
    final now = _analysisClock.elapsedMicroseconds;
    if (!identical(reader, _pcmReader)) {
      _clearDecoderPcm();
      _pcmReader = reader;
    }
    // Read only when a visible consumer asks. Keep one bounded request in
    // flight, and expire old data even if the platform stops answering.
    if (!_pcmPending && now - _lastPcmRequest >= _pcmPollMicros) {
      _lastPcmRequest = now;
      _pcmPending = true;
      unawaited(_refreshDecoderPcm(reader, _pcmRevision));
    }
    return now - _lastPcmArrival <= _pcmMaxAgeMicros ? _pcmWindow : null;
  }

  Future<void> _refreshDecoderPcm(
    PlaybackPcmReader reader,
    int revision,
  ) async {
    PlaybackPcmWindow? window;
    try {
      window = await reader.readAnalysisWindow().timeout(
        const Duration(milliseconds: 300),
      );
    } on Exception {
      // The playback route is still usable if its analysis tap is missing.
    } finally {
      _pcmPending = false;
    }
    if (revision != _pcmRevision || !identical(reader, _playingDecoder)) return;
    _pcmWindow = window;
    _lastPcmArrival = _analysisClock.elapsedMicroseconds;
  }

  void _clearDecoderPcm() {
    _pcmRevision++;
    _pcmReader = null;
    _pcmWindow = null;
    _lastPcmRequest = -_pcmPollMicros;
  }

  void _resetAnalysis() {
    _clearDecoderPcm();
    _outputSamples?.reset();
  }

  @override
  Duration get position => _presentedPlayer.position;
  @override
  Duration? get duration => _presentedPlayer.duration;
  @override
  Duration get bufferedPosition => _presentedPlayer.bufferedPosition;
  @override
  Duration? get startupBufferedPosition => _presentedPlayer.bufferedPosition;
  @override
  bool get seekIsLimitedByBuffer {
    final String scheme =
        Uri.tryParse(_activeUrl ?? '')?.scheme.toLowerCase() ?? '';
    return scheme == 'http' || scheme == 'https';
  }

  /// The URL the second decoder is preparing, or null when there is none.
  @override
  String? get queuedSourceUrl {
    if (_incoming == null || _currentIndex + 1 >= _queueUrls.length) {
      return null;
    }
    return _queueUrls[_currentIndex + 1];
  }

  /// Whether the incoming decoder is the one being heard right now.
  @override
  bool get mixPresented => _presentedIncoming && _incoming != null;

  @override
  Stream<void> get completed => _completed.stream;
  @override
  Stream<int> get indexStream => _advanced.stream;
  @override
  Stream<void> get bufferChanges => _bufferChanges.stream;
  @override
  Stream<AudioFailure> get failures => _failures.stream;
  @override
  AudioFailure? get pendingFailure => fallbackNotice == null
      ? null
      : AudioFailure(fallbackNotice!, AudioFailureKind.unknown);

  @override
  Future<void> setUrl(String url) async {
    await setQueue(<String>[url]);
  }

  @override
  Future<int> setQueue(List<String> urls, {int startIndex = 0}) {
    final int generation = ++_generation;
    ++_playGeneration;
    final int id = ++_queueId;
    _sourceLoaded = false;
    _playing = false;
    _resetAnalysis();
    _updateClock();
    return _serialize(
      () async {
        if (_disposed) return id;
        // A decoder left unusable by an earlier failure is replaced on the lane,
        // so the open below starts from a platform player that still answers.
        if (_decodersStale) await _rebuildDecoders();
        if (_disposed || generation != _generation) return id;
        _transitioning = false;
        _presentedIncoming = false;
        _activeCompleted = false;
        _incoming = null;
        _activeUrl = null;
        _queueBaseIndex = 0;
        _queueUrls = List<String>.of(urls);
        await Future.wait(<Future<void>>[
          _stopQuietly(_primary),
          _stopQuietly(_secondary),
        ]);
        if (_disposed || generation != _generation || urls.isEmpty) return id;
        _active = _primary;
        _currentIndex = startIndex.clamp(0, urls.length - 1).toInt();
        await _load(_active, urls[_currentIndex]);
        if (_disposed || generation != _generation) return id;
        _activeUrl = urls[_currentIndex];
        _sourceLoaded = true;
        await _active.setVolume(_volume);
        if (_currentIndex + 1 < _queueUrls.length) {
          await _prepareNext(generation);
        }
        return id;
      },
      key: 'source',
      onSuperseded: () => id,
      essential: true,
    );
  }

  Future<bool> _prepareNext(int generation) async {
    if (_disposed || generation != _generation || !_sourceLoaded) return false;
    if (_incoming != null) return true;
    if (_currentIndex + 1 >= _queueUrls.length) return false;
    final AudioPlayer target = _active == _primary ? _secondary : _primary;
    try {
      await _stopQuietly(target);
      // Mute before loading as well as before playing, so a reused decoder can
      // never briefly expose the previous track's gain.
      await target.setVolume(0);
      await _load(target, _queueUrls[_currentIndex + 1]);
      if (_disposed || generation != _generation) return false;
      _incoming = target;
      _updateClock();
      return true;
    } catch (_) {
      // Preparing a successor is speculative. Its failure must not report a
      // terminal error for the healthy track that is currently playing.
      return false;
    }
  }

  @override
  Future<bool> appendToQueue(int queueId, String url) {
    final int generation = _generation;
    return _serialize(() async {
      if (_disposed ||
          generation != _generation ||
          queueId != _queueId ||
          !_sourceLoaded) {
        return false;
      }
      // While an overlap is running, the second decoder already holds the
      // track the UI is presenting. There is no free decoder for the track
      // after it yet: claiming this append as prepared would make AppState
      // treat the announced track as the successor and send a manual skip to
      // the wrong decoder. Report the miss so AppState reloads the requested
      // track through its normal path; the queue slot is intentionally not
      // retained, because the two-player engine cannot use it now.
      if (_presentedIncoming) return false;
      if (_incoming != null) {
        // Already prepared for exactly this successor.
        return _currentIndex + 1 < _queueUrls.length &&
            _queueUrls[_currentIndex + 1] == url;
      }
      _queueUrls.add(url);
      if (await _prepareNext(generation)) return true;
      if (generation == _generation && queueId == _queueId) {
        _queueUrls.removeLast();
      }
      return false;
    });
  }

  @override
  Future<bool> clearQueued(int queueId) {
    final int generation = _generation;
    return _serialize(() async {
      if (_disposed ||
          generation != _generation ||
          queueId != _queueId ||
          !_sourceLoaded ||
          _presentedIncoming) {
        return false;
      }
      final AudioPlayer? incoming = _incoming;
      _incoming = null;
      _updateClock();
      if (incoming != null) await _stopQuietly(incoming);
      if (_disposed || generation != _generation || queueId != _queueId) {
        return false;
      }
      if (_queueUrls.length > _currentIndex + 1) {
        _queueUrls.removeRange(_currentIndex + 1, _queueUrls.length);
      }
      return true;
    });
  }

  @override
  Future<bool> playQueuedNext() {
    final int generation = _generation;
    return _serialize(() async {
      if (_disposed ||
          generation != _generation ||
          _incoming == null ||
          // The incoming track is already audible as the presented track.
          // Promoting it again would keep playing the same song while the
          // caller advances to the following one.
          _presentedIncoming) {
        return false;
      }
      await _promoteIncoming(automatic: false);
      return true;
    });
  }

  // just_audio's play Future completes when playback stops, not when it starts.
  // Observe it without awaiting it in transport or transition operations.
  void _startPlayer(AudioPlayer player, int generation) {
    unawaited(
      player.play().catchError((Object error, StackTrace stack) {
        if (_disposed || generation != _generation) return;
        if (player == _incoming) {
          unawaited(
            _serialize(() async {
              if (player != _incoming || generation != _generation) return;
              _transitioning = false;
              _incoming = null;
              _updateClock();
              await _active.setVolume(_volume);
              await _stopQuietly(player);
            }),
          );
        } else if (player == _active && _sourceLoaded) {
          _playing = false;
          _updateClock();
          // A platform that refused to start has usually released the decoder
          // behind it: replace it before the next open instead of reusing an
          // instance that no longer answers.
          _decodersStale = true;
          if (!_failures.isClosed) {
            _failures.add(
              AudioFailure('$error\n$stack', AudioFailureKind.unknown),
            );
          }
        }
      }),
    );
  }

  @override
  Future<void> play() async {
    if (!_sourceLoaded || _disposed) return;
    final int generation = _generation;
    final int playGeneration = ++_playGeneration;
    if (prepareSession != null) await prepareSession!();
    if (generation != _generation ||
        playGeneration != _playGeneration ||
        _disposed) {
      return;
    }
    if (activateSession != null && !await activateSession!()) {
      if (generation != _generation ||
          playGeneration != _playGeneration ||
          _disposed) {
        return;
      }
      throw StateError('Audio session activation denied');
    }
    if (generation != _generation ||
        playGeneration != _playGeneration ||
        _disposed) {
      return;
    }
    _playing = true;
    _updateClock();
    if (_activeCompleted) {
      await _serialize(() async {
        if (_disposed || generation != _generation || !_playing) return;
        await _finishActive();
      });
      return;
    }
    _startPlayer(_active, generation);
    if (_transitioning && _incoming != null) {
      _startPlayer(_incoming!, generation);
    }
  }

  @override
  Future<void> pause() async {
    ++_playGeneration;
    _playing = false;
    _resetAnalysis();
    _updateClock();
    await Future.wait(<Future<void>>[
      _pauseQuietly(_primary),
      _pauseQuietly(_secondary),
    ]);
  }

  Future<void> _resetOverlap() async {
    if (_presentedIncoming && _incoming != null) {
      await _promoteIncoming(automatic: false);
      return;
    }
    final bool wasTransitioning = _transitioning;
    _transitioning = false;
    _presentedIncoming = false;
    _transitionLength = Duration.zero;
    if (_sourceLoaded) await _active.setVolume(_volume);
    final AudioPlayer? incoming = _incoming;
    if (wasTransitioning && incoming != null) {
      await _pauseQuietly(incoming);
      await incoming.seek(Duration.zero);
      await incoming.setVolume(0);
    }
  }

  @override
  Future<void> seek(Duration value) {
    final int generation = _generation;
    return _serialize(
      () async {
        if (_disposed || generation != _generation) return;
        _analysisSeeking = true;
        _resetAnalysis();
        try {
          await _resetOverlap();
          await _active.seek(value);
        } finally {
          _resetAnalysis();
          _analysisSeeking = false;
        }
        if (_disposed || generation != _generation) return;
        // Completion keeps the decoder/source prepared for repeat-one. A seek
        // revives that source; stop clears its URL and must stay stopped.
        if (_activeUrl != null) {
          _sourceLoaded = true;
          _activeCompleted = false;
        }
      },
      key: 'seek',
      onSuperseded: () {},
      essential: false,
    );
  }

  double get _transitionProgress {
    final AudioPlayer? incoming = _incoming;
    if (!_transitioning ||
        incoming == null ||
        _transitionLength <= Duration.zero) {
      return 0;
    }
    // Decoder progress freezes during pause and buffering. Wall-clock time
    // would fade the healthy track to silence while its successor is stalled.
    return ((incoming.position - _incomingStartPosition).inMicroseconds /
            _transitionLength.inMicroseconds)
        .clamp(0, 1)
        .toDouble();
  }

  Future<void> _applyGains() async {
    final AudioPlayer? incoming = _incoming;
    if (!_sourceLoaded) return;
    if (!_transitioning || incoming == null) {
      await _active.setVolume(_volume);
      return;
    }
    final (double outgoingGain, double incomingGain) = _gains;
    await Future.wait(<Future<void>>[
      _active.setVolume(_volume * outgoingGain),
      incoming.setVolume(_volume * incomingGain),
    ]);
  }

  /// Gains for the transition in progress.
  ///
  /// AutoMix uses the planner's equal-power curve, which is right for two songs
  /// sharing the stage. The album hand-off is a cut, not a mix: the incoming
  /// song keeps its first attack at full gain and the outgoing tail yields
  /// instead, so a track that opens on a downbeat still lands on the beat.
  (double, double) get _gains {
    final double progress = _transitionProgress;
    if (_enabled) return _planner.gains(progress);
    return (1 - progress, 1);
  }

  @override
  Future<void> setVolume(double volume) {
    _volume = volume.clamp(0, 1).toDouble();
    return _serialize(_applyGains, key: 'volume', onSuperseded: () {});
  }

  @override
  Future<void> stop() {
    ++_generation;
    ++_playGeneration;
    _sourceLoaded = false;
    _activeCompleted = false;
    _playing = false;
    _transitioning = false;
    _incoming = null;
    _activeUrl = null;
    _queueUrls = <String>[];
    _resetAnalysis();
    _updateClock();
    return _serialize(
      () async {
        await Future.wait(<Future<void>>[
          _stopQuietly(_primary),
          _stopQuietly(_secondary),
        ]);
      },
      key: 'source',
      onSuperseded: () {},
      essential: true,
    );
  }

  void _completedPlayer(AudioPlayer player) {
    if (_disposed || !_sourceLoaded || player != _active) return;
    _activeCompleted = true;
    final int generation = _generation;
    unawaited(
      _serialize(() async {
        if (_disposed ||
            generation != _generation ||
            !_sourceLoaded ||
            player != _active) {
          return;
        }
        if (_playing) await _finishActive();
      }),
    );
  }

  Future<void> _finishActive() async {
    if (_incoming != null) {
      await _promoteIncoming(automatic: true);
    } else {
      _sourceLoaded = false;
      _playing = false;
      _updateClock();
      if (!_completed.isClosed) _completed.add(null);
    }
  }

  /// How far before the end of the outgoing song the successor is started when
  /// AutoMix is off.
  ///
  /// Two decoders cannot share one playback clock, so a hand-off that waits for
  /// the outgoing decoder to report completion always opens the successor a few
  /// milliseconds late: the tail ends, the device runs dry, and the next track
  /// starts with a click or a sliver of silence. Starting the swap inside the
  /// outgoing tail hides that in the hand-off itself, which is the difference
  /// between "tracks change" and an album that plays as one piece.
  static const Duration seamOverlap = Duration(milliseconds: 200);

  // Paused playback and a decoder with no successor have no transition work.
  // Keep the 25 Hz clock alive only while a hand-off can actually happen.
  void _updateClock() {
    if (!_disposed && _sourceLoaded && _playing && _incoming != null) {
      _clock ??= Timer.periodic(
        const Duration(milliseconds: 40),
        (_) => _tick(),
      );
    } else {
      _clock?.cancel();
      _clock = null;
    }
  }

  void _tick() {
    if (_disposed ||
        _tickPending ||
        !_sourceLoaded ||
        !_playing ||
        _incoming == null) {
      return;
    }
    if (!_enabled) {
      // A quiet song has no hand-off to prepare. Bail out before queueing work
      // on the serialized lane, so the seam costs nothing until it is due.
      final Duration? total = _active.duration;
      if (total == null || total <= Duration.zero) return;
      if (total - _active.position > seamOverlap) return;
    }
    _tickPending = true;
    final int generation = _generation;
    unawaited(
      _serialize(() async {
            if (_disposed ||
                generation != _generation ||
                !_sourceLoaded ||
                !_playing ||
                _incoming == null) {
              return;
            }
            if (!_transitioning) {
              final Duration? total = _active.duration;
              if (total == null || total <= Duration.zero) return;
              // AutoMix picks a musical length for the overlap. With AutoMix
              // off the fade only has to cover the decoder switch, so it stays
              // short enough to be inaudible on a hard album cut.
              final Duration overlap = _enabled
                  ? _planner.duration(
                      outgoing: total,
                      incoming: _incoming!.duration,
                    )
                  : seamOverlap;
              final Duration remaining = total - _active.position;
              if (remaining > overlap || remaining <= Duration.zero) return;
              final Uri? nextUri = Uri.tryParse(_queueUrls[_currentIndex + 1]);
              final bool localSource =
                  nextUri?.scheme == 'file' || nextUri?.scheme == 'asset';
              // Preserve the healthy outgoing track at full gain until the
              // successor has enough decoded/downloaded audio for the entire
              // overlap. A ready decoder with a tiny buffer can still stall.
              if (!localSource &&
                  _incoming!.bufferedPosition - _incoming!.position <
                      remaining) {
                return;
              }
              _transitionLength = remaining;
              _incomingStartPosition = _incoming!.position;
              _transitioning = true;
              _announceIncoming();
              // AutoMix opens the successor silently so the reused decoder can
              // never expose the previous track's gain mid-ramp. The album
              // hand-off is a cut and wants the opening attack instead, so the
              // decoder starts at the listening gain with only the outgoing
              // tail yielding below it.
              await _incoming!.setVolume(_enabled ? 0 : _volume);
              if (!_playing || generation != _generation) return;
              _startPlayer(_incoming!, generation);
            }
            await _applyGains();
            if (_transitionProgress >= 1) {
              await _promoteIncoming(automatic: true);
            }
          })
          .catchError((Object error, StackTrace stack) {
            if (!_disposed &&
                generation == _generation &&
                !_failures.isClosed) {
              _failures.add(
                AudioFailure('$error\n$stack', AudioFailureKind.unknown),
              );
            }
          })
          .whenComplete(() {
            _tickPending = false;
          }),
    );
  }

  Future<void> _promoteIncoming({required bool automatic}) async {
    final AudioPlayer? incoming = _incoming;
    if (incoming == null || _disposed) return;
    if (automatic && !_playing) return;
    final int generation = _generation;
    final AudioPlayer outgoing = _active;
    await incoming.setVolume(_volume);
    if (_disposed || generation != _generation || (automatic && !_playing)) {
      return;
    }
    _incoming = null;
    _updateClock();
    _transitioning = false;
    _activeCompleted = false;
    _active = incoming;
    final bool announced = _presentedIncoming;
    if (!announced) {
      ++_currentIndex;
      _activeUrl = _queueUrls[_currentIndex];
    }
    _presentedIncoming = false;
    if (_playing && !incoming.playing) _startPlayer(incoming, generation);
    // All getters now refer to the incoming track before the index event, so
    // listeners read its real position instead of resetting a running track.
    if (automatic && !announced && !_advanced.isClosed) {
      _advanced.add(_currentIndex + _queueBaseIndex);
    }
    if (!_bufferChanges.isClosed) _bufferChanges.add(null);
    if (_currentIndex > 0) {
      _queueUrls.removeRange(0, _currentIndex);
      _queueBaseIndex += _currentIndex;
      _currentIndex = 0;
    }
    await _stopQuietly(outgoing);
    if (_currentIndex + 1 < _queueUrls.length) await _prepareNext(generation);
  }

  void _announceIncoming() {
    if (_presentedIncoming ||
        _incoming == null ||
        _currentIndex + 1 >= _queueUrls.length) {
      return;
    }
    _presentedIncoming = true;
    _currentIndex++;
    _activeUrl = _queueUrls[_currentIndex];
    if (!_advanced.isClosed) _advanced.add(_currentIndex + _queueBaseIndex);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _clearDecoderPcm();
    _outputSamples?.dispose();
    _operationQueue.cancelPending();
    ++_generation;
    ++_playGeneration;
    _sourceLoaded = false;
    _clock?.cancel();
    _clock = null;
    for (final StreamSubscription<Object?> subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    unawaited(
      _operations.whenComplete(() async {
        await Future.wait(<Future<void>>[
          _primary.dispose(),
          _secondary.dispose(),
        ]);
      }),
    );
    unawaited(_completed.close());
    unawaited(_advanced.close());
    unawaited(_failures.close());
    unawaited(_bufferChanges.close());
  }
}
