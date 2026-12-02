part of 'app_state.dart';

class _MusicPlatformState {
  _MusicPlatformState(this.state);
  final AppState state;
  // A selected connection is a content source, not a global logout. Keep the
  // account snapshot for every connection so local playback can coexist with
  // signed-in platform accounts.
  final Map<String, SessionUser> _sessions = <String, SessionUser>{};
  final Map<String, UserCollections> _collectionsByAccount = {};
  final Map<String, Set<String>> _likesByAccount = {};
  final Set<String> _likesHydrating = <String>{};
  final Set<String> _likesHydrated = <String>{};
  // Bumped on every session boundary. A walk of the favorites pages that
  // started before it must not publish the old account's hearts into the next
  // session's set.
  final Map<String, int> _likeSessions = <String, int>{};
  String? _lastSessionKey;
  // Connections this state adopted from [PluginManager.gateways]. Ownership is
  // recorded at adoption so pruning can never remove a connection the app
  // registered itself — local music, or a gateway a launcher injected.
  final Set<String> _pluginConnectionKeys = <String>{};
  Set<String> get liked => likesFor(state.catalog.activeGateway);
  Set<String> likesFor(MusicGateway gateway) =>
      _likesByAccount.putIfAbsent(gateway.cacheNamespace, () => <String>{});
  void rememberCollections(MusicGateway gateway, UserCollections value) {
    _collectionsByAccount[gateway.cacheNamespace] = value;
    // The collections snapshot only carries the first page of likes so the
    // library paints immediately. Add instead of replacing, then fill the rest
    // of the liked set in the background — otherwise every song past that page
    // plays without a lit heart.
    likesFor(gateway).addAll(value.liked?.trackIds ?? const <String>[]);
    unawaited(hydrateLikes(gateway));
  }

  /// Walks every favorites page and adds the ids to the liked set. Runs after
  /// the visible library has painted, so a large account never blocks login.
  Future<void> hydrateLikes(MusicGateway gateway) async {
    if (!gateway.supports(MusicCapability.favorites) || gateway.user == null) {
      return;
    }
    final String namespace = gateway.cacheNamespace;
    if (_likesHydrated.contains(namespace) || !_likesHydrating.add(namespace)) {
      return;
    }
    final int session = _likeSessions[namespace] ?? 0;
    bool current() =>
        !state._presentationDisposed &&
        gateway.cacheNamespace == namespace &&
        (_likeSessions[namespace] ?? 0) == session &&
        gateway.user != null;
    try {
      var offset = 0;
      while (true) {
        if (!current()) return;
        final MusicPage<MusicSong> page = await gateway.favorites(
          limit: 100,
          offset: offset,
        );
        if (!current()) return;
        final Set<String> likes = likesFor(gateway);
        var changed = false;
        for (final MusicSong song in page.items) {
          if (likes.add(song.id.cacheKey)) changed = true;
        }
        if (changed && !state._presentationDisposed) state.notifyListeners();
        if (!page.hasMore || page.items.isEmpty) {
          _likesHydrated.add(namespace);
          return;
        }
        offset += page.items.length;
      }
    } catch (_) {
      // Leave the first-page snapshot in place; the next refresh retries.
    } finally {
      _likesHydrating.remove(namespace);
    }
  }

  /// A forced refresh must re-walk the likes so a change made elsewhere lands.
  void resetLikesHydration(MusicGateway gateway) {
    final namespace = gateway.cacheNamespace;
    _likesHydrated.remove(namespace);
    _likesHydrating.remove(namespace);
    likesFor(gateway).clear();
  }

  bool isLiked(String key) {
    final id = MusicId.tryParse(key);
    if (id == null) return false;
    try {
      return likesFor(state.catalog.connections.resolve(id)).contains(key);
    } catch (_) {
      return false;
    }
  }

  bool busy = false;
  int _request = 0;
  static const _selectedKey = 'lazer_music_connection';
  static const _lastAccountKey = 'lazer_last_music_account';

  void cancelPending() {
    _request++;
  }

