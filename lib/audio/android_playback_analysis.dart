import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_platform_interface/method_channel_just_audio.dart';

import 'playback_pcm.dart';

const _mainChannel = MethodChannel('com.ryanheise.just_audio.methods');
final _analysisOwner = Object();

/// Reads PCM from the Media3 AudioSink owned by this player.
class AndroidAnalysisPlayer extends AudioPlayer implements PlaybackPcmReader {
  AndroidAnalysisPlayer()
    : super(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        androidApplyAudioAttributes: false,
      ) {
    if (JustAudioPlatform.instance.runtimeType == MethodChannelJustAudio) {
      JustAudioPlatform.instance = _AndroidAnalysisRegistry();
    }
  }

  MethodChannel? _analysisChannel;
  int _timelineRevision = 0;
  int _pendingTimelineChanges = 0;

  // just_audio assigns the native player's ID during activation. The zone
  // keeps that ID associated with the caller across overlapping activations.
  @override
  Future<Duration?> load() => _changeTimeline(
    () => runZoned(super.load, zoneValues: {_analysisOwner: this}),
  );

  @override
  Future<void> play() =>
      runZoned(super.play, zoneValues: {_analysisOwner: this});

  @override
  Future<void> pause() {
    _timelineRevision++;
    return super.pause();
  }

  @override
  Future<void> seek(Duration? position, {int? index}) =>
      _changeTimeline(() => super.seek(position, index: index));

  @override
  Future<Duration?> setClip({Duration? start, Duration? end, dynamic tag}) =>
      _changeTimeline(
        () => runZoned(
          () => super.setClip(start: start, end: end, tag: tag),
          zoneValues: {_analysisOwner: this},
        ),
      );

  Future<T> _changeTimeline<T>(Future<T> Function() change) async {
    _timelineRevision++;
    _pendingTimelineChanges++;
    try {
      return await change();
    } finally {
      _pendingTimelineChanges--;
    }
  }

  bool get _canReadWindow =>
      _pendingTimelineChanges == 0 &&
      playing &&
      processingState == ProcessingState.ready;

  @override
  Future<PlaybackPcmWindow?> readAnalysisWindow() async {
    final channel = _analysisChannel;
    if (channel == null || !_canReadWindow) return null;
    final revision = _timelineRevision;
    try {
      final window = await channel.invokeMapMethod<Object?, Object?>(
        'readAnalysisWindow',
      );
      if (!_canReadWindow ||
          revision != _timelineRevision ||
          !identical(channel, _analysisChannel)) {
        return null;
      }
      return PlaybackPcmWindow.fromChannel(window);
    } on MissingPluginException {
      return null;
    }
  }
}

class _AndroidAnalysisRegistry extends MethodChannelJustAudio {
  final _owners = <String, AndroidAnalysisPlayer>{};

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final owner = Zone.current[_analysisOwner];
    if (owner is! AndroidAnalysisPlayer) return super.init(request);

    await _mainChannel.invokeMethod<void>('init', {
      ...request.toMap(),
      'lazerPlaybackPcm': true,
    });
    _owners[request.id] = owner;
    owner._analysisChannel = MethodChannel(
      '${_mainChannel.name}.${request.id}',
    );
    return MethodChannelAudioPlayer(request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) {
    _owners.remove(request.id)?._analysisChannel = null;
    return super.disposePlayer(request);
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) {
    for (final owner in _owners.values) {
      owner._analysisChannel = null;
    }
    _owners.clear();
    return super.disposeAllPlayers(request);
  }
}
