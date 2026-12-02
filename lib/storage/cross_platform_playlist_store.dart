import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../data/models.dart';

/// Each device playlist occupies one preference, independent of account caches.
/// Saving a song only rewrites its playlist, including the full source IDs.
class CrossPlatformPlaylistStore {
  static const _keyPrefix = 'lazer_cross_platform_playlist_v1.';
  // A slash cannot appear unescaped in a provider-qualified MusicId.
  static const _idPrefix = 'device-playlist/';
  static bool owns(String id) => id.startsWith(_idPrefix);

  final _entries = <String, (Playlist, List<Track>)>{};
  List<Playlist> _playlists = const [];
  List<Playlist> get playlists => _playlists;
  Playlist? playlist(String id) => _entries[id]?.$1;
  List<Track>? loadedTracks(String id) => _entries[id]?.$2;
  bool _loaded = false;
  Future<void> _pending = Future.value();

  void restore(SharedPreferences prefs) {
    if (_loaded) return;
    final keys =
        prefs.getKeys().where((key) => key.startsWith(_keyPrefix)).toList()
          ..sort();
    for (final key in keys) {
      final id = key.substring(_keyPrefix.length);
      if (!owns(id)) continue;
      try {
        final data = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
        final tracks = (data['tracks'] as List)
            .whereType<Map<String, dynamic>>()
            .map(Track.fromJson)
            .where((track) => track.id.isNotEmpty);
        _remember(id, data['name'] as String, tracks);
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    _updateIndex();
    _loaded = true;
  }

  Future<List<Track>> tracksFor(String id) async {
    if (!_loaded) restore(await SharedPreferences.getInstance());
    return _entries[id]?.$2 ?? (throw StateError('Unknown device playlist.'));
  }

  /// Publish a new snapshot only after storage has accepted it. An overlapping
  /// add or a retry then sees the last successful mutation of the playlist.
  Future<T> _mutate<T>(Future<T> Function(SharedPreferences prefs) change) {
    final result = _pending.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      restore(prefs);
      return change(prefs);
    });
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Playlist> create(String name) => _mutate((prefs) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError.value(name, 'name');
    var number = DateTime.now().microsecondsSinceEpoch;
    while (prefs.containsKey('$_keyPrefix$_idPrefix$number')) {
      number++;
    }
    return _save(prefs, '$_idPrefix$number', trimmed, const []);
  });

  Future<void> add(String id, Track track) => _mutate((prefs) async {
    final entry =
        _entries[id] ?? (throw StateError('Unknown device playlist.'));
    if (track.id.isEmpty) throw ArgumentError('Missing track ID.');
    if (entry.$1.trackIds.contains(track.id)) return;
    await _save(prefs, id, entry.$1.name, [...entry.$2, track]);
  });

  Future<Playlist> _save(
    SharedPreferences prefs,
    String id,
    String name,
    List<Track> tracks,
  ) async {
    final encoded = jsonEncode({
      'name': name,
      'tracks': [for (final track in tracks) track.toJson()],
    });
    if (!await prefs.setString('$_keyPrefix$id', encoded)) {
      throw StateError('Could not save device playlist.');
    }
    final playlist = _remember(id, name, tracks);
    _updateIndex();
    return playlist;
  }

  Playlist _remember(String id, String name, Iterable<Track> tracks) {
    final snapshot = List<Track>.unmodifiable(tracks);
    final playlist = Playlist(
      id: id,
      name: name,
      coverSeed: id.hashCode & 0x7fffffff,
      coverUrl: snapshot.firstOrNull?.coverUrl,
      trackIds: List.unmodifiable(snapshot.map((track) => track.id)),
      trackCount: snapshot.length,
    );
    _entries[id] = (playlist, snapshot);
    return playlist;
  }

  void _updateIndex() {
    _playlists = List.unmodifiable(_entries.values.map((entry) => entry.$1));
  }
}