  MusicGateway? get lastSessionGateway {
    final key = _lastSessionKey;
    if (key == null) return null;
    for (final gateway in state.musicConnections) {
      if (GatewayRegistry.keyOf(gateway) == key &&
          _sessionFor(key, gateway) != null) {
        return gateway;
      }
    }
    return null;
  }

  void rememberActiveSession() {
    final current = state.user;
    if (current.isGuest || state.catalog.activeGateway is LocalMusicGateway) {
      return;
    }
    final key = state.activeConnectionKey;
    _sessions[key] = current;
    _lastSessionKey = key;
  }

  void forgetActiveSession() {
    final key = state.catalog.activeGateway is LocalMusicGateway
        ? _lastSessionKey
        : state.activeConnectionKey;
    if (key == null) return;
    _sessions.remove(key);
    if (_lastSessionKey == key) _lastSessionKey = _sessions.keys.lastOrNull;
  }

  SessionUser? _sessionFor(String key, MusicGateway gateway) {
    final account = gateway.user;
    if (account == null) {
      _sessions.remove(key);
      return null;
    }
    final remembered = _sessions[key];
    if (remembered?.handle == account.id.cacheKey) return remembered;
    return SessionUser(
      name: account.name,
      handle: account.id.cacheKey,
      method: AuthMethod.password,
      detail: gateway.provider.name,
      userId: int.tryParse(account.id.value) ?? 1,
      avatarUrl: account.avatarUrl,
      signature: account.signature,
      membership: account.membership,
    );
  }

  Map<String, SessionUser> get accounts {
    final result = <String, SessionUser>{};
    for (final gateway in state.musicConnections) {
      final key = GatewayRegistry.keyOf(gateway);
      final account = _sessionFor(key, gateway);
      if (account != null) result[key] = account;
    }
    return Map.unmodifiable(result);
  }

  Future<void> adoptLogin(
    MusicGateway gateway,
    SessionUser account, {
    String? expectedActiveKey,
  }) async {
    final key = GatewayRegistry.keyOf(gateway);
    _sessions[key] = account;
    _lastSessionKey = key;
    // The credentials that answer for this connection just changed. Retire the
    // library, recommendations, favorites and play record stored by the
    // previous session before anything can paint them again.
    forgetAccount(gateway);
    // Signing in selects the account that was just authenticated when the
    // platform the listener started from is still visible. A late login for a
    // platform they switched away from must not steal focus from the current
    // source.
    final bool stillSelected = expectedActiveKey == null
        ? identical(gateway, state.catalog.activeGateway)
        : state.activeConnectionKey == expectedActiveKey;
    if (stillSelected) {
      _activate(key);
      state._user = account;
      state.collections = UserCollections.empty;
      state._collectionsPending = null;
      state._collectionsGeneration++;
      // Signing in must read the account now, not replay a snapshot that a
      // previous session left behind: the listener just proved who they are.
      await state.refreshHome(force: true);
    }
    unawaited(state._refreshMissingArtwork());
    unawaited(_save());
    state.notifyListeners();
  }

  /// Drops every snapshot and derived value cached for [gateway]'s account.
  ///
  /// A session boundary retires the account data in three places: the catalog
  /// cache (its generation rotates, so disk and memory entries become
  /// unreachable), the collections and hearts this state holds, and the
  /// favorites walk, which is restarted for the next session instead of
  /// appending to a retired set.
  void forgetAccount(MusicGateway gateway) {
    final String namespace = gateway.cacheNamespace;
    _collectionsByAccount.remove(namespace);
    _likesByAccount.remove(namespace);
    _likesHydrated.remove(namespace);
    _likesHydrating.remove(namespace);
    _likeSessions[namespace] = (_likeSessions[namespace] ?? 0) + 1;
    state.catalog.rotateSession(gateway);
  }

