import 'build_safe_state.dart';
import 'spring_buttons.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import '../animation/apple_modal.dart';

import '../data/catalog.dart' show UserCollections;
import '../data/models.dart';
import '../gateway/music_gateway.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import '../theme/apple_design.dart';
import '../theme/lazer_theme.dart';
import 'artwork_image.dart';
import '../theme/shape_scale.dart';

/// Adds [track] to an existing playlist or creates a playlist for it.
Future<void> showAddToPlaylistDialog(
  BuildContext context,
  AppState state, {
  required Track track,
}) => _showPlaylistDialog(context, state, track: track);

/// Creates an empty playlist from the library.
Future<void> showCreatePlaylistDialog(BuildContext context, AppState state) =>
    _showPlaylistDialog(context, state);

Future<void> showCreateCloudPlaylistDialog(
  BuildContext context,
  AppState state,
) => showCreatePlaylistDialog(context, state);

Future<void> _showPlaylistDialog(
  BuildContext context,
  AppState state, {
  Track? track,
}) async {
  final Brightness brightness = Theme.of(context).brightness;
  final Color accent = state.accentSeed ?? AppleColors.musicRed;
  final Object? result = await showAppleDialog<Object>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: .32),
    builder: (BuildContext context) => Theme(
      data: buildAppleTheme(
        brightness: brightness,
        seedAccent: accent,
        fonts: state.fontPreferences,
        ui: state.pluginTheme ?? LazerThemeTokens.apple,
      ),
      child: _AddToPlaylistDialog(state: state, track: track),
    ),
  );
  if (!context.mounted) return;
  _showResult(context, result);
}

void _showResult(BuildContext context, Object? result) {
  if (result == null || !context.mounted) return;
  final String message = switch (result) {
    final Playlist playlist => '已创建「${playlist.name}」', // i18n:key
    final String text => text,
    _ => '',
  };
  if (message.isEmpty) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      behavior: SnackBarBehavior.floating,
      content: Text(context.tr(message)),
    ),
  );
}

class _AddToPlaylistDialog extends StatefulWidget {
  const _AddToPlaylistDialog({required this.state, this.track});

  final AppState state;

  /// `null` creates a playlist without adding anything to it.
  final Track? track;

  @override
  State<_AddToPlaylistDialog> createState() => _AddToPlaylistDialogState();
}

enum _PlaylistStep { pick, chooseType, create }

// A gateway can change the account it represents without changing instance.
typedef _PlaylistSource = ({MusicGateway? gateway, String? namespace});

