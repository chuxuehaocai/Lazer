import 'dart:math' as math;

import '../data/lyrics.dart';
import '../data/models.dart';
import '../data/track_platform.dart';
import '../lyrics/imported_lyrics_store.dart';
import '../state/app_state.dart';
import 'model.dart';

String _normalize(String value) => value
    .toLowerCase()
    .replaceAll(RegExp(r'[\s\p{P}\p{S}]+', unicode: true), ' ')
    .trim();

/// Scores catalogue results before exposing a few real recordings to the model.
int matchScore(Track track, String query) {
  final q = _normalize(query),
      title = _normalize(track.title),
      artist = _normalize(track.artist);
  if (q.isEmpty) return 0;
  final combined = '$title $artist';
  var score = 0;
  if (q == title || q == combined || q == '$artist $title') score += 100;
  if (title.isNotEmpty && q.contains(title)) score += 30;
  if (artist.isNotEmpty && q.contains(artist)) score += 20;
  for (final term in q.split(' ')) {
    if (combined.contains(term)) score += 8;
  }
  return score;
}

class RitsuMusic {
  RitsuMusic(this.state, this.check);
  final AppState state;
  final void Function() check;
  final tracks = <Track>[];
  final _indexes = <String, int>{};
  List<Playlist>? _lists;
  late final providers = state.musicProviderNames;
  List<Object> describe(Track t) {
    final index = _indexes.putIfAbsent(t.id, () {
      tracks.add(t);
      return tracks.length;
    });
    return [
      index,
      excerpt(t.title, 80),
      excerpt(t.artist, 64),
      excerpt(trackPlatformLabel(trackPlatform(t), providers), 48),
    ];
  }

  List<Track> resolve(Iterable<dynamic> ids) {
    final seen = <int>{};
    return [
      for (final id in ids.whereType<int>().take(16))
        if (id > 0 && id <= tracks.length && seen.add(id)) tracks[id - 1],
    ];
  }

  Future<List<Track>> search(String query) async {
    check();
    if (query.trim().isEmpty) return [];
    final sources = state.searchSources.toList();
    // Keep fast local/secondary matches even if another installed source fails.
    final batches = await Future.wait(
      sources.map((source) async {
        final scope = source.cacheNamespace;
        try {
          final result = await state
              .searchOn(source, query)
              .timeout(const Duration(seconds: 8));
          if (scope != source.cacheNamespace ||
              !state.musicConnections.contains(source)) {
            return <Track>[];
          }
          return result.tracks.take(16).toList();
        } catch (_) {
          return <Track>[];
        }
      }),
    );
    check();
    final ranked = <(int, int, Track)>[];
    for (var i = 0; i < batches.length; i++) {
      for (final track in batches[i]) {
        final score =
            matchScore(track, query) * 10 +
            (track.localPath != null ? 2 : 0) +
            (identical(sources[i], state.catalog.activeGateway) ? 1 : 0);
        ranked.add((score, ranked.length, track));
      }
    }
    ranked.sort((a, b) {
      final c = b.$1.compareTo(a.$1);
      return c != 0 ? c : a.$2.compareTo(b.$2);
    });
    final recordings = <String>{};
    return [
      for (final hit in ranked)
        if (recordings.add(
          '${_normalize(hit.$3.title)}\n${_normalize(hit.$3.artist)}',
        ))
          hit.$3,
    ].take(6).toList();
  }

  Future<List<Playlist>> lists() async {
    check();
    if (_lists != null) return _lists!;
    if (state.activeMusicSignedIn &&
        state.collections.liked == null &&
        state.collections.created.isEmpty) {
      await state.refreshCollections().timeout(const Duration(seconds: 10));
    }
    check();
    return _lists = List.of(state.libraryPlaylists);
  }

  Future<List<Track>> _read(Playlist p) async {
    check();
    final songs = await state.catalog
        .playlistTracks(p.id)
        .timeout(const Duration(seconds: 10));
    check();
    return songs;
  }

  Future<({List<List<Object>> artists, List<Track> samples})> taste(
    int seed,
  ) async {
    final playlists = await lists();
    final favorites = <String, int>{};
    final samples = <String, Track>{};
    final random = math.Random(seed);
    final selected = playlists.skip(1).toList()..shuffle(random);
    for (final list in [
      if (playlists.isNotEmpty) playlists.first,
      ...selected.take(3),
    ]) {
      List<Track> songs;
      try {
        songs = await _read(list);
      } catch (_) {
        check();
        continue;
      }
      final stride = math.max(1, (songs.length / 60).ceil());
      for (var i = random.nextInt(stride); i < songs.length; i += stride) {
        final t = songs[i];
        if (t.artist.isNotEmpty) {
          favorites.update(t.artist, (n) => n + 1, ifAbsent: () => 1);
        }
        samples[t.id] = t;
      }
    }
    final top = favorites.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final pool = samples.values.toList()..shuffle(random);
    return (
      artists: [
        for (final a in top.take(10)) [excerpt(a.key, 64), a.value],
      ],
      samples: pool.take(12).toList(),
    );
  }

  Future<Object> tool(Json call) async {
    check();
    final offset = call['offset'] is int
        ? (call['offset'] as int).clamp(0, 1000000)
        : 0;
    switch (call['tool']) {
      case 'search':
        return (await search(
          excerpt(call['query'] as String, 180),
        )).map(describe).toList();
      case 'taste':
        final profile = await taste(0);
        return {
          'artists': profile.artists,
          'examples': profile.samples.take(6).map(describe).toList(),
        };
      case 'lists':
        final all = await lists();
        return {
          'total': all.length,
          'items': [
            for (var i = offset; i < math.min(all.length, offset + 16); i++)
              [i + 1, excerpt(all[i].name, 80), all[i].trackCount],
          ],
        };
      case 'playlist':
        final all = await lists();
        final songs = await _read(all[(call['id'] as int) - 1]);
        return {
          'total': songs.length,
          'items': songs.skip(offset).take(12).map(describe).toList(),
        };
      case 'lyrics':
        final t = (call['id'] == 0)
            ? state.current
            : resolve([call['id']]).firstOrNull;
        if (t == null) return [];
        final lines = await _lyrics(t);
        final page = <String>[];
        var tokens = 0;
        for (final line in lines.skip(offset).take(16)) {
          final text = excerpt(line.text, 160);
          tokens += estimateTokens(text) + 3;
          if (tokens > 650 && page.isNotEmpty) break;
          page.add(text);
        }
        return {'total': lines.length, 'lines': page};
      default:
        return {'error': 'unknown tool'};
    }
  }

  Future<List<LyricLine>> _lyrics(Track t) async {
    if (state.current?.id == t.id && state.lyrics.isNotEmpty) {
      return state.lyrics;
    }
    final imported =
        await state.importedLyrics.read(t) ??
        await ImportedLyricsStore.sidecarFor(t.localPath);
    if (imported != null) return parseLyricFile(imported);
    check();
    final cached = await state.catalog.lyricsCache.read(t);
    check();
    final payload = cached ?? await state.catalog.lyricsFor(t);
    return payload == null ? [] : parseLyrics(payload);
  }
}
