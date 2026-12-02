part of 'app_state.dart';

/// A stale preference of the wrong type should only affect its own setting.
class _AppearancePreferences {
  const _AppearancePreferences(this.store);
  final SharedPreferences store;

  T? _read<T>(String key) {
    final value = store.get(key);
    return value is T ? value : null;
  }

  String? getString(String key) => _read<String>(key);
  bool? getBool(String key) => _read<bool>(key);
  int? getInt(String key) => _read<int>(key);
  double? getDouble(String key) {
    final value = _read<num>(key);
    return value != null && value.isFinite ? value.toDouble() : null;
  }
}

class _StartupSkin {
  const _StartupSkin(this.pluginId, this.version, this.theme, this.layout);

  static const key = 'lazer_selected_skin_snapshot_v1';
  final String pluginId;
  final String version;
  final LazerThemeTokens theme;
  final LazerLayoutDefinition? layout;

  String encode() => jsonEncode({
    'plugin': pluginId,
    'version': version,
    'theme': theme.toJson(),
    'layout': layout?.toJson(),
  });

  static _StartupSkin? decode(Object? raw, String selectedId) {
    if (raw is! String) return null;
    final value = jsonDecode(raw);
    if (value is! Map) return null;
    final id = value['plugin'];
    final version = value['version'];
    final theme = value['theme'];
    final layout = value['layout'];
    if (id is! String ||
        !RegExp(r'^[a-z][a-z0-9_.-]{2,79}$').hasMatch(id) ||
        !PluginManifest.safePath(id) ||
        version is! String ||
        theme is! Map<String, dynamic> ||
        theme['id'] != selectedId ||
        (layout != null && layout is! Map<String, dynamic>)) {
      return null;
    }
    return _StartupSkin(
      id,
      version,
      LazerThemeTokens.fromJson(theme),
      layout is Map<String, dynamic>
          ? LazerLayoutDefinition.fromJson(layout)
          : null,
    );
  }
}

extension _StartupAppearanceAssets on AppState {
  /// A cold snapshot is provisional until all installed plugins are known.
  Future<void> _restoreSelectedSkin(SharedPreferences prefs) async {
    final selected = activeThemeId;
    _startupSkinUnresolved = !LazerThemeTokens.builtinThemes.any(
      (theme) => theme.id == selected,
    );
    final raw = prefs.get(_StartupSkin.key);
    if (raw == null) return;
    try {
      if (_startupSkinUnresolved) {
        final saved = _StartupSkin.decode(raw, selected);
        if (saved != null) {
          final version = await installedStartupSkinVersion(
            pluginManager,
            prefs,
            saved.pluginId,
          );
          if (activeThemeId != selected || _presentationDisposed) return;
          if (version == saved.version) {
            _selectedSkinSnapshot = saved;
            _showStartupSkin = true;
            _startupSkinUnresolved = false;
            await _syncSelectedSkin();
            return;
          }
          if (version == null) {
            await _forgetRemovedSkin();
            return;
          }
        }
      }
    } catch (_) {
      // A malformed snapshot or unreadable installation can retry via its VM.
    }
    if (activeThemeId == selected && !_presentationDisposed) {
      await _skinWriter.request();
    }
  }

  /// A null return means the existing snapshot already matches the selection.
  Future<void>? _syncSelectedSkin() {
    final previous = _selectedSkinSnapshot;
    final plugin = _selectedThemePlugin;
    if (plugin == null || plugin.runtime == null) {
      if (previous == null) return null;
      if (previous.theme.id == activeThemeId) {
        final owner = pluginManager.plugins
            .where((p) => p.manifest.id == previous.pluginId)
            .firstOrNull;
        // The cold inventory is populated one plugin at a time. Until restore
        // completes, an absent owner can still be waiting to start.
        if (_showStartupSkin &&
            (owner == null ||
                (owner.enabled &&
                    owner.error == null &&
                    owner.manifest.version == previous.version))) {
          return null;
        }
        if (owner == null || !owner.enabled) return _forgetRemovedSkin();
      }
      _selectedSkinSnapshot = null;
      _showStartupSkin = false;
      return _skinWriter.request();
    }
    final theme = plugin.theme!;
    final layout = plugin.layout;
    _showStartupSkin = false;
    _startupSkinUnresolved = false;
    final sameOwner =
        previous != null &&
        previous.pluginId == plugin.manifest.id &&
        previous.version == plugin.manifest.version;
    if (sameOwner &&
        identical(previous.theme, theme) &&
        identical(previous.layout, layout)) {
      return null;
    }
    _selectedSkinSnapshot = _StartupSkin(
      plugin.manifest.id,
      plugin.manifest.version,
      theme,
      layout,
    );
    // Runtime startup decodes fresh objects. Compare their content only as
    // identities change so an unchanged plugin does not rewrite preferences.
    if (sameOwner && previous.theme == theme && previous.layout == layout) {
      return null;
    }
    return _skinWriter.request();
  }