  Future<void> signOut(MusicGateway owner) async {
    final key = GatewayRegistry.keyOf(owner);
    cancelPending();
    _sessions.remove(key);
    // Retire the account's snapshots before the credentials are dropped, so
    // signing the same account back in cannot be answered from them.
    forgetAccount(owner);
    if (_lastSessionKey == key) _lastSessionKey = null;
    await removeConnectionPlayback(owner);
    try {
      if (owner is MusicAccountGateway) {
        await owner.logout();
      } else {
        owner.clearSession();
      }
    } catch (_) {
      owner.clearSession();
    }
    if (state._presentationDisposed) return;
    // The signed-out feed is a session of its own: read it again instead of
    // showing what an earlier guest session cached.
    state.catalog.rotateSession(owner);
    if (identical(state.catalog.activeGateway, owner) ||
        state.catalog.activeGateway is LocalMusicGateway) {
      _activate(state.activeConnectionKey);
      unawaited(state.refreshHome());
    }
    await _save();
    state.notifyListeners();
  }

  Future<void> removeConnectionPlayback(MusicGateway owner) async {
    bool owned(Track track) {
      final id = MusicId.tryParse(track.id);
      return id != null &&
          id.provider == owner.provider.id &&
          id.connection == owner.connectionId &&
          !state._playableFilesById.containsKey(track.id);
    }

    // A sign-out can wait for a play report, a room leave or a native stop.
    // Re-evaluate the latest queue after a superseded reset; the old retained
    // snapshot must never replace a song the listener selected in that wait.
    while (!state._presentationDisposed) {
      final retained = state._queue.where((track) => !owned(track)).toList();
      if (retained.length == state._queue.length) return;
      final playing = state.current;
      final position = state.precisePosition;
      final activity = state._queueActivity;
      final generation = state._generation;
      bool stillCurrent() =>
          !state._presentationDisposed &&
          state._queueActivity == activity &&
          state._generation == generation &&
          state.current == playing;
      if (playing == null || owned(playing)) {
        if (!await _resetPlayback(retained, stillCurrent: stillCurrent)) {
          continue;
        }
        return;
      }
      final removedBefore = state._queue
          .take(state._queueIndex)
          .where(owned)
          .length;
      state._queue = retained;
      state._queueIndex -= removedBefore;
      state._queuedNextIndex = null;
      if (state._realActive && state._playing) {
        unawaited(state._startAudio(resumeAt: position));
      }
      state._markQueueChanged();
      await state._saveQueue();
      return;
    }
  }

  Future<void> select(String key) async {
    if (key == state.activeConnectionKey || busy) return;
    if (!state.musicConnections.any(
      (gateway) => GatewayRegistry.keyOf(gateway) == key,
    )) {
      throw ArgumentError('Unknown music connection.');
    }
    final request = ++_request;
    busy = true;
    state.notifyListeners();
    try {
      rememberActiveSession();
      await state.listenTogether.leave();
      final target = state.musicConnections.firstWhere(
        (value) => GatewayRegistry.keyOf(value) == key,
      );
      if (target is LuaMusicGateway && target.user == null) {
        try {
          await target.checkSession();
        } catch (_) {
          /* Preserve the last known account while offline. */
        }
      }
      if (request != _request || state._presentationDisposed) return;
      _activate(key);
      await _save();
      unawaited(state._refreshMissingArtwork());
      unawaited(state.refreshHome());
    } finally {
      busy = false;
      if (!state._presentationDisposed) state.notifyListeners();
    }
  }

  /// Takes one connection out of the catalogue and erases everything it cached.
  ///
  /// A plugin the manager stopped providing must not keep a seat in the source
  /// list. Its session, hearts, cached home/detail pages and play record belong
  /// to an account that no longer answers, and the queue entries it owned belong
  /// to a source that can no longer resolve them — leaving any of it behind is
  /// what made a disabled plugin's music play next to local music.
  ///
  /// Playback is cleaned through [removeConnectionPlayback], which re-evaluates
  /// the latest queue after a superseded reset; that is what keeps a song the
  /// listener picked during the wait. Everything else has no such race: the
  /// generation rotation in [forgetAccount] already retires the cached pages,
  /// and the registry removal happens last so the cached home of a session that
  /// is going away is dropped while [MusicGateway.cacheNamespace] still says
  /// which one it was.
  Future<void> _retireGateway(MusicGateway gateway) async {
    final registry = state.catalog.connections;
    final key = GatewayRegistry.keyOf(gateway);
    _pluginConnectionKeys.remove(key);
    _sessions.remove(key);
    forgetAccount(gateway);
    if (_lastSessionKey == key) _lastSessionKey = _sessions.keys.lastOrNull;
    try {
      await removeConnectionPlayback(gateway);
    } catch (_) {
      // A provider that is already gone cannot strand the connection: the
      // source still has to leave the registry and the selection.
    }
    registry.remove(key, close: false);
  }

