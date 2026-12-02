import '../widgets/build_safe_state.dart';
import '../widgets/spring_buttons.dart';
import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../data/catalog.dart';
import '../data/models.dart';
import '../downloads/download_dialog.dart';
import '../gateway/gateway.dart';
import '../widgets/settings_choice.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import '../state/detail_requests.dart';
import '../state/search_history_store.dart';
import '../theme/apple_design.dart';
import '../widgets/apple_ui.dart';
import '../widgets/catalog_links.dart';
import 'widgets.dart';
import 'playlist_grid.dart';
import '../animation/view_transitions.dart';
import '../theme/shape_scale.dart';

export 'playlist_grid.dart' show AppPlaylistGrid;

/// Search page reached from the rail (desktop) or the 搜索 tab (phones).
///
/// The field lives here rather than in the toolbar, so the page owns the
/// query and the results. Switching pages disposes it, which is
/// also what resets the search.
class AppSearchPage extends StatefulWidget {
  const AppSearchPage({
    super.key,
    required this.state,
    required this.onOpenPlaylist,
    this.topInset = 0,
  });

  final AppState state;
  final ValueChanged<Playlist> onOpenPlaylist;
  final double topInset;

  @override
  State<AppSearchPage> createState() => _AppSearchPageState();
}

class _AppSearchPageState extends State<AppSearchPage>
    with BuildSafeState<AppSearchPage> {
  final TextEditingController _search = TextEditingController();
  late final CatalogSearchSession _session;
  (String?, bool)? _playback;
  final SearchHistoryStore _historyStore = SearchHistoryStore();
  List<String> _history = const <String>[];

  @override
  void initState() {
    super.initState();
    _session = CatalogSearchSession(widget.state)..addListener(_searchChanged);
    widget.state.addListener(_stateChanged);
    unawaited(_loadHistory());
  }

  void _stateChanged() {
    if (!mounted) return;
    final state = widget.state;
    final playback = (state.current?.id, state.playing);
    if (_playback != playback) {
      _playback = playback;
      setState(() {});
    }
  }

  void _searchChanged() => setState(() {});

  @override
  void didUpdateWidget(covariant AppSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_stateChanged);
      widget.state.addListener(_stateChanged);
    }
    _session.updateState(widget.state);
  }

  @override
  void dispose() {
    widget.state.removeListener(_stateChanged);
    _session.dispose();
    _search.dispose();
    super.dispose();
  }

  void _submit(String value) {
    _session.submit(value);
    unawaited(_remember(value));
  }

  /// Reads the recently searched queries the empty page offers as chips.
  Future<void> _loadHistory() async {
    final List<String> history = await _historyStore.load();
    if (!mounted) return;
    setState(() {
      _history = history;
    });
  }

  /// Saves [query] once a search is actually committed — submitted, or opened
  /// from one of its results — never on every keystroke.
  Future<void> _remember(String query) async {
    final String trimmed = query.trim();
    if (trimmed.isEmpty) return;
    await _historyStore.record(trimmed);
    await _loadHistory();
  }

  /// Repeats a saved chip: fills the field, searches, and moves it up.
  void _useHistory(String query) {
    _search.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    _submit(query);
  }

  /// Forgets the saved queries after the trailing action is tapped.
  Future<void> _clearHistory() async {
    await _historyStore.clear();
    if (!mounted) return;
    setState(() {
      _history = const <String>[];
    });
  }

  void _clear() {
    _search.clear();
    _session.submit('');
  }

  /// Whether the field takes focus as the page opens.
  ///
  /// A phone or tablet answers a focused text field by raising its on-screen
  /// keyboard, which covers the results the listener came to look at before
  /// they have typed anything. Desktops keep the focus: with a physical
  /// keyboard in front of it, arriving in a ready-to-type field is a comfort
  /// rather than an interruption. The platform is read from the theme so a
  /// layout that forces a desktop or mobile shape keeps the matching input.
  bool get _autoFocusField {
    final TargetPlatform platform = Theme.of(context).platform;
    return platform != TargetPlatform.android && platform != TargetPlatform.iOS;
  }

  @override
  Widget build(BuildContext context) {
    final double inset = pageInset(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1180),
        child: widget.topInset == 0
            ? _pageContent(inset)
            : NestedScrollView(
                // Collapse only the empty toolbar space; keep the search
                // controls available while the result list keeps scrolling.
                headerSliverBuilder: (context, innerBoxIsScrolled) => <Widget>[
                  SliverToBoxAdapter(child: SizedBox(height: widget.topInset)),
                ],
                body: _pageContent(inset),
              ),
      ),
    );
  }

  Widget _pageContent(double inset) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Padding(
        padding: EdgeInsets.fromLTRB(inset, 14, inset, 12),
        child: AppleSearchField(
          hintText: _session.isLocal ? '搜索本地音乐' : null,
          controller: _search,
          autofocus: _autoFocusField,
          onChanged: _session.draftChanged,
          onSubmitted: _submit,
          onClear: _clear,
        ),
      ),
      if (_session.sources.length > 1)
        Padding(
          padding: EdgeInsets.fromLTRB(inset, 0, inset, 10),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: SearchSourcePicker(session: _session),
          ),
        ),
      Expanded(child: _body(inset)),
    ],
  );

  Widget _body(double inset) {
    final double bottomInset = MediaQuery.paddingOf(context).bottom;
    if (_session.sources.isEmpty) {
      return const AppNotice(
        message: '暂无可用的搜索源。',
        icon: Icons.search_off_rounded,
      );
    }
    if (_session.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_session.error != null) {
      return AppNotice(
        message: _session.error!,
        icon: Icons.search_off_rounded,
        action: SpringFilledButton(
          onPressed: () => _session.submit(_session.query),
          child: const TrText('重试'),
        ),
      );
    }
    final SearchResults? results = _session.results;
    if (_session.query.isEmpty) {
      return AppNotice(
        message: _session.isLocal ? '搜索本地歌曲、歌手或专辑。' : '搜索歌曲、歌手或歌单。',
        icon: Icons.search_rounded,
        action: _history.isEmpty
            ? null
            : _SearchHistoryBlock(
                queries: _history,
                onSelected: _useHistory,
                onClear: () => unawaited(_clearHistory()),
              ),
      );
    }
    if (results == null || results.hits == 0) {
      return const AppNotice(message: '没有找到相关结果。', icon: Icons.search_rounded);
    }
    final indicatorAt = CurrentTrackIndicator.forList(
      widget.state,
      results.tracks,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (!_session.isLocal)
          Padding(
            padding: EdgeInsets.fromLTRB(inset, 0, inset, 10),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                for (final tab in SearchCategory.values)
                  _SearchTabButton(
                    label: tab.label,
                    active: _session.category == tab,
                    onTap: () => _session.selectCategory(tab),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ViewTransitionSwitcher(
            child: KeyedSubtree(
              key: ValueKey(_session.category),
              child: _session.category.count(results) == 0
                  ? const AppNotice(
                      message: '没有找到相关结果。',
                      icon: Icons.search_rounded,
                    )
                  : switch (_session.category) {
                      SearchCategory.songs => ListView.builder(
                        primary: widget.topInset > 0 ? true : null,
                        padding: EdgeInsets.fromLTRB(
                          inset,
                          0,
                          inset,
                          28 + bottomInset,
                        ),
                        itemCount: results.tracks.length,
                        itemBuilder: (BuildContext context, int i) {
                          final Track track = results.tracks[i];
                          return AppTrackRow(
                            track: track,
                            index: i,
                            currentIndicator: indicatorAt(i),
                            onTap: () {
                              unawaited(_remember(_session.query));
                              widget.state.playQueue(
                                results.tracks,
                                startIndex: i,
                              );
                            },
                            onMenuRequested: (Offset position) =>
                                showTrackActions(
                                  context,
                                  widget.state,
                                  track,
                                  position,
                                ),
                          );
                        },
                      ),
                      SearchCategory.albums => ListView.builder(
                        primary: widget.topInset > 0 ? true : null,
                        padding: EdgeInsets.fromLTRB(
                          inset,
                          0,
                          inset,
                          28 + bottomInset,
                        ),
                        itemCount: results.albums.length,
                        itemBuilder: (BuildContext context, int i) {
                          final Album album = results.albums[i];
                          return AppleListTile(
                            title: album.title,
                            subtitle: album.artist,
                            minHeight: 56,
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            leading: AppCover(
                              url: album.coverUrl,
                              size: 44,
                              radius: 6,
                            ),
                            onTap: () {
                              unawaited(_remember(_session.query));
                              unawaited(
                                openAlbumDetails(context, widget.state, album),
                              );
                            },
                          );
                        },
                      ),
                      SearchCategory.artists => ListView.builder(
                        primary: widget.topInset > 0 ? true : null,
                        padding: EdgeInsets.fromLTRB(
                          inset,
                          0,
                          inset,
                          28 + bottomInset,
                        ),
                        itemCount: results.artists.length,
                        itemBuilder: (BuildContext context, int i) {
                          final ArtistRef artist = results.artists[i];
                          return AppleListTile(
                            title: artist.name,
                            subtitle: context.tr('歌手'),
                            minHeight: 56,
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            leading: ClipOval(
                              child: AppCover(
                                url: artist.coverUrl,
                                size: 44,
                                radius: 22,
                              ),
                            ),
                            onTap: () {
                              unawaited(_remember(_session.query));
                              artistDetailRequest.value = artist;
                            },
                          );
                        },
                      ),
                      SearchCategory.playlists => LayoutBuilder(
                        builder: (BuildContext context, BoxConstraints box) {
                          final AppPlaylistGridLayout grid =
                              AppPlaylistGridLayout(
                                (box.maxWidth - inset * 2).clamp(
                                  0,
                                  double.infinity,
                                ),
                              );
                          return CustomScrollView(
                            primary: widget.topInset > 0 ? true : null,
                            slivers: <Widget>[
                              SliverPadding(
                                padding: EdgeInsets.fromLTRB(
                                  inset,
                                  0,
                                  inset,
                                  28 + bottomInset,
                                ),
                                sliver: AppPlaylistRowsSliver(
                                  playlists: results.playlists,
                                  layout: grid,
                                  onOpen: (Playlist playlist) {
                                    unawaited(_remember(_session.query));
                                    widget.onOpenPlaylist(playlist);
                                  },
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    },
            ),
          ),
        ),
      ],
    );
  }
}

enum SearchCategory {
  songs('歌曲'),
  albums('专辑'),
  artists('歌手'),
  playlists('歌单'); // i18n:key

  const SearchCategory(this.label);
  final String label;

  int count(SearchResults results) => switch (this) {
    SearchCategory.songs => results.tracks.length,
    SearchCategory.albums => results.albums.length,
    SearchCategory.artists => results.artists.length,
    SearchCategory.playlists => results.playlists.length,
  };
}

/// One search surface owns its selection, committed query and pending request.
class CatalogSearchSession extends ChangeNotifier {
  CatalogSearchSession(this._state) {
    _refreshSources();
    _state.addListener(_refreshSources);
  }

  AppState _state;
  List<MusicGateway> _sources = const [];
  List<MusicGateway> get sources => _sources;
  MusicGateway? _defaultSource;
  MusicGateway? _source;
  String? _selectedKey;
  String? _namespace;
  bool _isLocal = false;
  bool get isLocal => _isLocal;
  int _request = 0;
  String _query = '';
  String get query => _query;
  bool _loading = false;
  bool get loading => _loading;
  String? _error;
  String? get error => _error;
  SearchResults? _results;
  SearchResults? get results => _results;
  SearchCategory _category = SearchCategory.songs;
  SearchCategory get category => _category;

  void updateState(AppState state) {
    if (identical(state, _state)) return;
    _state.removeListener(_refreshSources);
    _state = state..addListener(_refreshSources);
    _selectedKey = null;
    _refreshSources(force: true);
  }

  void selectSource(String? key) {
    if (key == _selectedKey) return;
    // A menu selection can arrive after its gateway was disabled.
    if (key != null &&
        !_state.searchSources.any((g) => GatewayRegistry.keyOf(g) == key)) {
      _refreshSources();
      return;
    }
    _selectedKey = key;
    _refreshSources(selectionChanged: true);
  }

  void _refreshSources({bool force = false, bool selectionChanged = false}) {
    final options = _state.searchSources;
    final active = _state.catalog.connections.active;
    final following = options.contains(active) ? active : options.firstOrNull;
    final pinned = _selectedKey == null
        ? null
        : options
              .where((g) => GatewayRegistry.keyOf(g) == _selectedKey)
              .firstOrNull;
    if (pinned == null) _selectedKey = null;
    final next = pinned ?? following;
    final isActive = next != null && identical(next, active);
    final namespace = isActive ? _state.activeContentKey : next?.cacheNamespace;
    final local = isActive ? _state.isLocalPlayback : next is LocalMusicGateway;
    final menuChanged = selectionChanged ||
        !identical(_defaultSource, following) ||
        !listEquals(_sources, options);
    _defaultSource = following;
    _sources = options;
    if (force ||
        !identical(_source, next) ||
        _namespace != namespace ||
        _isLocal != local) {
      _source = next;
      _namespace = namespace;
      _isLocal = local;
      if (local) _category = SearchCategory.songs;
      unawaited(_run());
    } else if (menuChanged) {
      notifyListeners();
    }
  }

  void draftChanged(String text) {
    if (text.trim().isEmpty && _query.isNotEmpty) submit('');
  }

  void submit(String text) {
    final value = text.trim();
    if (_loading && _query == value) return;
    _query = value;
    unawaited(_run());
  }

  void selectCategory(SearchCategory value) {
    if (_category == value) return;
    _category = value;
    notifyListeners();
  }

  Future<void> _run() async {
    final request = ++_request;
    final source = _source;
    _results = null;
    _error = null;
    _loading = source != null && _query.isNotEmpty;
    notifyListeners();
    if (request != _request || !_loading || source == null) return;

    SearchResults? response;
    try {
      response = await _state.searchOn(source, _query);
    } catch (_) {
      // Only publish the error if the same gateway and account still own it.
    }
    if (request != _request) return;
    // Plugin and login changes may have reached the registry before the
    // corresponding AppState notification has been delivered.
    _refreshSources();
    if (request != _request) return;
    _loading = false;
    final results = _results = response;
    if (results == null) {
      _error = _isLocal
          ? '本地音乐库暂时无法读取，请重试。' // i18n:key
          : '搜索失败，请检查网络后重试。'; // i18n:key
    } else if (!_isLocal && _category.count(results) == 0) {
      _category = SearchCategory.values.firstWhere(
        (kind) => kind.count(results) > 0,
        orElse: () => SearchCategory.songs,
      );
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _request++;
    _state.removeListener(_refreshSources);
    super.dispose();
  }
}

class SearchSourcePicker extends StatelessWidget {
  const SearchSourcePicker({super.key, required this.session, this.onChanged});

  final CatalogSearchSession session;
  final ValueChanged<String?>? onChanged;

  @override
  Widget build(BuildContext context) {
    final options = session.sources;
    String label(MusicGateway source) {
      if (source is LocalMusicGateway) return context.tr('本地音乐');
      final name = source.provider.name;
      final sameName = options.where((g) => g.provider.name == name);
      if (sameName.length == 1) return name;
      final connection = source.connectionId;
      return sameName.where((g) => g.connectionId == connection).length == 1
          ? '$name · $connection'
          : '$name · ${source.provider.id} / $connection';
    }

    final following = session._defaultSource;
    if (options.length < 2 || following == null) return const SizedBox.shrink();
    final followLabel = context.tr('跟随当前源');
    return Tooltip(
      message: context.tr('搜索源'),
      child: SettingsChoice<String>(
        value: session._selectedKey,
        items: [
          DropdownMenuItem(
            value: null,
            child: Text(
              '$followLabel · ${label(following)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          for (final source in options)
            DropdownMenuItem(
              value: GatewayRegistry.keyOf(source),
              child: Text(
                label(source),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: onChanged ?? session.selectSource,
      ),
    );
  }
}

class _SearchTabButton extends StatelessWidget {
  const _SearchTabButton({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return Semantics(
      selected: active,
      child: SpringTextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          backgroundColor: active ? apple.label.withValues(alpha: .1) : null,
          foregroundColor: active ? apple.label : apple.secondaryLabel,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          minimumSize: const Size(44, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(
              10 * AppleShape.scaleOf(context),
            ),
          ),
        ),
        child: Text(
          context.tr(label),
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: active ? apple.label : apple.secondaryLabel,
            fontWeight: active ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

/// The 「最近搜索」 chips offered by the empty search page.
///
/// One chip per recently committed query: tapping it repeats the search. The
/// trailing action forgets the whole list, so the block disappears with it.
class _SearchHistoryBlock extends StatelessWidget {
  const _SearchHistoryBlock({
    required this.queries,
    required this.onSelected,
    required this.onClear,
  });

  final List<String> queries;
  final ValueChanged<String> onSelected;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          AppSectionHeader(
            title: '最近搜索',
            trailing: SpringTextButton(
              onPressed: onClear,
              child: const TrText('清除'),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              for (final String query in queries)
                ActionChip(
                  avatar: Icon(
                    Icons.history_rounded,
                    size: 16,
                    color: apple.secondaryLabel,
                  ),
                  label: Text(
                    query,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: () => onSelected(query),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
