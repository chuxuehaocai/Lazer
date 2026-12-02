import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_platform_interface/method_channel_just_audio.dart';

import '../playback_pcm.dart';

const _channel = MethodChannel('dev.naominet.lazer/apple_analysis');
const _tapTimeout = Duration(milliseconds: 250);
final _ownerKey = Object();

/// Carry the caller through just_audio's asynchronous platform activation.
/// Each player owns its tap even when two players load the same URL.
class AppleAnalysisPlayer extends AudioPlayer implements PlaybackPcmReader {
  AppleAnalysisPlayer()
    : super(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        androidApplyAudioAttributes: false,
      ) {
    if (JustAudioPlatform.instance.runtimeType == MethodChannelJustAudio) {
      JustAudioPlatform.instance = _ApplePlayerRegistry();
    }
  }

  _ApplePlatformPlayer? _tap;

  @override
  Future<Duration?> load() =>
      runZoned(super.load, zoneValues: {_ownerKey: this});

  @override
  Future<void> play() => runZoned(super.play, zoneValues: {_ownerKey: this});

  @override
  Future<void> pause() {
    _tap?.cancelPendingRead();
    return super.pause();
  }

  @override
  Future<Duration?> setClip({Duration? start, Duration? end, dynamic tag}) =>
      runZoned(
        () => super.setClip(start: start, end: end, tag: tag),
        zoneValues: {_ownerKey: this},
      );

  @override
  Future<PlaybackPcmWindow?> readAnalysisWindow() async => _tap?.readWindow();
}

/// Upstream still implements the per-player channels. The private registry
/// supplies the upstream native instance for opted-in players in this engine.
class _ApplePlayerRegistry extends MethodChannelJustAudio {
  _ApplePlayerRegistry() : _hostReady = _resetHost();

  final _players = <String, _ApplePlatformPlayer>{};
  Future<bool> _hostReady;

  static Future<bool> _resetHost() async {
    try {
      await _channel.invokeMethod<void>('disposeAll').timeout(_tapTimeout);
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } on TimeoutException {
      return false;
    }
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final owner = Zone.current[_ownerKey];
    if (owner is! AppleAnalysisPlayer || !await _hostReady) {
      return super.init(request);
    }
    try {
      await _channel.invokeMethod<void>('init', request.toMap());
    } on MissingPluginException {
      return super.init(request);
    }
    final player = _ApplePlatformPlayer(request.id, owner);
    _players[request.id] = player;
    owner._tap = player;
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async {
    final player = _players.remove(request.id);
    if (player == null) return super.disposePlayer(request);
    if (identical(player.owner._tap, player)) player.owner._tap = null;
    await _channel.invokeMethod<void>('dispose', request.id);
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) {
    // just_audio requests cleanup without awaiting it. Send the upstream
    // cleanup on its own channel before any ordinary player's init.
    final upstream = super.disposeAllPlayers(request);
    for (final player in _players.values) {
      player.owner._tap = null;
    }
    _players.clear();
    _hostReady = _resetHost();
    return upstream;
  }
}

class _ApplePlatformPlayer extends MethodChannelAudioPlayer {
  _ApplePlatformPlayer(super.id, this.owner);

  final AppleAnalysisPlayer owner;
  int _timelineRevision = 0;
  int _timelineChanges = 0;
  bool _tapAvailable = true;

  bool get _current => identical(owner._tap, this);

  bool get _canRead =>
      _current && _tapAvailable && _timelineChanges == 0 && owner.playing;

  void cancelPendingRead() => ++_timelineRevision;

  Future<PlaybackPcmWindow?> readWindow() async {
    if (!_canRead) return null;
    final revision = _timelineRevision;
    try {
      final window = await _channel
          .invokeMapMethod<Object?, Object?>('read', id)
          .timeout(_tapTimeout);
      if (!_canRead || revision != _timelineRevision) return null;
      return PlaybackPcmWindow.fromChannel(window);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  Future<void> _updateTap(String method) async {
    if (!_current || !_tapAvailable) return;
    try {
      await _channel.invokeMethod<void>(method, id).timeout(_tapTimeout);
    } on MissingPluginException {
      _tapAvailable = false;
    } on PlatformException {
      _tapAvailable = false;
    } on TimeoutException {
      _tapAvailable = false;
    }
  }

  Future<T> _changeTimeline<T>(
    Future<T> Function() change, {
    bool loading = false,
  }) async {
    ++_timelineRevision;
    ++_timelineChanges;
    unawaited(_updateTap('invalidate'));
    try {
      final operation = change();
      // just_audio creates its AVQueuePlayer inside the first load call.
      if (loading) unawaited(_updateTap('sync'));
      return await operation;
    } finally {
      await _updateTap('invalidate');
      --_timelineChanges;
    }
  }

  @override
  Future<LoadResponse> load(LoadRequest request) =>
      _changeTimeline(() => super.load(request), loading: true);

  @override
  Future<SeekResponse> seek(SeekRequest request) =>
      _changeTimeline(() => super.seek(request));
}
