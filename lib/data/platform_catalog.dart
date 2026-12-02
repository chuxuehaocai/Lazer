part of 'catalog.dart';

/// Maps provider-neutral values into the shared UI without coercing remote IDs.
class _PlatformCatalog {
  _PlatformCatalog(this.catalog);
  final Catalog catalog;
  static const favoritesKey = '__lazer_favorites__';

  MusicId reference(String key, MusicEntityKind kind) {
    final id = MusicId.tryParse(key);
    if (id == null || id.kind != kind) {
      throw ArgumentError('Invalid music reference.');
    }
    return id;
  }

  MusicGateway owner(MusicId id) => catalog.connections.resolve(id);

  ArtistRef artist(MusicArtist value) => ArtistRef(
    id: 0,
    name: value.name,
    coverUrl: value.coverUrl,
    platformKey: value.id.value.isEmpty ? null : value.id.cacheKey,
  );

  Track track(MusicSong value) => Track(
    id: value.id.cacheKey,
    title: value.title,
    artist: value.artists.map((artist) => artist.name).join(' / '),
    artists: value.artists.map(artist).toList(),
    album: value.albumName,
    translatedTitle: value.translatedTitle,
    albumKey: value.albumId?.cacheKey,
    duration: value.duration,
    coverSeed: value.id.cacheKey.hashCode & 0x7fffffff,
    coverUrl: value.coverUrl,
  );

  Album album(MusicAlbum value) => Album(
    id: value.id.cacheKey,
    title: value.title,
    artist: value.artists.map((artist) => artist.name).join(' / '),
    artists: value.artists.map(artist).toList(),
    year: value.year?.toString() ?? '',
    coverSeed: value.id.cacheKey.hashCode & 0x7fffffff,
    note: '',
    coverUrl: value.coverUrl,
    trackCount: value.songCount,
  );

  Playlist playlist(MusicPlaylist value) => Playlist(
    id: value.id.cacheKey,
    name: value.name,
    description: value.description,
    trackIds: const [],
    coverSeed: value.id.cacheKey.hashCode & 0x7fffffff,
    coverUrl: value.coverUrl,
    trackCount: value.songCount,
  );

  Future<List<T>> all<T>(
    Future<MusicPage<T>> Function(int offset) load, {
    int concurrency = 1,
  }) async {
    final items = <T>[];
    var offset = 0;
    while (true) {
      final page = await load(offset);
      items.addAll(page.items);
      if (!page.hasMore || page.items.isEmpty || page.nextOffset <= offset) {
        return items;
      }
      if (concurrency <= 1) {
        offset = page.nextOffset;
        continue;
      }
      // Fan out the next batch of pages, then append them in request order.
      // This keeps long playlists from paying one round trip per page while
      // preserving the provider's ordering and its last-page short read.
      final pageSize = page.items.length;
      final nextOffset = page.nextOffset;
      final pending = <Future<MusicPage<T>>>[
        for (var i = 0; i < concurrency; i++) load(nextOffset + i * pageSize),
      ];
      final pages = await Future.wait(pending);
      var finished = false;
      for (final next in pages) {
        items.addAll(next.items);
        if (!next.hasMore || next.items.isEmpty) {
          finished = true;
          break;
        }
      }
      if (finished) return items;
      offset = nextOffset + pageSize * concurrency;
    }
  }

