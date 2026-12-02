import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../data/models.dart';
import '../gateway/gateway_registry.dart';
import '../gateway/music_gateway.dart';
import '../local/coalescing_writer.dart';

/// Counts plays for the song's owning account and retries its offline reports.
class PlayReporter {
  PlayReporter(
    this.connections, {
    required this.isResolving,
    required this.onSubmission,
  });

  final GatewayRegistry connections;
  final bool Function() isResolving;
  final Future<void> Function(MusicGateway) onSubmission;

  static const _storageKey = 'lazer_play_uploads';
  static const _limit = 50;
  final _pending = <_PlayReport>[];
  late final _writer = CoalescingWriter(_persist);
  late final _uploader = CoalescingWriter(_upload);
  bool _forceUpload = false;
  bool _restored = false;
  Timer? _timer;
  bool _disposed = false;

  String? _trackId;
  Duration _position = Duration.zero;
  Duration _heard = Duration.zero;
  bool _submitted = false;

  void sample(Track track, Duration position) {
    if (_disposed) return;
    if (_trackId != track.id) {
      _trackId = track.id;
      _position = position;
      _heard = Duration.zero;
      _submitted = false;
      _enqueue(track.id, Duration.zero, submission: false);
      return;
    }
    if (_submitted) return;
    final delta = position - _position;
    _position = position;
    if (delta <= Duration.zero || delta > const Duration(seconds: 5)) return;
    _heard += delta;
    final half = track.duration ~/ 2;
    const cap = Duration(seconds: 30);
    final threshold = half > Duration.zero && half < cap ? half : cap;
    if (_heard >= threshold) {
      _submitted = true;
      _enqueue(track.id, _heard, submission: true);
    }
  }

  /// A replay starts a new count even when the track ID stays the same.
  void endSession() => _trackId = null;

  void _enqueue(String trackId, Duration heard, {required bool submission}) {
    final song = MusicId.tryParse(trackId);
    if (song == null) return;
    final owner = connections.lookup(song);
    if (owner == null ||
        owner.user == null ||
        !owner.supports(MusicCapability.scrobble)) {
      return;
    }
    if (_pending.length == _limit) _pending.removeAt(0);
    _pending.add(
      _PlayReport(
        song,
        owner.cacheNamespace,
        heard.inSeconds,
        submission: submission,
      ),
    );
    unawaited(_writer.request());
    scheduleFlush();
  }

  /// Give stream requests priority on the plugin's single call lane.
  void scheduleFlush() {
    if (_disposed || _pending.isEmpty) return;
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 5), () => unawaited(flush()));
  }

  Future<void> flush({bool force = false}) {
    _timer?.cancel();
    if (_disposed || _pending.isEmpty) return Future<void>.value();
    if (force) _forceUpload = true;
    return _uploader.request();
  }

  Future<void> _upload() async {
    final force = _forceUpload;
    _forceUpload = false;
    var changed = false;
    for (final report in List.of(_pending)) {
      // AppState schedules the next attempt when the last resolve completes.
      if (_disposed || (!force && isResolving())) break;
      try {
        final owner = connections.lookup(report.song);
        if (owner == null ||
            owner.user == null ||
            owner.cacheNamespace != report.account) {
          continue;
        }
        final supported = owner.supports(MusicCapability.scrobble);
        if (supported) {
          await owner.scrobble(
            report.song,
            played: Duration(seconds: report.seconds),
            submission: report.submission,
          );
        }
        _pending.remove(report);
        changed = true;
        if (supported && report.submission && !_disposed) {
          await onSubmission(owner);
        }
      } catch (_) {
        // An offline account can retry without blocking other accounts.
      }
    }
    if (changed) await _writer.request();
  }

  void restore(SharedPreferences prefs) {
    if (_restored) return;
    _restored = true;
    final raw = prefs.get(_storageKey);
    if (raw is! String) return;
    try {
      final rows = jsonDecode(raw);
      if (rows is! List) return;
      final restored = rows
          .whereType<Map<String, dynamic>>()
          .map(_PlayReport.fromJson)
          .nonNulls;
      _pending.insertAll(0, restored);
      if (_pending.length > _limit) {
        _pending.removeRange(0, _pending.length - _limit);
      }
    } on FormatException {
      // A damaged upload queue must not prevent playback.
    }
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // Playback can start before bootstrap reaches the saved queue.
      restore(prefs);
      await prefs.setString(_storageKey, jsonEncode(_pending));
    } catch (_) {
      // The in-memory queue can still upload if storage is unavailable.
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }
}

class _PlayReport {
  const _PlayReport(
    this.song,
    this.account,
    this.seconds, {
    required this.submission,
  });

  final MusicId song;
  final String account;
  final int seconds;
  final bool submission;

  static _PlayReport? fromJson(Map<String, dynamic> row) {
    final songId = row['songId'];
    final song = songId is String ? MusicId.tryParse(songId) : null;
    final account = row['account'];
    final seconds = row['seconds'] ?? 0;
    if (song == null ||
        account is! String ||
        seconds is! num ||
        !seconds.isFinite) {
      return null;
    }
    return _PlayReport(
      song,
      account,
      seconds.toInt(),
      submission: row['kind'] != 'start',
    );
  }

  Map<String, Object?> toJson() => {
    'songId': song.cacheKey,
    'account': account,
    'kind': submission ? 'play' : 'start',
    'seconds': seconds,
  };
}