class _AddToPlaylistDialogState extends State<_AddToPlaylistDialog>
    with BuildSafeState<_AddToPlaylistDialog> {
  final TextEditingController _name = TextEditingController();
  _PlaylistStep _step = _PlaylistStep.pick;
  PlaylistCreationMode _type = PlaylistCreationMode.crossPlatform;
  bool _remember = false;
  bool _private = false;
  bool _busy = false;
  bool _loading = false;
  bool _loadFailed = false;
  int _loadVersion = 0;
  UserCollections _collections = UserCollections.empty;
  late _PlaylistSource _source;
  String? _error;
  String? _busyPlaylistId;
  Playlist? _createdPlaylist;
  _PlaylistSource? _createdSource;

  AppState get state => widget.state;
  bool get _routeActive => mounted && ModalRoute.of(context)?.isActive == true;

  _PlaylistSource get _currentSource {
    final gateway = state.playlistGatewayFor(widget.track);
    return (gateway: gateway, namespace: gateway?.cacheNamespace);
  }

  bool _supports(MusicCapability capability) {
    final gateway = _source.gateway;
    return gateway != null &&
        gateway.user != null &&
        gateway.supports(capability);
  }

  void _closeDialog([Object? result]) {
    if (!_routeActive) return;
    final route = ModalRoute.of(context)!;
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop(result);
    } else {
      navigator.removeRoute(route, result);
    }
  }

  @override
  void initState() {
    super.initState();
    _source = _currentSource;
    if (widget.track == null) {
      _startCreating();
    } else {
      unawaited(_loadCollections());
    }
    state.addListener(_libraryChanged);
  }

  @override
  void dispose() {
    state.removeListener(_libraryChanged);
    _name.dispose();
    super.dispose();
  }

  void _libraryChanged() {
    final source = _currentSource;
    final changed = source != _source;
    setState(() {
      if (!changed) return;
      _source = source;
      _collections = UserCollections.empty;
      _loading = false;
      _loadFailed = false;
      if (_step != _PlaylistStep.pick &&
          _type == PlaylistCreationMode.singlePlatform &&
          !_busy &&
          _createdPlaylist == null) {
        _chooseType();
      }
    });
    if (changed && widget.track != null) unawaited(_loadCollections());
  }

  void _chooseType() {
    _step = _PlaylistStep.chooseType;
    _type = _supports(MusicCapability.editPlaylists)
        ? PlaylistCreationMode.singlePlatform
        : PlaylistCreationMode.crossPlatform;
    _remember = false;
    _error = null;
  }

  void _startCreating() {
    final preferred = state.playlistCreationMode;
    if (preferred == PlaylistCreationMode.ask ||
        (preferred == PlaylistCreationMode.singlePlatform &&
            !_supports(MusicCapability.editPlaylists))) {
      _chooseType();
    } else {
      _step = _PlaylistStep.create;
      _type = preferred;
      _remember = false;
      _error = null;
    }
  }

  void _cancelCreation() {
    if (_busy || widget.track == null) {
      _closeDialog();
      return;
    }
    final refresh = _createdSource != null;
    setState(() {
      _step = _PlaylistStep.pick;
      _createdPlaylist = null;
      _createdSource = null;
      _error = null;
    });
    if (refresh) unawaited(_loadCollections());
  }

  Future<void> _loadCollections() async {
    final version = ++_loadVersion;
    if (!_supports(MusicCapability.editPlaylists) &&
        !_supports(MusicCapability.favorites)) {
      return;
    }
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final loaded = await state.playlistCollectionsFor(_source.gateway!);
      if (!mounted || version != _loadVersion) return;
      setState(() {
        _collections = loaded;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || version != _loadVersion) return;
      setState(() {
        _loadFailed = true;
        _loading = false;
      });
    }
  }

  Future<void> _addTo(Playlist playlist, {_PlaylistSource? source}) async {
    final Track? track = widget.track;
    if (_busy || track == null || _step != _PlaylistStep.pick || !_routeActive) {
      return;
    }
    if (source != null && source != _currentSource) {
      _libraryChanged();
      return;
    }
    setState(() {
      _busy = true;
      _busyPlaylistId = playlist.id;
      _error = null;
    });
    try {
      await state.addTrackToPlaylist(playlist.id, track);
      _closeDialog('已添加到「${playlist.name}」'); // i18n:key
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _busyPlaylistId = null;
        _error = '添加失败，请稍后重试。'; // i18n:key
      });
    }
  }

  Future<void> _createAndAdd() async {
    if (_busy || _step != _PlaylistStep.create || !_routeActive) return;
    final String name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请输入歌单名称'); // i18n:key
      return;
    }
    if (name.characters.length > 40) {
      setState(() => _error = '歌单名称不能超过 40 个字符'); // i18n:key
      return;
    }
    final single = _type == PlaylistCreationMode.singlePlatform;
    final source = _currentSource;
    if (single &&
        _createdPlaylist == null &&
        (source != _source || !_supports(MusicCapability.editPlaylists))) {
      _libraryChanged();
      setState(_chooseType);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      Playlist? created = _createdPlaylist;
      if (created == null) {
        created = single
            ? await state.createPlaylistOn(
                source.gateway!,
                name,
                privacy: _private,
              )
            : await state.createCrossPlatformPlaylist(name);
        if (created == null) throw StateError('playlist not created');
        if (!_routeActive) return;
        _createdPlaylist = created;
        _createdSource = single ? source : null;
      }
      if (_createdSource != null && _createdSource != _currentSource) {
        throw StateError('playlist account changed');
      }
      final Track? track = widget.track;
      if (track != null) {
        await state.addTrackToPlaylist(created.id, track);
        if (!_routeActive) return;
      }
      if (_remember) {
        try {
          await state.setPlaylistCreationMode(_type);
        } catch (_) {
          _closeDialog('歌单已保存，但未能记住类型选择。'); // i18n:key
          return;
        }
      }
      _closeDialog(
        track == null ? created : '已创建并添加到「${created.name}」', // i18n:key
      );
    } catch (_) {
      if (!_routeActive) return;
      setState(() {
        _busy = false;
        _error = _createdPlaylist == null
            ? '创建失败，请稍后重试。' // i18n:key
            : '添加失败，请稍后重试。'; // i18n:key
      });
    }
  }

  @override
  Widget build(BuildContext context) => switch (_step) {
    _PlaylistStep.pick => _pickView(context),
    _PlaylistStep.chooseType => _typeView(),
    _PlaylistStep.create => _createView(context),
  };

  Widget _typeView() {
    final canCreateSingle = _supports(MusicCapability.editPlaylists);
    return AlertDialog(
      title: const TrText('选择歌单类型'),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RadioGroup<PlaylistCreationMode>(
                groupValue: _type,
                onChanged: (value) {
                  if (value != null) setState(() => _type = value);
                },
                child: Column(
                  children: [
                    RadioListTile<PlaylistCreationMode>(
                      contentPadding: EdgeInsets.zero,
                      value: PlaylistCreationMode.singlePlatform,
                      enabled: canCreateSingle,
                      title: const TrText('单平台歌单'),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const TrText('同步到平台账号，只能添加该平台的歌曲。'),
                          if (!canCreateSingle)
                            const TrText('创建单平台歌单需要已登录且支持歌单编辑的平台。'),
                        ],
                      ),
                    ),
                    const RadioListTile<PlaylistCreationMode>(
                      contentPadding: EdgeInsets.zero,
                      value: PlaylistCreationMode.crossPlatform,
                      title: TrText('跨平台歌单'),
                      subtitle: TrText('保存在本机，可添加不同平台的歌曲和本地音乐。'),
                    ),
                  ],
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const TrText('记住我的选择'),
                value: _remember,
                onChanged: (value) => setState(() => _remember = value ?? false),
              ),
            ],
          ),
        ),
      ),
      actions: [
        SpringTextButton(onPressed: _cancelCreation, child: const TrText('取消')),
        SpringFilledButton(
          onPressed: () => setState(() => _step = _PlaylistStep.create),
          child: const TrText('下一步'),
        ),
      ],
    );
  }

  Widget _pickView(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final source = _source;
    final crossPlatform = state.crossPlatformPlaylists;
    final List<Playlist> targets = <Playlist>[
      ...crossPlatform,
      if (_supports(MusicCapability.favorites) && _collections.liked != null)
        _collections.liked!,
      if (_supports(MusicCapability.editPlaylists)) ..._collections.created,
    ];
    final error = _error ?? (_loadFailed ? '歌单加载失败，请重试' : null); // i18n:key
    return AlertDialog(
      title: const TrText('添加到歌单'),
      contentPadding: const EdgeInsets.fromLTRB(0, 8, 0, 0),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _CreateTile(onTap: _busy ? null : () => setState(_startCreating)),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Center(
                  child: SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              ),
            if (targets.isEmpty && !_loading && !_loadFailed)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
                child: Text(
                  context.tr('还没有创建的歌单。'),
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: apple.secondaryLabel),
                ),
              ),
            if (targets.isNotEmpty)
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: targets.length,
                  itemBuilder: (BuildContext context, int index) {
                    final Playlist playlist = targets[index];
                    final cross = index < crossPlatform.length;
                    return _PlaylistTile(
                      playlist: playlist,
                      crossPlatform: cross,
                      busy: _busyPlaylistId == playlist.id,
                      enabled: !_busy,
                      onTap: () => unawaited(
                        _addTo(playlist, source: cross ? null : source),
                      ),
                    );
                  },
                ),
              ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 4, 24, 8),
                child: Text(
                  context.tr(error),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            if (_loadFailed)
              SpringTextButton(
                onPressed: _loading ? null : _loadCollections,
                child: const TrText('重试'),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        SpringTextButton(onPressed: _closeDialog, child: const TrText('取消')),
      ],
    );
  }

  Widget _createView(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final single = _type == PlaylistCreationMode.singlePlatform;
    return AlertDialog(
      title: single ? const TrText('创建单平台歌单') : const TrText('创建跨平台歌单'),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _name,
                autofocus: true,
                enabled: !_busy && _createdPlaylist == null,
                maxLength: 40,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => unawaited(_createAndAdd()),
                decoration: InputDecoration(
                  labelText: context.tr('歌单名称'),
                  hintText: context.tr('例如：夜间散步'),
                  counterStyle: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: apple.tertiaryLabel),
                ),
              ),
              if (single) ...[
                const SizedBox(height: 8),
                Text(
                  context.tr('谁可以看到这个歌单'),
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: apple.secondaryLabel,
                  ),
                ),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  segments: <ButtonSegment<bool>>[
                    ButtonSegment<bool>(
                      value: false,
                      label: Text(context.tr('公开·所有人可见')),
                      icon: const Icon(Icons.public_rounded, size: 17),
                    ),
                    ButtonSegment<bool>(
                      value: true,
                      label: Text(context.tr('仅自己可见')),
                      icon: const Icon(Icons.lock_outline_rounded, size: 17),
                    ),
                  ],
                  selected: <bool>{_private},
                  onSelectionChanged: _busy || _createdPlaylist != null
                      ? null
                      : (value) => setState(() => _private = value.first),
                ),
              ],
              if (_error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  context.tr(_error!),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
                if (single && _createdPlaylist == null)
                  SpringTextButton(
                    onPressed: () => setState(_chooseType),
                    child: const TrText('选择歌单类型'),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        SpringTextButton(onPressed: _cancelCreation, child: const TrText('取消')),
        SpringFilledButton(
          onPressed: _busy ? null : () => unawaited(_createAndAdd()),
          child: _busy
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : TrText(_createdPlaylist == null ? '创建' : '重试'),
        ),
      ],
    );
  }
}