  Future<void> _forgetRemovedSkin() async {
    _selectedSkinSnapshot = null;
    _showStartupSkin = false;
    _startupSkinUnresolved = false;
    activeThemeId = LazerThemeTokens.mio.id;
    await _skinWriter.request();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (activeThemeId == LazerThemeTokens.mio.id) {
        await prefs.setString('lazer_theme_skin', activeThemeId);
      }
    } catch (_) {
      // The installation check still prevents stale tokens on the next launch.
    }
  }

  Future<void> _writeSelectedSkin() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = _selectedSkinSnapshot;
      if (current == null) {
        await prefs.remove(_StartupSkin.key);
      } else {
        await prefs.setString(_StartupSkin.key, current.encode());
      }
    } catch (_) {
      // The live skin remains available when preference storage is read-only.
    }
  }

  Future<void> _restoreImportedFont(SharedPreferences prefs) async {
    final generation = _fontGeneration;
    try {
      await ImportedFont.load(fontPreferences.family);
    } catch (_) {
      if (_presentationDisposed || _fontGeneration != generation) return;
      fontPreferences = fontPreferences.withFamily(
        const FontFamilyPreference(),
      );
      try {
        await prefs.setString(
          'lazer_font_preferences',
          fontPreferences.encode(),
        );
      } catch (_) {
        // Keep the fallback in memory when the preference store is unavailable.
      }
    }
  }

  Future<void> _restoreBackgroundImage(
    SharedPreferences prefs, {
    required bool player,
  }) async {
    final key = player
        ? 'lazer_player_background_image'
        : 'lazer_legacy_background_image';
    final stored = prefs.get(key);
    if (stored is! String) return;
    final path = await backgroundImageStore.restore(stored);
    if (_presentationDisposed || prefs.get(key) != stored) return;
    if (player) {
      playerBackgroundImagePath = path;
    } else {
      backgroundImagePath = path;
    }
    if (path == null || path.isEmpty) return;
    // All initial routes sit on the browse backdrop. Decode only the visible
    // image, using the same provider and resize key as CustomImageBackdrop.
    final decoded =
        !kIsWeb && !player && backgroundMode == AppBackgroundMode.customImage
        ? _decodeStartupBackground(path)
        : null;
    final portable = backgroundImageStore.preferenceValue(path);
    if (stored != portable) {
      try {
        await prefs.setString(key, portable);
      } catch (_) {
        // The resolved in-memory path remains usable for this launch.
      }
    }
    await decoded;
  }
}

Future<void> _decodeStartupBackground(String path) async {
  try {
    final stream = backgroundImageProvider(
      path,
    ).resolve(ImageConfiguration.empty);
    final ready = Completer<void>();
    final listener = ImageStreamListener(
      (image, _) {
        image.dispose();
        if (!ready.isCompleted) ready.complete();
      },
      onError: (Object error, StackTrace? stack) {
        if (!ready.isCompleted) ready.complete();
      },
    );
    stream.addListener(listener);
    try {
      await ready.future;
    } finally {
      stream.removeListener(listener);
    }
  } catch (_) {
    // The backdrop widget paints its page colour when decoding fails.
  }
}

Future<void> _prepareStartupLocale(AppLanguage language) async {
  try {
    final locale =
        language.locale ??
        AppLocalizations.resolveLocales(
          WidgetsBinding.instance.platformDispatcher.locales,
        );
    await AppLocalizations.loadLocale(locale);
  } catch (_) {
    // MaterialApp's delegate will retry an unavailable bundle when mounted.
  }
}

Future<void> _migrateBackgroundOpacities(
  SharedPreferences prefs, {
  double? browse,
  double? player,
}) async {
  // Only migrate explicit values. Each material mode keeps its own default.
  try {
    if (browse != null) {
      await prefs.setDouble('lazer_background_opacity', browse);
    }
    if (player != null) {
      await prefs.setDouble('lazer_player_background_opacity', player);
    }
    await prefs.setBool('lazer_background_opacity_direction', false);
  } catch (_) {
    // The restored in-memory veil already uses the current direction.
  }
}