  /// Retires [gateways] and keeps one selectable source visible afterwards.
  Future<void> _retireGateways(List<MusicGateway> gateways) async {
    if (gateways.isEmpty) return;
    final registry = state.catalog.connections;
    final wasActive = gateways.any(
      (gateway) => identical(gateway, registry.active),
    );
    cancelPending();
    for (final gateway in gateways) {
      await _retireGateway(gateway);
    }
    // Nothing is left pointing at the retired source. Landing on the registry's
    // current connection also drops the home feed and the derived page state of
    // a session that ended, instead of leaving a ghost selection behind.
    if (wasActive) {
      final active = registry.active;
      if (active != null) _activate(GatewayRegistry.keyOf(active));
    }
    await _save();
    if (!state._presentationDisposed) state.notifyListeners();
  }

  Future<void> beforePluginChange(String pluginId) async {
    final registry = state.catalog.connections;
    final owned = registry.connections
        .where(
          (gateway) =>
              gateway is LuaMusicGateway && gateway.pluginId == pluginId,
        )
        .toList();
    cancelPending();
    // The VM that answers for these connections is about to be replaced, so the
    // account snapshot, the cached pages and any playback it owned go first.
    await _retireGateways(owned);
  }

  Future<void> synchronizePlugins({bool refresh = true}) async {
    if (state._presentationDisposed) return;
    final registry = state.catalog.connections;
    final activeKey = state.activeConnectionKey;
    final fresh = <MusicGateway>[];
    final provided = <String>{};
    for (final gateway in state.pluginManager.gateways) {
      final String key = GatewayRegistry.keyOf(gateway);
      provided.add(key);
      final previous = registry.connections
          .where((value) => GatewayRegistry.keyOf(value) == key)
          .firstOrNull;
      _pluginConnectionKeys.add(key);
      if (identical(previous, gateway)) continue;
      if (previous != null) {
        registry.remove(key, close: false);
      }
      registry.add(gateway);
      fresh.add(gateway);
    }
    // This used to only ever add. A connection the manager no longer provides —
    // a disabled, restarted or uninstalled plugin — stayed registered forever, so
    // the player kept both the plugin's catalogue and local music in one list.
    final retired = <MusicGateway>[
      for (final gateway in registry.connections)
        if (_pluginConnectionKeys.contains(GatewayRegistry.keyOf(gateway)) &&
            !provided.contains(GatewayRegistry.keyOf(gateway)))
          gateway,
    ];
    // Keys whose connection is already gone are dropped as well, so a plugin that
    // is re-enabled later is adopted as a fresh source instead of a remembered one.
    _pluginConnectionKeys.removeWhere(
      (key) =>
          !provided.contains(key) &&
          !registry.connections.any(
            (gateway) => GatewayRegistry.keyOf(gateway) == key,
          ),
    );
    await _retireGateways(retired);
    if (state._presentationDisposed) return;
    await Future.wait([
      for (final gateway in fresh)
        () async {
          try {
            await gateway.checkSession();
          } catch (_) {
            /* Offline credentials remain in plugin storage. */
          }
        }(),
    ]);
    if (state._presentationDisposed) return;
    var selected = activeKey;
    if (refresh &&
        fresh.isNotEmpty &&
        state.catalog.activeGateway is LocalMusicGateway) {
      selected = GatewayRegistry.keyOf(fresh.first);
    }
    if (registry.connections.any(
      (value) => GatewayRegistry.keyOf(value) == selected,
    )) {
      _activate(selected);
    }
    if (refresh) {
      await _save();
      unawaited(state._refreshMissingArtwork());
      unawaited(state.refreshHome());
    }
  }