  Future<HomeFeed> home(MusicGateway gateway) async {
    if (gateway.supports(MusicCapability.homeFeed)) {
      final feed = await gateway.homeFeed();
      return HomeFeed(
        featured: feed.featured == null ? null : album(feed.featured!),
        featuredTracks: feed.featuredSongs.map(track).toList(),
        quick: feed.quick.map(track).toList(),
        daily: feed.daily.map(track).toList(),
        recommended: feed.recommended.map(playlist).toList(),
        playlists: feed.playlists.map(playlist).toList(),
        albums: feed.albums.map(album).toList(),
        editorialPlaylists: feed.editorialPlaylists.map(playlist).toList(),
      );
    }
    if (gateway.user == null) {
      throw MusicGatewayException(gateway.provider.id, 'session', code: 40);
    }
    final values = await Future.wait<Object>([
      gateway.supports(MusicCapability.browseAlbums)
          ? gateway.albums(limit: 18)
          : Future.value(
              MusicPage<MusicAlbum>(const [], offset: 0, hasMore: false),
            ),
      gateway.supports(MusicCapability.recommendations)
          ? gateway.recommendations(limit: 16)
          : Future.value(
              MusicPage<MusicSong>(const [], offset: 0, hasMore: false),
            ),
      gateway.supports(MusicCapability.playlists)
          ? gateway.playlists(limit: 18)
          : Future.value(
              MusicPage<MusicPlaylist>(const [], offset: 0, hasMore: false),
            ),
    ]);
    final albums = (values[0] as MusicPage<MusicAlbum>).items
        .map(album)
        .toList();
    final songs = (values[1] as MusicPage<MusicSong>).items.map(track).toList();
    final lists = (values[2] as MusicPage<MusicPlaylist>).items
        .map(playlist)
        .toList();
    final featuredTracks = albums.isEmpty
        ? <Track>[]
        : (await gateway.albumSongs(
            (values[0] as MusicPage<MusicAlbum>).items.first.id,
            limit: 8,
          )).items.map(track).toList();
    return HomeFeed(
      featured: albums.firstOrNull,
      featuredTracks: featuredTracks,
      quick: songs,
      playlists: lists,
      albums: albums,
    );
  }

  Future<SearchResults> search(MusicGateway gateway, String query) async {
    final result = await gateway.search(query);
    return SearchResults(
      tracks: result.songs.items.map(track).toList(),
      albums: result.albums.items.map(album).toList(),
      artists: result.artists.items.map(artist).toList(),
      playlists: result.playlists.items.map(playlist).toList(),
    );
  }

  Future<UserCollections> collections(MusicGateway gateway) async {
    final account = gateway.user;
    if (account == null) return UserCollections.empty;
    final lists = !gateway.supports(MusicCapability.playlists)
        ? <MusicPlaylist>[]
        : await all((offset) => gateway.playlists(limit: 100, offset: offset));
    // Only the first liked page belongs in the collection snapshot. The old
    // full walk fetched every liked song before the library could paint at
    // all — slow on a first login and effectively empty until a restart.
    // Later pages load when 我喜欢 itself is opened.
    final favorites = !gateway.supports(MusicCapability.favorites)
        ? <MusicSong>[]
        : (await gateway.favorites(limit: 100, offset: 0)).items;
    if (gateway.user?.id != account.id) {
      throw StateError('Music account changed.');
    }
    final unique = {for (final list in lists) list.id: list};
    final personal = unique.values
        .where(
          (list) =>
              list.isFavorites &&
              (list.writable || list.owner == account.id.value),
        )
        .firstOrNull;
    final favoriteIds = favorites.map((song) => song.id.cacheKey).toList();
    final liked = personal == null ? null : playlist(personal);
    return UserCollections(
      liked: liked == null && !gateway.supports(MusicCapability.favorites)
          ? null
          : Playlist(
              id:
                  liked?.id ??
                  gateway.id(MusicEntityKind.playlist, favoritesKey).cacheKey,
              name: liked?.name ?? '${account.name}喜欢的音乐',
              description: liked?.description ?? '',
              trackIds: favoriteIds,
              coverSeed: liked?.coverSeed ?? 0,
              coverUrl: liked?.coverUrl ?? favorites.firstOrNull?.coverUrl,
              trackCount: (liked?.trackCount ?? 0) > 0
                  ? liked!.trackCount
                  : favorites.length,
            ),
      created: unique.values
          .where((list) => list.writable && list.id != personal?.id)
          .map(playlist)
          .toList(),
      subscribed: unique.values
          .where((list) => !list.writable && list.id != personal?.id)
          .map(playlist)
          .toList(),
    );
  }

  Stream<List<Track>> playlistTrackPages(String key) async* {
    final id = reference(key, MusicEntityKind.playlist);
    final gateway = owner(id);
    final account = gateway.user?.id;
    var offset = 0;
    for (;;) {
      final page = id.value == favoritesKey
          ? await gateway.favorites(limit: 100, offset: offset)
          : await gateway.playlistSongs(id, limit: 100, offset: offset);
      if (gateway.user?.id != account) {
        throw StateError('Music account changed.');
      }
      if (page.items.isEmpty) return;
      final tracks = page.items.map(track).toList();
      yield tracks;
      offset += page.items.length;
      if (!page.hasMore || page.items.length < 100) return;
    }
  }