class _CreateTile extends StatelessWidget {
  const _CreateTile({this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return ListTile(
      onTap: onTap,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: apple.tertiaryFill,
          borderRadius: BorderRadius.circular(8 * AppleShape.scaleOf(context)),
        ),
        child: Icon(Icons.add_rounded, color: apple.label),
      ),
      title: const TrText('新建歌单'),
    );
  }
}

class _PlaylistTile extends StatelessWidget {
  const _PlaylistTile({
    required this.playlist,
    required this.crossPlatform,
    required this.busy,
    required this.enabled,
    required this.onTap,
  });

  final Playlist playlist;
  final bool crossPlatform;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return ListTile(
      onTap: enabled ? onTap : null,
      leading: SizedBox.square(
        dimension: 40,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8 * AppleShape.scaleOf(context)),
          child: _PlaylistCover(url: playlist.coverUrl),
        ),
      ),
      title: Text(playlist.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: DefaultTextStyle(
        style: Theme.of(context).textTheme.bodySmall!.copyWith(
          color: apple.secondaryLabel,
        ),
        child: Wrap(
          spacing: 8,
          children: [
            crossPlatform ? const TrText('跨平台歌单') : const TrText('单平台歌单'),
            Text(context.tr('${playlist.trackCount} 首')),
          ],
        ),
      ),
      trailing: busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
    );
  }
}

class _PlaylistCover extends StatelessWidget {
  const _PlaylistCover({required this.url});
  final String? url;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final Widget fallback = ColoredBox(
      color: apple.tertiaryFill,
      child: Icon(
        Icons.queue_music_rounded,
        size: 19,
        color: apple.tertiaryLabel,
      ),
    );
    final String? resolved = url?.trim();
    if (resolved == null || resolved.isEmpty) return fallback;
    return Image(
      image: ArtworkImage.forSize(
        resolved,
        logicalEdge: 40,
        devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      ),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (BuildContext context, Object? error, StackTrace? _) =>
          fallback,
    );
  }
}