  Future<void> saveSelection() => _save();

  Future<bool> _resetPlayback(
    List<Track> retained, {
    required bool Function() stillCurrent,
  }) async {
    state._finishPlaySession();
    await state._flushPlayUploads();
    if (!stillCurrent()) return false;
    await state.listenTogether.leave();
    if (!stillCurrent()) return false;
    state._finishListening();
    state.pause();
    // pause notifies synchronously; listeners may already have selected a song.
    if (!stillCurrent()) return false;
    state._realActive = false;
    state._clearQueuedNext();
    state._queueId = null;
    final generation = ++state._generation;
    state._lyricGeneration++;
    final activity = state._queueActivity;
    final playing = state.current;
    await state.audioEngine?.stop();
    if (state._presentationDisposed ||
        state._generation != generation ||
        state._queueActivity != activity ||
        state.current != playing) {
      return false;
    }
    // Commit the filtered snapshot once, before the next asynchronous write.
    // There are no playback mutations after persistence can yield to a new play.
    state._queue = retained;
    state.currentArtwork.update(null);
    state._lyricSnapshots.clear();
    state._lyricRequest = null;
    state._queueIndex = 0;
    state._markQueueChanged();
    state._position = Duration.zero;
    state._station?.close();
    state._station = null;
    state.lyrics = const [];
    state.lyricsLoading = false;
    state.lyricsPureMusic = false;
    state.lyricsImported = false;
    state.lyricsError = null;
    state._lyricsTrackId = null;
    state._metadataLoaded.clear();
    await state._saveQueue();
    return true;
  }

  void _activate(String key) {
    state.catalog.selectConnection(key);
    final gateway = state.catalog.activeGateway;
    SessionUser? session;
    if (gateway is LocalMusicGateway) {
      // Local playback has no account, but selecting it must not turn the
      // application-wide account into a logout. Keep the last signed-in
      // account visible until the user explicitly signs out.
      final last = lastSessionGateway;
      session = last == null
          ? null
          : _sessionFor(GatewayRegistry.keyOf(last), last);
      if (session == null) {
        for (final candidate in state.musicConnections) {
          if (candidate is LocalMusicGateway) continue;
          final candidateKey = GatewayRegistry.keyOf(candidate);
          final restored = _sessionFor(candidateKey, candidate);
          if (restored != null && !restored.isGuest) {
            _sessions[candidateKey] = restored;
            _lastSessionKey = candidateKey;
            session = restored;
            break;
          }
        }
      }
    } else {
      session = _sessionFor(key, gateway);
    }
    if (session != null && !session.isGuest) {
      state._user = session;
      if (gateway is! LocalMusicGateway) {
        _sessions[key] = session;
        _lastSessionKey = key;
      }
    } else {
      state._user = SessionUser.guest;
    }
    state.collections =
        _collectionsByAccount[gateway.cacheNamespace] ?? UserCollections.empty;
    state._qrConfirmed = false;
    state._collectionsGeneration++;
    state.collectionsLoading = false;
    state.collectionsError = null;
    state._collectionsPending = null;
    state.playStats = const [];
    state._playStatsUid = null;
    state.playStatsLoading = false;
    state.discoveryCharts = const [];
    state.discoveryChartsError = null;
    state.notifyListeners();
  }