  Future<List<Track>> playlistTracks(String key) async {
    final tracks = <Track>[];
    await for (final page in playlistTrackPages(key)) {
      tracks.addAll(page);
    }
    return tracks;
  }

  Future<AlbumDetails> albumDetails(String key) async {
    final id = reference(key, MusicEntityKind.album);
    final gateway = owner(id);
    final data = await gateway.album(id);
    final songs = await all(
      (offset) => gateway.albumSongs(id, limit: 100, offset: offset),
    );
    return AlbumDetails(
      album: album(data),
      tracks: songs.map(track).toList(),
      description: data.description,
    );
  }

  /// Starred albums as the album library shows them: one page at a time, with
  /// the provider's own "there is more" answer preserved.
  Future<AlbumPage> savedAlbums(MusicGateway gateway, int offset) async {
    final page = await gateway.savedAlbums(limit: 100, offset: offset);
    return AlbumPage(
      albums: page.items.map(album).toList(),
      more: page.hasMore,
      receivedCount: page.items.length,
    );
  }

  Future<ArtistAlbumPage> artistAlbumPage(ArtistRef seed, int offset) async {
    final id = reference(seed.key, MusicEntityKind.artist);
    final page = await owner(id).artistAlbums(id, limit: 100, offset: offset);
    return ArtistAlbumPage(
      albums: page.items.map(album).toList(),
      more: page.hasMore,
      receivedCount: page.items.length,
    );
  }

  Future<List<Track>> artistSongs(ArtistRef seed) async {
    final id = reference(seed.key, MusicEntityKind.artist);
    final gateway = owner(id);
    try {
      return (await all(
        (offset) => gateway.artistSongs(id, limit: 100, offset: offset),
      )).map(track).toList();
    } on MusicUnsupportedException {
      // Album traversal is a fallback for providers without an artist-song API.
    }
    final albums = await all(
      (offset) => gateway.artistAlbums(id, limit: 100, offset: offset),
    );
    final songs = <String, Track>{};
    for (final album in albums) {
      for (final song in await all(
        (offset) => gateway.albumSongs(album.id, limit: 100, offset: offset),
      )) {
        songs.putIfAbsent(song.id.cacheKey, () => track(song));
      }
    }
    return songs.values.toList();
  }

  Future<ArtistDetails> artistDetails(ArtistRef seed) async {
    final id = reference(seed.key, MusicEntityKind.artist);
    MusicArtist value;
    try {
      value = await owner(id).artist(id);
    } catch (_) {
      value = MusicArtist(id: id, name: seed.name, coverUrl: seed.coverUrl);
    }
    final tracks = await catalog.artistSongsFor(seed);
    return ArtistDetails(
      artist: artist(value),
      tracks: tracks,
      description: value.description,
      musicCount: tracks.length,
      albumCount: value.albumCount ?? 0,
    );
  }