  Future<void> restore() async {
    try {
      for (final gateway
          in state.musicConnections.whereType<MusicAccountGateway>()) {
        if (gateway.user != null) continue;
        try {
          await gateway.checkSession();
        } catch (_) {}
      }
      final prefs = await SharedPreferences.getInstance();
      _lastSessionKey = prefs.getString(_lastAccountKey);
      final selected =
          prefs.getString(_selectedKey) ??
          (state.pluginManager.gateways.isEmpty
              ? null
              : GatewayRegistry.keyOf(state.pluginManager.gateways.first));
      if (selected != null &&
          state.musicConnections.any(
            (gateway) => GatewayRegistry.keyOf(gateway) == selected,
          )) {
        _activate(selected);
      } else {
        _activate(state.activeConnectionKey);
      }
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_selectedKey, state.activeConnectionKey);
      if (_lastSessionKey != null) {
        await prefs.setString(_lastAccountKey, _lastSessionKey!);
      } else {
        await prefs.remove(_lastAccountKey);
      }
    } catch (_) {}
  }

  Future<Playlist> createPlaylist(
    MusicGateway gateway,
    String name,
    bool privacy,
  ) async {
    if (gateway.user == null || !gateway.supports(MusicCapability.editPlaylists)) {
      throw StateError('This account cannot create playlists.');
    }
    final namespace = gateway.cacheNamespace;
    final created = await gateway.createPlaylist(name, isPublic: !privacy);
    gateway.remoteId(created.id, MusicEntityKind.playlist);
    final playlist = state.catalog.playlistFromMusicPlaylist(created);
    if (!state._presentationDisposed && gateway.cacheNamespace == namespace) {
      if (identical(state.catalog.activeGateway, gateway)) {
        await state.refreshCollections(force: true);
      } else {
        _collectionsByAccount.remove(namespace);
        await state.catalog.invalidatePlatformCollections(gateway);
      }
    }
    return playlist;
  }

  Future<void> addSong(String playlistKey, String songKey) async {
    final playlist = MusicId.tryParse(playlistKey);
    final song = MusicId.tryParse(songKey);
    if (playlist == null ||
        playlist.kind != MusicEntityKind.playlist ||
        song == null ||
        song.kind != MusicEntityKind.song ||
        playlist.connection != song.connection ||
        playlist.provider != song.provider) {
      throw ArgumentError('歌曲和歌单必须属于同一个音乐平台账号。'); // i18n:key
    }
    final gateway = state.catalog.connections.resolve(playlist);
    if (gateway.user == null) {
      throw StateError('Sign in to add songs to a playlist.');
    }
    final namespace = gateway.cacheNamespace;
    final favorites = _collectionsByAccount[namespace]?.liked;
    if (playlist.value == '__lazer_favorites__' ||
        favorites?.id == playlistKey) {
      await gateway.setFavorite(song, true);
      likesFor(gateway).add(song.cacheKey);
      await state.catalog.invalidatePlatformFavorites(
        gateway,
        playlistId: playlistKey,
      );
    } else {
      await gateway.addToPlaylist(playlist, [song]);
      await state.catalog.invalidatePlaylist(playlistKey);
      await state.catalog.invalidatePlatformCollections(gateway);
    }
    await _reloadCollections(gateway, namespace);
  }

  Future<void> _reloadCollections(
    MusicGateway gateway,
    String namespace,
  ) async {
    _collectionsByAccount.remove(namespace);
    if (gateway.cacheNamespace != namespace || state._presentationDisposed) {
      return;
    }
    if (identical(state.catalog.activeGateway, gateway)) {
      await state.refreshCollections();
    } else {
      final value = await state.catalog.platformCollections(gateway);
      if (gateway.cacheNamespace == namespace) {
        rememberCollections(gateway, value);
      }
    }
  }

  Future<void> toggleLike() async {
    final key = state.current?.id;
    final id = MusicId.tryParse(key ?? '');
    if (id == null) return;
    try {
      final gateway = state.catalog.connections.resolve(id);
      if (gateway.user == null) return;
      final namespace = gateway.cacheNamespace;
      final favorites = likesFor(gateway);
      final favorite = !favorites.contains(key);
      await gateway.setFavorite(id, favorite);
      if (gateway.cacheNamespace != namespace) return;
      favorite ? favorites.add(key!) : favorites.remove(key);
      state.likeError = null;
      await state.catalog.invalidatePlatformFavorites(
        gateway,
        playlistId: _collectionsByAccount[namespace]?.liked?.id,
      );
      await _reloadCollections(gateway, namespace);
    } catch (_) {
      state.likeError = '收藏失败，请稍后重试。'; // i18n:key
    }
    if (!state._presentationDisposed) state.notifyListeners();
  }

  Future<void> hydrate(Track track, MusicId id) async {
    if (state._presentationDisposed ||
        state._metadataPending.contains(track.id)) {
      return;
    }
    state._metadataPending.add(track.id);
    var retryForAccount = false;
    try {
      final owner = state.catalog.connections.resolve(id);
      final namespace = owner.cacheNamespace;
      final value = await owner.song(id);
      if (state._presentationDisposed ||
          owner.cacheNamespace != namespace ||
          !identical(state.catalog.connections.resolve(id), owner)) {
        retryForAccount =
            !state._presentationDisposed && owner.cacheNamespace != namespace;
        return;
      }
      final updated = state.catalog.trackFromMusicSong(value);
      Track merge(Track entry) => Track(
        id: entry.id,
        title: entry.title.isEmpty ? updated.title : entry.title,
        artist: entry.artist.isEmpty ? updated.artist : entry.artist,
        artists: updated.artists.isEmpty ? entry.artists : updated.artists,
        album: entry.album.isEmpty ? updated.album : entry.album,
        albumId: updated.albumId > 0 ? updated.albumId : entry.albumId,
        albumKey: updated.albumKey ?? entry.albumKey,
        duration: entry.duration > Duration.zero
            ? entry.duration
            : updated.duration,
        coverSeed: entry.coverSeed,
        accent: entry.accent,
        coverUrl: updated.coverUrl ?? entry.coverUrl,
        translatedTitle: updated.translatedTitle ?? entry.translatedTitle,
        localPath: entry.localPath,
      );
      List<Track>? refreshed(List<Track> tracks) {
        List<Track>? next;
        for (var index = 0; index < tracks.length; index++) {
          final Track entry = tracks[index];
          if (entry.id != track.id) continue;
          final Track merged = merge(entry);
          if (_sameTrackMetadata(entry, merged)) continue;
          (next ??= List<Track>.of(tracks))[index] = merged;
        }
        return next;
      }

      final List<Track>? queue = refreshed(state._queue);
      final List<Track>? recent = refreshed(state._recentTracks);
      if (queue != null) state._queue = queue;
      if (recent != null) state._recentTracks = recent;
      state._metadataLoaded.add(track.id);
      if (queue != null) {
        state._markQueueChanged();
        unawaited(state.refreshArtworkSeed());
        unawaited(state._saveQueue());
      }
      if (recent != null) unawaited(state._saveRecentTracks());
      if (queue != null || recent != null) state.notifyListeners();
    } catch (_) {
      // Metadata can retry when the account is reconnected.
    } finally {
      state._metadataPending.remove(track.id);
      if (retryForAccount) unawaited(state._refreshMissingArtwork());
    }
  }

  Future<void> report(Track track, Duration played, bool submission) async {
    try {
      final id = MusicId.tryParse(track.id);
      if (id == null) return;
      final gateway = state.catalog.connections.resolve(id);
      if (gateway.user == null || !gateway.supports(MusicCapability.scrobble)) {
        return;
      }
      state._enqueuePlay(
        _PlayReport(
          songId: id.cacheKey,
          account: gateway.cacheNamespace,
          kind: submission ? _PlayLogKind.play : _PlayLogKind.start,
          seconds: played.inSeconds,
        ),
      );
    } catch (_) {
      // A removed plugin must not interrupt local listening.
    }
  }
}

bool _sameTrackMetadata(Track a, Track b) {
  if (identical(a, b)) return true;
  if (a.id != b.id ||
      a.title != b.title ||
      a.artist != b.artist ||
      a.album != b.album ||
      a.duration != b.duration ||
      a.coverSeed != b.coverSeed ||
      a.accent != b.accent ||
      a.coverUrl != b.coverUrl ||
      a.albumId != b.albumId ||
      a.albumKey != b.albumKey ||
      a.translatedTitle != b.translatedTitle ||
      a.localPath != b.localPath ||
      a.artists.length != b.artists.length) {
    return false;
  }
  for (var index = 0; index < a.artists.length; index++) {
    final ArtistRef left = a.artists[index];
    final ArtistRef right = b.artists[index];
    if (left.id != right.id ||
        left.name != right.name ||
        left.coverUrl != right.coverUrl ||
        left.platformKey != right.platformKey) {
      return false;
    }
  }
  return true;
}