  Future<AudioSource?> audioSource(
    Track track,
    AudioQuality quality,
    bool useCache, {
    bool Function()? isCancelled,
  }) async {
    final id = reference(track.id, MusicEntityKind.song);
    Object? failure;
    var requestRemote = true;
    bool cancelled() => isCancelled?.call() ?? false;
    for (final tier in quality.fallbackChain) {
      // A resolve the user already moved past must not keep the plugin busy:
      // every remaining tier, the lyrics lookup and the whole-file download
      // queue ahead of the stream the new track is waiting for, and one
      // stream call can take as long as the network takes.
      if (cancelled()) return null;
      if (useCache) {
        final cached = await catalog.audioCache.find(
          id.cacheKey,
          quality: tier,
        );
        if (cancelled()) return null;
        if (cached != null) {
          unawaited(catalog.cacheLyrics(track, audioPath: cached.path));
          return AudioSource(
            url: cached.uri.toString(),
            quality: tier,
            format: Catalog._audioFormat(null, cached.path),
          );
        }
      }
      if (!requestRemote) continue;
      try {
        final gateway = owner(id);
        final source = await gateway.stream(
          id,
          quality: switch (tier) {
            AudioQuality.lossless => MusicStreamQuality.original,
            AudioQuality.exhigh => MusicStreamQuality.high,
            AudioQuality.higher => MusicStreamQuality.medium,
            AudioQuality.standard => MusicStreamQuality.low,
          },
        );
        if (cancelled() || !identical(catalog.connections.lookup(id), gateway)) {
          return null;
        }
        final actual = AudioQualityInfo.fromBitrate(source.bitRate) ?? tier;
        MediaRequestRules.rememberStream(source.uri.toString(), source.headers);
        if (useCache) {
          unawaited(catalog.cacheLyrics(track));
          unawaited(
            _storeAfterStartup(
              catalog: catalog,
              track: track,
              key: id.cacheKey,
              url: source.uri.toString(),
              quality: actual,
              format: source.suffix,
              headers: source.headers,
              isCancelled: isCancelled,
            ),
          );
        }
        return AudioSource(
          url: source.uri.toString(),
          quality: actual,
          format: source.suffix,
          bytes: source.size,
          headers: source.headers,
        );
      } catch (error) {
        if (cancelled()) return null;
        failure ??= error;
        // Rate limiting is the account or the address, not this quality:
        // trying the next tier down just adds requests to the throttle and
        // delays the error the user needs to see.
        if (Catalog.isRateLimited(error)) break;
        requestRemote = error is MusicGatewayException && error.code == 70;
      }
    }
    if (cancelled()) return null;
    if (failure != null) throw failure;
    return null;
  }

  Future<GatewayLyrics> lyrics(String key) async {
    final id = reference(key, MusicEntityKind.song);
    final values = await owner(id).lyrics(id);
    // An empty reply is "the provider could not answer", not "this track has
    // no lyrics". Treating the two as the same cached the inference as a fact
    // and left the song stuck on 纯音乐 even after the provider recovered.
    if (values.isEmpty) return const GatewayLyrics();
    final value =
        values.where((lyrics) => lyrics.synced).firstOrNull ?? values.first;
    if (value.pureMusic) return const GatewayLyrics(pureMusic: true);
    final buffer = StringBuffer();
    final translations = StringBuffer();
    final romanization = StringBuffer();
    for (final line in value.lines) {
      var stamp = '';
      if (line.start case final start?) {
        final ms = math.max(0, (start + value.offset).inMilliseconds);
        stamp =
            '[${(ms ~/ 60000).toString().padLeft(2, '0')}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}.${(ms % 1000).toString().padLeft(3, '0')}]';
      }
      buffer.writeln('$stamp${line.text}');
      if (stamp.isNotEmpty && line.translation != null) {
        translations.writeln('$stamp${line.translation}');
      }
      if (stamp.isNotEmpty && line.romanization != null) {
        romanization.writeln('$stamp${line.romanization}');
      }
    }
    return GatewayLyrics(
      lrc: value.lrc ?? buffer.toString(),
      yrc: value.wordByWord,
      tlyric: value.translation ?? translations.toString(),
      ytlrc: value.wordTranslation,
      rlyric: value.romanization ?? romanization.toString(),
      yromalrc: value.wordRomanization,
      ttml: value.ttml,
    );
  }
}

/// Waits for the track to start before pulling a second full copy of it.
///
/// The cache write used to start in the same breath as playback, so the first
/// seconds of a song competed with a whole-file download for the same bytes.
/// Ten seconds is enough for the stream to fill its buffer, and a track the
/// listener has already left is skipped instead of downloaded.
Future<void> _storeAfterStartup({
  required Catalog catalog,
  required Track track,
  required String key,
  required String url,
  required AudioQuality quality,
  required String? format,
  required Map<String, String> headers,
  required bool Function()? isCancelled,
}) async {
  await Future<void>.delayed(const Duration(seconds: 10));
  if (isCancelled?.call() ?? false) return;
  final file = await catalog.audioCache.store(
    key,
    url,
    quality: quality,
    format: format,
    headers: headers,
    isCancelled: isCancelled,
  );
  if (file != null) await catalog.cacheLyrics(track, audioPath: file.path);
}
