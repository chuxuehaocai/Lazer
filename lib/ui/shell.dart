import '../widgets/build_safe_state.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../data/models.dart';
import '../diagnostics/build_info.dart';
import '../l10n/app_localizations.dart';
import '../local/local_music_page.dart';
import '../network/network_browse_page.dart';
import '../network/network_sources_page.dart';
import '../network/podcast_pages.dart';
import '../plugins/plugin_market.dart';
import '../state/app_state.dart';
import '../state/build_safe_notifier.dart';
import '../state/song_comments_controller.dart';
import '../state/detail_requests.dart';
import '../state/ui_preferences.dart';
import '../theme/apple_design.dart';
import '../theme/adaptive_contrast.dart';
import '../theme/lazer_theme.dart';
import '../animation/motion_snapshot.dart';
import '../animation/apple_spring.dart';
import '../gateway/music_models.dart';
import '../widgets/music_provider_badge.dart';
import '../widgets/shared_browse_background.dart';
import '../tv/large_screen_chrome.dart';
import '../tv/large_screen_pages.dart';
import '../tv/large_screen_widgets.dart';
import '../tv/tv_mode.dart';
import '../updates/update_checker.dart';
import '../updates/update_dialog.dart';
import '../updates/plugin_update_dialog.dart';
import '../updates/release_version.dart';
import '../utils/artwork.dart';
import '../widgets/apple_ui.dart';
import '../widgets/artwork_image.dart';
import '../widgets/capsule_navigation_bar.dart';
import '../widgets/cover_transition.dart';
import '../widgets/interaction_feedback.dart';
import '../widgets/listen_together_dialog.dart';
import '../widgets/retained_content_switcher.dart';
import '../widgets/song_comments_view.dart';
import '../widgets/settings_detail.dart';
import '../widgets/window_chrome.dart';
import 'background.dart';
import 'login.dart';
import '../navigation/pull_down_to_close.dart';
import '../navigation/system_back_gesture.dart';
import '../player/now_playing_page.dart';
import '../player/player_page_motion.dart';
import 'pages.dart';
import '../ritsu/page.dart';
import 'player_bar.dart';
import 'widgets.dart';
import '../theme/shape_scale.dart';

/// The app shell, rebuilt around Apple's adaptive navigation model.
///
/// Desktop gets a translucent source-list sidebar and the full transport,
/// while phones get a compact toolbar and floating capsules
/// for navigation and playback. Both compositions share one content tree, one
/// search page and one set of playback controls, so switching layouts never
/// loses context.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.state,
    this.autoCheckUpdates = false,
    this.categorizedSettings = false,
  });

  final AppState state;

  /// Whether to look for a newer release shortly after startup.
  ///
  /// Only production enables this: widget tests pump the shell directly and
  /// must not spawn network work or a pending timer.
  final bool autoCheckUpdates;

  /// Production enables the category landing page. Direct embedders keep the
  /// overview surface for compatibility with existing settings integrations.
  final bool categorizedSettings;

  @override
  State<AppShell> createState() => _AppShellState();
}

enum _AppSection { home, search, library, likes, ritsu, settings }

const double _desktopToolbarHeight = 50;

/// Side of the round back button the desktop content pane draws.
const double _desktopToolbarButtonSize = 34;

class _BrowseLocation {
  const _BrowseLocation({
    required this.key,
    required this.section,
    this.playlist,
    this.album,
    this.artist,
    this.chart,
    this.artistSongs = false,
    this.artistReleases,
    this.savedAlbums = false,
    this.comments = false,
    this.localMusic = false,
  });

  final String key;
  final _AppSection section;
  final Playlist? playlist;
  final Album? album;
  final ArtistRef? artist;
  final MusicChart? chart;
  final bool artistSongs;
  final AlbumReleaseGroup? artistReleases;
  final bool savedAlbums;
  final bool comments;
  final bool localMusic;
}

class _AppShellState extends State<AppShell>
    with TickerProviderStateMixin, BuildSafeState<AppShell> {
  static const MethodChannel _tvExitChannel = MethodChannel(
    'dev.naominet.lazer/app_lifecycle',
  );
  DateTime? _lastTvRootBack;
  _AppSection _section = _AppSection.home;
  final List<_BrowseLocation> _browseHistory = <_BrowseLocation>[];
  final ValueNotifier<double?> _backProgress = BuildSafeValueNotifier(null);
  String? _backTarget;
  String? _backSource;
  bool _backPlayer = false;
  bool _backCommitted = false;
  Playlist? _playlist;

  /// Set when the open detail is an album; the playlist pipeline renders it.
  Album? _album;
  ArtistRef? _artist;
  MusicChart? _chart;
  bool _localMusic = false;
  bool _savedAlbums = false;
  // 网络源 lives in the content pane like 收藏的专辑, with its own drill-down
  // state instead of full-screen routes.
  bool _networkSources = false;
  String? _networkSourceId;
  String? _networkSourcePath;
  String? _networkPodcastId;
  bool _artistSongs = false;
  AlbumReleaseGroup? _artistReleases;
  bool _comments = false;
  SongCommentsController? _commentsController;
  late final AnimationController _nowPlayingMotion;
  late final Animation<Offset> _nowPlayingSlide;
  bool _nowPlayingOpen = false;

  /// Whether the player's entrance has finished. A notifier rather than a field
  /// so the album flow can follow it on its own: flipping a plain field would
  /// rebuild the whole player on the frame the entrance lands.
  final ValueNotifier<bool> _playerSettled = BuildSafeValueNotifier<bool>(true);
  bool get _nowPlayingSettled => _playerSettled.value;

  /// Hands the window chrome back as soon as a dismissal is committed,
  /// while retaining the player page for its remaining exit animation.
  final ValueNotifier<bool> _playerChromeActive = BuildSafeValueNotifier(false);

  /// The player page widget, built once per opening and handed to the tree
  /// unchanged. Rebuilding the shell — a playback report, the entrance
  /// settling — must not rebuild the player's subtree: it is the most
  /// expensive tree in the app and it already follows [state] through its own
  /// listeners, so a new widget instance here is pure cost on the frame the
  /// open animation is trying to run.
  Widget? _playerPage;

  /// Hosts the player's pull-down gesture on the same motion that opens it, so
  /// the page follows the finger and settles from wherever it was left.
  late _PlayerPull _playerPull = _PlayerPull(this);

  /// Drives the shell's own rebuilds. Playback reports ten times a second;
  /// rebuilding the whole page for every tick while a switch is animating is
  /// what turns a 420 ms cross-fade into a stutter, so [state] is filtered
  /// through [_onAppStateChanged] instead of listened to directly.
  final _ShellRepaint _repaint = _ShellRepaint();
  bool _stateReportScheduled = false;

  /// The switcher's actual spring lifetime controls ambient work, including
  /// its settling tail and any changes of direction.
  bool _contentSwitching = false;
  String? _shownContentKey;
  // Reparent the same content host when the responsive chrome changes shape.
  // Search input, scroll position and detail history survive window resizing.
  final GlobalKey _contentHostKey = GlobalKey(debugLabel: 'browse-content');

  /// The browse tree is fully covered while the player is up. Caching it
  /// keeps playback notifications (track changes, lyric loads, download
  /// progress) from rebuilding the shelf/mosaic page underneath during the
  /// player's own animations. The cache is refreshed as soon as the player
  /// starts closing so the revealed page is current.
  ///
  /// Everything that decides the tree's shape is stored alongside it. A
  /// window resize while the player is open keeps the same widget instance
  /// but lays it out at the new width, so a cached desktop tree would overflow
  /// a phone-sized window; comparing these flags rebuilds it in time.
  Widget? _coveredShell;
  bool _coveredShellStale = false;
  Brightness? _coveredShellBrightness;
  Color? _coveredShellAccent;
  bool? _coveredShellCompact;
  bool? _coveredShellTablet;
  bool? _coveredShellBackdrop;
  bool? _coveredShellLargeScreen;

  AppState get state => widget.state;

  bool _isLargeScreen(BuildContext context) =>
      largeScreenModeOf(context) || state.layoutStyle == AppLayoutStyle.tv;
  late String _connectionKey = state.activeContentKey;

  @override
  void initState() {
    super.initState();
    _nowPlayingMotion = AnimationController.unbounded(
      vsync: this,
      duration: PlayerPageMotion.spring.duration,
      reverseDuration: PlayerPageMotion.spring.duration,
      animationBehavior: AnimationBehavior.preserve,
    )..addStatusListener(_onNowPlayingStatus);
    // An unbounded controller has no implicit closed endpoint. Keep the idle
    // browse page live until the player actually starts moving.
    _nowPlayingMotion.animateBack(0, duration: Duration.zero);
    state.addListener(_onAppStateChanged);
    _backProgress.addListener(_onBackProgress);
    // The first frame is not a switch: only a change from here on is one.
    _shownContentKey = _contentKey;
    // Linear on purpose: the pull writes straight into the controller value,
    // so the page must track the finger one to one. The easing of the open and
    // close transitions belongs to those animations instead.
    _nowPlayingSlide = Tween<Offset>(
      begin: const Offset(0, 1),
      end: Offset.zero,
    ).animate(_nowPlayingMotion);
    albumDetailRequest.addListener(_onAlbumRequest);
    artistDetailRequest.addListener(_onArtistRequest);
    TvOverlayStack.instance.addListener(_onTvOverlayChanged);
    _announceHifiFallback();
    if (widget.autoCheckUpdates) {
      _updateTimer = Timer(
        const Duration(seconds: 4),
        () => unawaited(_checkForUpdates()),
      );
    }
  }

  Timer? _updateTimer;
  AppRelease? _pendingUpdate;
  List<MarketPlugin>? _pendingPluginUpdates;
  bool _clientUpdateCheckRunning = false;
  bool _pluginUpdateCheckRunning = false;
  bool _pluginUpdatesCheckedThisLaunch = false;

  /// Says once why this launch is not on the native HiFi path.
  ///
  /// The decision has always carried a notice; until now only the diagnostics
  /// log saw it, so a fallback was indistinguishable from a HiFi session for a
  /// listener who never opened the engine settings.
  ///
  /// 用户自己在设置里挑了系统音频引擎时不提示：那条「已选择系统音频引擎，
  /// 当前非 HiFi 路径」只是复述他刚做过的选择，弹出来只会挡住播放条。
  /// 真正的故障（原生引擎起不来、运行中断开）仍然提示。
  void _announceHifiFallback() {
    if (state.hifiFallbackIsUserChoice) return;
    final String? notice = state.hifiPathNotice;
    if (notice == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 8),
          content: Text(context.tr(notice)),
        ),
      );
    });
  }

  void _scheduleUpdateCheck(Duration delay) {
    _updateTimer?.cancel();
    if (!mounted || !widget.autoCheckUpdates) return;
    _updateTimer = Timer(delay, () => unawaited(_checkForUpdates()));
  }

  bool _canPresentStartupPrompt() {
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return (route == null || route.isCurrent) &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed);
  }

  /// Checks both the client and installed plugins once per launch.
  ///
  /// The client result is shown first, then plugin updates are processed one at
  /// a time. An unavailable network keeps the client check due so it can retry
  /// in this session; a completed check is never repeated until the next
  /// process launch.
  Future<void> _checkForUpdates() async {
    if (_clientUpdateCheckRunning || !mounted) return;
    _clientUpdateCheckRunning = true;
    var retryClientCheck = false;
    var checkPlugins = false;
    try {
      final AppRelease? release =
          _pendingUpdate ?? await state.checkForUpdates();
      if (!mounted) return;
      retryClientCheck =
          release == null &&
          state.updateError != null &&
          _pendingUpdate == null;
      if (release != null) {
        // A manual check can skip this release while an automatic prompt is
        // waiting behind another route. Apply that decision to the result.
        if (state.skippedUpdateVersion == release.version.normalized) {
          _pendingUpdate = null;
        } else {
          _pendingUpdate = release;
        }
      }
      if (_pendingUpdate != null) {
        // Retain the result while another dialog is visible instead of marking
        // the launch complete and silently dropping the update prompt.
        if (!_canPresentStartupPrompt()) {
          _scheduleUpdateCheck(const Duration(seconds: 5));
          return;
        }
        final AppRelease pending = _pendingUpdate!;
        _pendingUpdate = null;
        await showUpdateDialog(context, state, pending);
        if (!mounted) return;
      }

      checkPlugins = true;
      if (retryClientCheck) {
        _scheduleUpdateCheck(const Duration(minutes: 5));
      }
    } finally {
      _clientUpdateCheckRunning = false;
    }
    if (!mounted || !checkPlugins) return;

    // GitHub and the plugin source can fail independently. The client retry
    // timer is already armed, so the asynchronous plugin check cannot suppress
    // it during a long market request.
    await _checkForPluginUpdates();
    // A plugin dialog may have consumed the launch while the client retry was
    // due. Restore it now that the modal has closed. A deferred plugin prompt
    // has already scheduled a shorter retry, so leave that timer alone.
    if (retryClientCheck && mounted && _pluginUpdatesCheckedThisLaunch) {
      _scheduleUpdateCheck(const Duration(minutes: 5));
    }
  }

  Future<void> _checkForPluginUpdates() async {
    if (_pluginUpdatesCheckedThisLaunch ||
        _pluginUpdateCheckRunning ||
        !mounted) {
      return;
    }
    _pluginUpdateCheckRunning = true;
    try {
      await _runPluginUpdateCheck();
    } finally {
      _pluginUpdateCheckRunning = false;
    }
  }

  Future<void> _runPluginUpdateCheck() async {
    await state.pluginManager.restore();
    if (!mounted) return;
    // Avoid a market request for users who have no plugins installed.
    if (state.pluginManager.plugins.isEmpty) {
      _pluginUpdatesCheckedThisLaunch = true;
      return;
    }

    final PluginMarket market = state.pluginMarket;
    await market.restore();
    if (!mounted) return;
    final List<MarketPlugin> updates =
        _pendingPluginUpdates ?? _availablePluginUpdates(market);
    _pendingPluginUpdates = updates;
    if (updates.isEmpty) {
      _pluginUpdatesCheckedThisLaunch = true;
      return;
    }
    if (!_canPresentStartupPrompt()) {
      _scheduleUpdateCheck(const Duration(seconds: 5));
      return;
    }

    while (mounted && _pendingPluginUpdates!.isNotEmpty) {
      final MarketPlugin plugin = _pendingPluginUpdates!.first;
      final installed = state.pluginManager.plugins
          .where((entry) => entry.manifest.id == plugin.id)
          .firstOrNull;
      if (installed == null ||
          market.isUpdateSkipped(plugin) ||
          !_isPluginUpdate(plugin, installed.manifest.version)) {
        _pendingPluginUpdates!.removeAt(0);
        continue;
      }
      if (!_canPresentStartupPrompt()) {
        _scheduleUpdateCheck(const Duration(seconds: 5));
        return;
      }
      _pendingPluginUpdates!.removeAt(0);
      final PluginUpdateResult result = await showPluginUpdateDialog(
        context,
        market: market,
        plugin: plugin,
        installedVersion: installed.manifest.version,
      );
      if (result == PluginUpdateResult.later) {
        _pendingPluginUpdates!.clear();
        break;
      }
    }
    _pendingPluginUpdates = null;
    _pluginUpdatesCheckedThisLaunch = true;
  }

  List<MarketPlugin> _availablePluginUpdates(PluginMarket market) {
    final installedVersions = <String, String>{
      for (final plugin in state.pluginManager.plugins)
        plugin.manifest.id: plugin.manifest.version,
    };
    final platform = defaultTargetPlatform.name.toLowerCase();
    final updates = <MarketPlugin>[
      for (final plugin in market.plugins)
        if (installedVersions[plugin.id] case final installed?)
          if (!market.isUpdateSkipped(plugin) &&
              _isPluginUpdate(plugin, installed) &&
              plugin.incompatibility(platform, BuildInfo.version) == null)
            plugin,
    ]..sort((left, right) => left.id.compareTo(right.id));
    return updates;
  }

  bool _isPluginUpdate(MarketPlugin plugin, String installedVersion) {
    final latest = ReleaseVersion.parse(plugin.version);
    final installed = ReleaseVersion.parse(installedVersion);
    return latest != null && installed != null && latest > installed;
  }

  bool _overlayRefreshScheduled = false;

  /// The queue and volume cards live in the overlay rather than in this route,
  /// so Back must consult their registry before its own navigation.
  void _onTvOverlayChanged() {
    if (!mounted || _overlayRefreshScheduled) return;
    _overlayRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _overlayRefreshScheduled = false;
      if (mounted) setState(() {});
    });
  }

  /// Playback, downloads and lyrics all report through [state]. Only the
  /// chrome is rebuilt per report; while a page switch is animating the report
  /// is held back and folded into the rebuild that ends the switch.
  void _onAppStateChanged() {
    if (!mounted) return;
    if (!state.ritsuEnabled) {
      _browseHistory.removeWhere((location) => location.section == _AppSection.ritsu);
      if (_section == _AppSection.ritsu) _section = _AppSection.home;
    }
    if (_comments && !state.supportsCurrentMusic(MusicCapability.comments)) {
      _comments = false;
    }
    if (_connectionKey != state.activeContentKey) {
      _browseHistory.clear();
      cancelCoverTransitions();
      _connectionKey = state.activeContentKey;
      if (state.isLocalPlayback && _section == _AppSection.likes) {
        _section = _AppSection.home;
      }
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _comments = false;
      _artistSongs = false;
      _artistReleases = null;
      // These two are detail pages too. Leaving them open kept the previous
      // provider's saved albums / local files on screen while the content key
      // and every new request already pointed at the new provider.
      _localMusic = false;
      _savedAlbums = false;
      _coveredShell = null;
    }
    if (_contentSwitching && !_nowPlayingOpen) return;
    // Progress ticks use AppState.ticks; structural reports must all reach the
    // page, including changes whose list lengths or track IDs stay the same.
    // A page can report from its own initState, i.e. while the tree is being
    // built; marking the shell dirty there throws. Take that report on the
    // frame that is already running instead.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_stateReportScheduled) return;
      _stateReportScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _stateReportScheduled = false;
        if (mounted) _repaint.ping();
      });
      return;
    }
    _repaint.ping();
  }

  void _onContentTransitionChanged(bool switching) {
    if (!mounted) return;
    state.browseTransitionChanged(switching);
    if (_contentSwitching == switching) return;
    _contentSwitching = switching;
    // The switcher reports a retarget from didUpdateWidget as well as its
    // completion from the ticker. Read the latest state after either event.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _repaint.ping();
      });
    } else {
      _repaint.ping();
    }
  }

  void _onNowPlayingStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed && !_nowPlayingSettled) {
      _playerSettled.value = true;
    } else if (status == AnimationStatus.dismissed && _nowPlayingOpen) {
      // The next opening builds a fresh page with fresh state.
      _playerPull.retire();
      _playerChromeActive.value = false;
      setState(() {
        _nowPlayingOpen = false;
        _playerPage = null;
      });
    }
  }

  /// The player's overlay wrappers, rebuilt when the entrance lands. The page
  /// arrives as a prebuilt child so it is not part of that rebuild.
  Widget _playerOverlay(BuildContext context, bool settled, Widget? page) =>
      Semantics(
        key: const ValueKey<String>('now-playing-semantics'),
        container: true,
        child: ExcludeSemantics(
          excluding: !settled,
          child: MotionSnapshot(
            animation: _nowPlayingMotion,
            snapshotForward: false,
            // Focus starts on the first control of the player so a remote can
            // operate it at once.
            child: TvFocusRegion(focusToken: settled, child: page!),
          ),
        ),
      );

  /// One page instance per opening, reused across shell rebuilds.
  Widget _playerPageWidget() => _playerPage ??= NowPlayingPage(
    state: state,
    onClose: _closeNowPlaying,
    entranceSettled: _playerSettled,
    presentationActive: _playerChromeActive,
    pullDown: _playerPull,
  );

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      _browseHistory.clear();
      cancelCoverTransitions();
      // A shell can be reused by widget-test variants and by an app-level
      // account/source replacement. Do not carry a retained settings detail
      // or browse destination into the new state instance.
      _section = _AppSection.home;
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
      _playerPull.retire();
      _nowPlayingOpen = false;
      _playerChromeActive.value = false;
      _nowPlayingMotion.animateBack(0, duration: Duration.zero);
      oldWidget.state.removeListener(_onAppStateChanged);
      widget.state.addListener(_onAppStateChanged);
      _playerPage = null;
    }
  }

  @override
  void dispose() {
    _playerPull.retire();
    cancelCoverTransitions();
    _updateTimer?.cancel();
    state.removeListener(_onAppStateChanged);
    _playerSettled.dispose();
    _playerChromeActive.dispose();
    _backProgress.dispose();
    _repaint.dispose();
    _nowPlayingMotion
      ..removeStatusListener(_onNowPlayingStatus)
      ..dispose();
    _commentsController?.dispose();
    albumDetailRequest.removeListener(_onAlbumRequest);
    artistDetailRequest.removeListener(_onArtistRequest);
    TvOverlayStack.instance.removeListener(_onTvOverlayChanged);
    super.dispose();
  }

  void _select(_AppSection section) {
    _browseHistory.clear();
    cancelCoverTransitions();
    // Navigation chrome can remain tappable while the player is entering or
    // while a desktop player panel is sliding away. Selecting a destination
    // must close that overlay first, otherwise the new home page is built
    // underneath it and the next tap appears to return to playback.
    if (_nowPlayingOpen) _closeNowPlaying();
    setState(() {
      _section = section;
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
    });
  }

  void _openPlaylist(Playlist playlist) {
    if (_playlist?.id == playlist.id && _album == null && !_comments) return;
    _rememberBrowseLocation();
    setState(() {
      _playlist = playlist;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
    });
  }

  /// 音乐库 → 本地音乐. It keeps the library section selected so the rail still
  /// reads as the current place, while the content pane swaps to the page.
  void _openLocalMusic() {
    _rememberBrowseLocation();
    cancelCoverTransitions();
    setState(() {
      _section = _AppSection.library;
      _localMusic = true;
      _savedAlbums = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
    });
  }

  /// 音乐库 → 收藏的专辑. Same shape as 本地音乐: the library stays the current
  /// section and the content pane becomes the album page.
  void _openSavedAlbums() {
    // Remember the library page instead of discarding it. The back gesture
    // needs it as a preview destination, and the switcher only keeps pages
    // that the retention set names: with an empty history the shelf was
    // evicted on entry, so the swipe painted nothing under the album page and
    // the commit rebuilt the library from scratch — the scroll offset was
    // gone and the area the page had never repainted read as a dark mask over
    // the lower half of the screen.
    _rememberBrowseLocation();
    cancelCoverTransitions();
    setState(() {
      _section = _AppSection.library;
      _savedAlbums = true;
      _localMusic = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
    });
  }

  /// 音乐库 → 网络源. Same shape as 收藏的专辑: the library stays the current
  /// section and the content pane becomes the hub; drills stay inside it.
  void _openNetworkSources() {
    // Same reason as 收藏的专辑: keep the library as the page a back gesture
    // returns to, so the preview has a live destination to reveal.
    _rememberBrowseLocation();
    cancelCoverTransitions();
    setState(() {
      _section = _AppSection.library;
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
      _networkSources = true;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
    });
  }

  void _openNetworkSource(String sourceId, String? path) {
    setState(() {
      _networkSourceId = sourceId;
      _networkSourcePath = path;
      _networkPodcastId = null;
    });
  }

  void _openNetworkPodcast(String podcastId) {
    setState(() {
      _networkPodcastId = podcastId;
      _networkSourceId = null;
      _networkSourcePath = null;
    });
  }

  /// An album row anywhere in the app asks for the right-hand slot. The album
  /// rides the playlist pipeline, so there is one list implementation.
  void _onAlbumRequest() {
    final Album? album = albumDetailRequest.value;
    if (album == null) return;
    albumDetailRequest.value = null;
    if (!mounted) return;
    _openAlbum(album);
  }

  /// Opens [album] in the content pane.
  ///
  /// The playlist pipeline renders albums as well (they share a cover, title
  /// and track list), so an album is a playlist with its own metadata rather
  /// than a second page type.
  void _openAlbum(Album album) {
    if (_album?.id == album.id && !_comments) return;
    _rememberBrowseLocation();
    _closeNowPlaying();
    setState(() {
      _album = album;
      _artist = null;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _localMusic = false;
      _savedAlbums = false;
      _playlist = Playlist(
        id: album.id,
        name: album.title,
        trackIds: const <String>[],
        coverSeed: album.coverSeed,
        coverUrl: album.coverUrl,
        trackCount: album.trackCount ?? 0,
      );
      _comments = false;
    });
  }

  void _onArtistRequest() {
    final ArtistRef? artist = artistDetailRequest.value;
    if (artist == null) return;
    artistDetailRequest.value = null;
    if (!mounted) return;
    _closeNowPlaying();
    _rememberBrowseLocation();
    setState(() {
      _artist = artist;
      _chart = null;
      _artistSongs = false;
      _artistReleases = null;
      _playlist = null;
      _album = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
    });
  }

  void _openArtistSongs() {
    _rememberBrowseLocation();
    setState(() => _artistSongs = true);
  }

  void _openChart(MusicChart chart) {
    if (_chart?.id == chart.id && !_comments) return;
    _rememberBrowseLocation();
    setState(() {
      _chart = chart;
      _playlist = null;
      _album = null;
      _artist = null;
      _artistSongs = false;
      _artistReleases = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
    });
  }

  void _openArtistReleases(AlbumReleaseGroup group) {
    _rememberBrowseLocation();
    setState(() => _artistReleases = group);
  }

  void _rememberBrowseLocation() {
    // Keep the actual return chain, never every page that has been visited.
    // A bound also prevents artist/album links forming an unlimited cycle.
    _browseHistory.add(
      _BrowseLocation(
        key: _contentKey,
        section: _section,
        playlist: _playlist,
        album: _album,
        artist: _artist,
        chart: _chart,
        artistSongs: _artistSongs,
        artistReleases: _artistReleases,
        savedAlbums: _savedAlbums,
        comments: _comments,
        localMusic: _localMusic,
      ),
    );
    if (_browseHistory.length > 8) _browseHistory.removeAt(1);
  }

  void _backToRoot() {
    if (_networkPodcastId != null) {
      setState(() => _networkPodcastId = null);
      return;
    }
    if (_networkSourceId != null) {
      setState(() {
        _networkSourceId = null;
        _networkSourcePath = null;
      });
      return;
    }
    if (_browseHistory.isNotEmpty) {
      final identity = _chart != null
          ? 'chart:${_chart!.id}'
          : _playlist != null
          ? 'playlist:${_playlist!.id}'
          : null;
      if (identity != null) returnCoverTransition(identity);
      final previous = _browseHistory.removeLast();
      setState(() {
        _section = previous.section;
        _playlist = previous.playlist;
        _album = previous.album;
        _artist = previous.artist;
        _chart = previous.chart;
        _artistSongs = previous.artistSongs;
        _artistReleases = previous.artistReleases;
        _comments = previous.comments;
        _localMusic = previous.localMusic;
        _savedAlbums = previous.savedAlbums;
      });
      return;
    }
    setState(() {
      if (_artistSongs || _artistReleases != null) {
        _artistSongs = false;
        _artistReleases = null;
        return;
      }
      _playlist = null;
      _album = null;
      _artist = null;
      _chart = null;
      _comments = false;
      _localMusic = false;
      _savedAlbums = false;
      _networkSources = false;
      _networkSourceId = null;
      _networkSourcePath = null;
      _networkPodcastId = null;
    });
  }

  void _toggleComments() {
    if (!state.supportsCurrentMusic(MusicCapability.comments)) return;
    if (_comments) {
      _backToRoot();
      return;
    }
    _rememberBrowseLocation();
    setState(() {
      _comments = !_comments;
      if (_comments) {
        _commentsController ??= SongCommentsController(
          state.catalog.connections,
        );
      }
    });
  }

  void _openNowPlaying() {
    if (_nowPlayingOpen &&
        _nowPlayingMotion.status != AnimationStatus.reverse) {
      return;
    }
    setState(() {
      if (_playerPull.retired) {
        _playerPull = _PlayerPull(this);
        _playerPage = null;
      }
      _nowPlayingOpen = true;
      _playerChromeActive.value = true;
      _playerSettled.value = false;
    });
    PlayerPageMotion.animate(
      _nowPlayingMotion,
      1,
      compact: useCompactLayout(
        state.uiMode,
        MediaQuery.sizeOf(context).width,
        layoutStyle: state.layoutStyle,
      ),
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  void _closeNowPlaying() {
    if (!_nowPlayingOpen) return;
    _playerPull.retire();
    _playerChromeActive.value = false;
    setState(() {
      _playerSettled.value = false;
      _coveredShellStale = true;
    });
    PlayerPageMotion.animate(
      _nowPlayingMotion,
      0,
      compact: useCompactLayout(
        state.uiMode,
        MediaQuery.sizeOf(context).width,
        layoutStyle: state.layoutStyle,
      ),
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  /// Settles a finger-driven pull. The player closes when it has been dragged
  /// far enough, or flung downward; otherwise it returns to the open position.
  void _settlePlayerPull(double velocity, {bool cancel = false}) {
    if (!_nowPlayingOpen) return;
    final double open = _nowPlayingMotion.value.clamp(0.0, 1.0);
    final double pulled = 1 - open;
    final bool dismiss = cancel
        ? false
        : velocity < -900
        ? false
        : (velocity > 900 && pulled > .02) || pulled >= .22;
    final normalizedVelocity = -velocity / MediaQuery.sizeOf(context).height;
    if (!dismiss) {
      PlayerPageMotion.animate(
        _nowPlayingMotion,
        1,
        compact: useCompactLayout(
          state.uiMode,
          MediaQuery.sizeOf(context).width,
          layoutStyle: state.layoutStyle,
        ),
        velocity: normalizedVelocity,
        releasedPull: true,
        reduceMotion: MediaQuery.disableAnimationsOf(context),
      );
      return;
    }
    _playerPull.retire();
    _playerChromeActive.value = false;
    unawaited(state.feedback());
    setState(() {
      _playerSettled.value = false;
      // Rebuild the browse tree once so the uncovered page is current.
      _coveredShellStale = true;
    });
    PlayerPageMotion.animate(
      _nowPlayingMotion,
      0,
      compact: useCompactLayout(
        state.uiMode,
        MediaQuery.sizeOf(context).width,
        layoutStyle: state.layoutStyle,
      ),
      velocity: normalizedVelocity,
      releasedPull: true,
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  bool get _hasOpenDetail =>
      _playlist != null ||
      _album != null ||
      _artist != null ||
      _chart != null ||
      _comments ||
      _localMusic ||
      _savedAlbums ||
      _networkSources;

  /// A remote's Back button is the only navigation affordance a television
  /// has. It closes the player, then detail pages, then returns to 发现; only
  /// at the browse root does it leave the app.
  void _handleBack() {
    if (TvOverlayStack.instance.closeTop()) return;
    if (_nowPlayingOpen) {
      _closeNowPlaying();
      return;
    }
    if (_hasOpenDetail) {
      _backToRoot();
      return;
    }
    if (_section != _AppSection.home) _select(_AppSection.home);
  }

  bool get _atTvExitRoot =>
      _isLargeScreen(context) &&
      !TvOverlayStack.instance.hasOpen &&
      !_nowPlayingOpen &&
      !_hasOpenDetail &&
      _section == _AppSection.home;

  void _handleTvRootBack() {
    final DateTime now = DateTime.now();
    final DateTime? previous = _lastTvRootBack;
    if (previous == null ||
        now.difference(previous) > const Duration(seconds: 2)) {
      _lastTvRootBack = now;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(context.tr('再按一次返回退出')),
            duration: const Duration(seconds: 2),
          ),
        );
      return;
    }
    _lastTvRootBack = null;
    if (state.tvExitAction == TvExitAction.background) {
      unawaited(
        _tvExitChannel.invokeMethod<void>('background').catchError((_) {}),
      );
      return;
    }
    // Stop Dart playback before removing the activity so the media service
    // cannot keep the old queue alive after a deliberate exit.
    state.stop();
    unawaited(_tvExitChannel.invokeMethod<void>('exit').catchError((_) {}));
  }

  bool _canStartSystemBack() =>
      mounted &&
      !(ModalRoute.of(context)?.willHandlePopInternally ?? false) &&
      (ModalRoute.of(context)?.isCurrent ?? false) &&
      !TvOverlayStack.instance.hasOpen &&
      !_isLargeScreen(context) &&
      (_nowPlayingOpen
          ? _nowPlayingSettled && _playerPull.canStart
          : !_contentSwitching &&
                (_hasOpenDetail || _section != _AppSection.home));

  void _startSystemBack() {
    _backSource = _contentKey;
    _backPlayer = _nowPlayingOpen;
    _backCommitted = false;
    if (_backPlayer) {
      _nowPlayingMotion.stop();
      _playerSettled.value = false;
      _coveredShellStale = true;
    }
    setState(() {
      _backTarget = _backPlayer ? null : _backDestinationKey();
    });
    state.browseTransitionChanged(true);
  }

  /// The page a committed Back will land on.
  ///
  /// The preview has to name the same page the commit builds. Assuming "home"
  /// when there is no history was wrong for a detail opened from the library:
  /// Back closes the detail but keeps the section, so the drag previewed one
  /// page and the release animated another.
  String _backDestinationKey() {
    if (_browseHistory.isNotEmpty) return _browseHistory.last.key;
    final String prefix = activePlatformContentKey;
    if (_artist != null && (_artistSongs || _artistReleases != null)) {
      return '$prefix:artist:${_artist!.key}:overview';
    }
    if (_hasOpenDetail) return _scopedContentKey('section:${_section.name}');
    return '$prefix:section:${_AppSection.home.name}';
  }

  void _onBackProgress() {
    final progress = _backProgress.value;
    if (_backPlayer &&
        progress != null &&
        !MediaQuery.disableAnimationsOf(context)) {
      _nowPlayingMotion.value = (1 - progress).clamp(.001, 1.0);
    }
    if (progress == null) {
      if (_backPlayer && !_backCommitted && _nowPlayingOpen) {
        _nowPlayingMotion.value = 1;
        _playerSettled.value = true;
      }
      // Keep the target until the committed content update has been built.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _backTarget = null);
      });
      state.browseTransitionChanged(false);
    }
  }

  void _commitSystemBack() {
    if (!(ModalRoute.of(context)?.isCurrent ?? false) ||
        TvOverlayStack.instance.hasOpen ||
        _contentKey != _backSource ||
        _nowPlayingOpen != _backPlayer) {
      _backCommitted = false;
      return;
    }
    _backCommitted = true;
    if (_backPlayer) {
      _playerPull.retire();
      _playerChromeActive.value = false;
      // The gesture already moved the player completely offscreen. Retire it
      // at that endpoint instead of starting another close spring at .001.
      _nowPlayingMotion.animateBack(0, duration: Duration.zero);
    } else {
      _handleBack();
    }
  }

  // -- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final bool sharedBackground = BrowseBackgroundScope.contains(context);
    final Brightness brightness = Theme.of(context).brightness;
    final Color? accent = state.accentSeed;
    final LazerThemeTokens ui =
        state.pluginTheme ??
        Theme.of(context).extension<LazerThemeTokens>() ??
        LazerThemeTokens.apple;
    return Theme(
      data:
          buildAppleTheme(
            brightness: brightness,
            compact:
                !_isLargeScreen(context) &&
                useCompactLayout(
                  state.uiMode,
                  MediaQuery.sizeOf(context).width,
                  layoutStyle: state.layoutStyle,
                ),
            seedAccent: accent,
            fonts: state.fontPreferences,
            ui: ui,
            cornerScale: AppleShape.resolve(
              followTheme: state.cornerFollowsTheme,
              customPx: state.cornerPx,
              theme: ui,
            ),
          ).copyWith(
            scaffoldBackgroundColor: sharedBackground
                ? Colors.transparent
                : null,
          ),
      child: AnimatedBuilder(
        animation: _repaint,
        builder: (BuildContext context, _) {
          // Stop ambient work in the first changed build; the switcher then
          // reports when its actual spring has finished settling.
          final String contentKey = _contentKey;
          if (_shownContentKey != contentKey) {
            _shownContentKey = contentKey;
            if (!(MediaQuery.maybeOf(context)?.disableAnimations ?? false)) {
              _contentSwitching = true;
            }
          }
          final AppleSemanticColors apple = AppleSemanticColors.of(context);
          final LazerThemeTokens ui = LazerThemeTokens.of(context);
          // skin: backgroundPlayMode —— 'off' 时整块专辑色流与遮罩都不参与构建，
          // 画布直接使用皮肤给的 background（纸面皮肤要的正是这一条）。
          final bool skinFlatBackground = ui.backgroundPlayMode == 'off';
          final Size window = MediaQuery.sizeOf(context);
          final bool largeScreen = _isLargeScreen(context);
          final bool compact = useCompactLayout(
            state.uiMode,
            window.width,
            layoutStyle: state.layoutStyle,
          );
          final bool tablet = useTabletLayout(
            state.uiMode,
            window.width,
            layoutStyle: state.layoutStyle,
          );
          final bool paintedBackdrop =
              !skinFlatBackground &&
              state.backgroundMode != AppBackgroundMode.off;
          // The "follow the song" palette still needs the artwork seed when
          // the backdrop is off, so the widget stays mounted to extract it.
          // A flat paper skin opts out of the seed too: nothing is tinted.
          final bool needsSeed =
              !skinFlatBackground &&
              state.paletteMode == AppPaletteMode.nowPlaying;
          // With no artwork behind it, pure black reads as a hole in the
          // window; the dark theme lifts that empty canvas to a deep warm
          // grey instead.
          final Color canvas =
              !skinFlatBackground &&
                  brightness == Brightness.dark &&
                  !paintedBackdrop
              ? AppleColors.darkCanvas
              : apple.background;
          final bool backdrop = paintedBackdrop || needsSeed;
          // Everything that decides the browse tree's shape, so a cached copy
          // is only reused where it would have been rebuilt identically.
          final bool shellShapeMatches =
              _coveredShellBrightness == brightness &&
              _coveredShellAccent == accent &&
              _coveredShellCompact == compact &&
              _coveredShellTablet == tablet &&
              _coveredShellBackdrop == backdrop &&
              _coveredShellLargeScreen == largeScreen;
          final Widget? cachedShell = _coveredShell;
          // Reuse the cached tree while the player covers it. Opening the
          // player is the expensive frame: rebuilding a page the player is
          // about to hide would double the work of the transition's first
          // frame, and the warm copy from the previous frame is the same tree.
          final bool reuseShell =
              _nowPlayingOpen &&
              cachedShell != null &&
              shellShapeMatches &&
              !_coveredShellStale;
          final Widget shell = reuseShell
              ? cachedShell
              : Scaffold(
                  // Keep the page visible around the capsules. Scaffold exposes
                  // their height as bottom padding for each scroll view's tail.
                  extendBody: (compact || tablet) && !largeScreen,
                  bottomNavigationBar: (compact || tablet) && !largeScreen
                      ? _mobileBottomBar()
                      : null,
                  // Only a shared browse backdrop needs the page to show
                  // through: the body paints the canvas itself, so the
                  // scaffold must not turn the off-mode background into a hole.
                  backgroundColor:
                      sharedBackground ||
                          (!skinFlatBackground &&
                              state.backgroundMode ==
                                  AppBackgroundMode.windowsMica)
                      ? Colors.transparent
                      : canvas,
                  body: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      if (!sharedBackground && (paintedBackdrop || needsSeed))
                        // The mesh drifts on a ten second time base: freezing
                        // it for the length of a page switch is invisible and
                        // hands the frame budget to the transition.
                        TickerMode(
                          enabled: !_contentSwitching,
                          child: Opacity(
                            // skin: backgroundOpacity
                            opacity: ui.backgroundOpacity,
                            child: AlbumBlurFlowCanvas(
                              track: state.current,
                              mode: state.backgroundMode,
                              pageColor: apple.background,
                              animationsEnabled:
                                  state.backgroundMode ==
                                  AppBackgroundMode.nowPlayingDynamic,
                              imagePath: state.backgroundImagePath,
                              imageAlignmentX: state.backgroundImageAlignmentX,
                              imageAlignmentY: state.backgroundImageAlignmentY,
                              imageScale: state.backgroundImageScale,
                              // skin: backgroundBlurSigma（<0 = 沿用用户偏好）
                              blurSigma: ui.backgroundBlurSigma >= 0
                                  ? ui.backgroundBlurSigma
                                  : state.backgroundBlurEnabled
                                  ? state.backgroundBlur
                                  : 0,
                              darkEdge: state.backgroundDarkEdgeEnabled,
                              quality: state.dynamicBackgroundQuality,
                              frameRate: state.browseBackgroundFps,
                              solidColor: state.browseBackgroundColor,
                            ),
                          ),
                        ),
                      // Content sits on a semantic system background from
                      // which the album tint is allowed to breathe through.
                      // Keeping this veil opaque enough is what makes Apple's
                      // high-contrast labels remain readable over arbitrary
                      // artwork.
                      if (!sharedBackground &&
                          (skinFlatBackground ||
                              state.backgroundMode !=
                                  AppBackgroundMode.windowsMica))
                        Positioned.fill(
                          child: ColoredBox(
                            // skin: backgroundVeilAlpha（<0 = 内置 .60）
                            color: paintedBackdrop
                                ? apple.background.withValues(
                                    alpha: ui.backgroundVeilAlpha >= 0
                                        ? ui.backgroundVeilAlpha
                                        : .60,
                                  )
                                : canvas,
                          ),
                        ),
                      SafeArea(
                        // A TV header shares the full width. Desktop reserves
                        // the title area only above its content pane; compact
                        // toolbars already consume this inset themselves.
                        top: largeScreen,
                        bottom: false,
                        // Televisions overscan: keep the chrome inside the
                        // panel's visible box even though Android reports no
                        // safe insets.
                        minimum: () {
                          final EdgeInsets overscan = tvSafeInsets(context);
                          // A ten-foot header still keeps clear of the floating
                          // caption capsule; desktop pages deliberately start
                          // underneath it instead.
                          final bool floatingChrome =
                              largeScreen &&
                              WindowChromeScope.maybeLayoutOf(
                                    context,
                                  )?.inline ==
                                  true;
                          return EdgeInsets.fromLTRB(
                            overscan.left,
                            largeScreen
                                ? (floatingChrome ? kInlineChromeInset : 0)
                                : overscan.top,
                            overscan.right,
                            overscan.bottom,
                          );
                        }(),
                        child: Opacity(
                          opacity: sharedBackground ? 1 : state.uiAlpha,
                          child: largeScreen
                              ? _largeScreenLayout(apple)
                              : compact || tablet
                              ? _compactLayout(apple)
                              : _desktopLayout(apple),
                        ),
                      ),
                    ],
                  ),
                );
          if (!reuseShell) {
            _coveredShell = shell;
            _coveredShellStale = false;
            _coveredShellBrightness = brightness;
            _coveredShellAccent = accent;
            _coveredShellCompact = compact;
            _coveredShellTablet = tablet;
            _coveredShellBackdrop = backdrop;
            _coveredShellLargeScreen = largeScreen;
          }
          // The traversal policy belongs here, inside the route: MaterialApp's
          // navigator installs its own FocusTraversalGroup around every page,
          // so a group above the MaterialApp would never be consulted. Under
          // the shell it covers the browse tree and the player overlay, which
          // is exactly the region a remote has to cross.
          return TvTraversalScope(
            child: SystemBackGesture(
              canStart: _canStartSystemBack,
              progress: _backProgress,
              onStart: _startSystemBack,
              onCommit: _commitSystemBack,
              child: PopScope<void>(
                // TV remotes need an explicit double-back guard at the browse
                // root; phones and desktop retain the platform default there.
                canPop:
                    !largeScreen &&
                    !TvOverlayStack.instance.hasOpen &&
                    !_nowPlayingOpen &&
                    !_hasOpenDetail &&
                    _section == _AppSection.home,
                onPopInvokedWithResult: (bool didPop, void _) {
                  if (!didPop) {
                    if (_atTvExitRoot) {
                      _handleTvRootBack();
                    } else {
                      _handleBack();
                    }
                  }
                },
                child: Semantics(
                  key: const ValueKey<String>('app-semantics-root'),
                  container: true,
                  label: 'Lazer',
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      ExcludeSemantics(
                        excluding: _nowPlayingOpen,
                        child: ExcludeFocus(
                          excluding: _nowPlayingOpen,
                          child: TickerMode(
                            enabled: !_nowPlayingOpen,
                            child: MotionSnapshot(
                              animation: _nowPlayingMotion,
                              snapshotForward: _nowPlayingOpen,
                              // Opening the player freezes the shell it covers;
                              // closing reveals the shell again, so it has to
                              // paint live instead of showing the old raster.
                              snapshotReverse: false,
                              child: Opacity(
                                opacity:
                                    _nowPlayingOpen &&
                                        state.playerBackground ==
                                            AppBackgroundMode.windowsMica
                                    ? 0
                                    : 1,
                                child: shell,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (_nowPlayingOpen)
                        Positioned.fill(
                          child: AnimatedBuilder(
                            animation: _nowPlayingMotion,
                            builder: (context, child) => Stack(
                              fit: StackFit.expand,
                              children: [
                                // Keep the browse page hidden under an upward
                                // overshoot without painting a black layer over
                                // the player's own album canvas.
                                if (_nowPlayingMotion.value > 1 &&
                                    state.playerBackground !=
                                        AppBackgroundMode.windowsMica)
                                  const ColoredBox(color: Colors.black),
                                child!,
                              ],
                            ),
                            child: SlideTransition(
                              position: _nowPlayingSlide,
                              // The settle flag only shapes the wrappers below, and
                              // they take the page as a prebuilt child: flipping it
                              // rebuilds a handful of widgets instead of the whole
                              // player on the frame the entrance lands.
                              child: ValueListenableBuilder<bool>(
                                valueListenable: _playerSettled,
                                builder: _playerOverlay,
                                child: _playerPageWidget(),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _desktopLayout(AppleSemanticColors apple) {
    // The Inline capsule floats over the page, so the page paints from the
    // window's top edge; it keeps the capsule's band as page space rather than
    // as a header, so the spacing scrolls away with the content. The classic
    // strip consumes a real MediaQuery inset instead.
    final bool floatingChrome =
        WindowChromeScope.maybeLayoutOf(context)?.inline == true;
    final double contentTopInset = floatingChrome
        ? kInlineChromeInset
        : (_desktopToolbarHeight - MediaQuery.paddingOf(context).top).clamp(
            0.0,
            _desktopToolbarHeight,
          );
    return Column(
      children: <Widget>[
        Expanded(
          child: Row(
            children: <Widget>[
              _sidebar(apple),
              Container(width: .5, color: apple.separator),
              Expanded(
                child: SafeArea(
                  key: const ValueKey('desktop-content-safe-area'),
                  left: false,
                  right: false,
                  bottom: false,
                  child: Column(
                    children: <Widget>[
                      if (_hasOpenDetail && _playlist == null)
                        _desktopToolbar(),
                      Expanded(
                        // The strip the floating capsule sits in doubles as the
                        // window's title bar: pressing it and dragging moves the
                        // window, while anything below it still belongs to the
                        // page (a card dragged there scrolls, it does not grab
                        // the window).
                        child: WindowDragArea(
                          bandHeight: kInlineChromeInset,
                          child: RepaintBoundary(
                            child: _content(
                              topInset: _hasOpenDetail ? 0 : contentTopInset,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        RepaintBoundary(
          child: AppPlayerBar(
            state: state,
            comments: _comments,
            onComments: _toggleComments,
            onOpen: _openNowPlaying,
          ),
        ),
      ],
    );
  }

  /// Detail views keep a compact desktop back affordance in the content pane.
  /// The browse root stays chrome-free, while an open artist, playlist or
  /// network pane never leaves keyboard and mouse users without a way back.
  Widget _desktopToolbar() {
    final bool floating =
        WindowChromeScope.maybeLayoutOf(context)?.inline == true;
    // Floating chrome paints its capsule over this band, so the button shares
    // the capsule's centre line instead of centring in a strip of its own; the
    // strip keeps the capsule's height so the page below starts where every
    // other page does.
    final double buttonTop = floating
        ? windowChromeControlTop(_desktopToolbarButtonSize)
        : (_desktopToolbarHeight - _desktopToolbarButtonSize) / 2;
    return SizedBox(
      height: floating ? kInlineChromeInset : _desktopToolbarHeight,
      // Share the page canvas without adding a separate header tint.
      child: Padding(
        padding: EdgeInsets.fromLTRB(18, buttonTop, 18, 0),
        child: Align(
          alignment: Alignment.topLeft,
          child: _ToolbarButton(
            tooltip: '返回',
            icon: Icons.chevron_left_rounded,
            onPressed: _backToRoot,
          ),
        ),
      ),
    );
  }

  // -- large screen (ten-foot) ---------------------------------------------

  /// The 大屏幕模式 composition: destinations at the top, shelves in the middle,
  /// the transport at the bottom. The desktop rail is not drawn here at all —
  /// a remote cannot use a 236 dp source list, and the navigation capsule is
  /// what Apple Music itself uses on a television.
  Widget _largeScreenLayout(AppleSemanticColors apple) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // The shell already sits inside the overscan safe area, so the width
        // the pages may use is the width they were handed, not the panel's.
        // Without this the four-across shelf is measured from the panel and
        // the fifth card sneaks in past the overscan gutter.
        final MediaQueryData media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(size: constraints.biggest),
          child: Column(
            children: <Widget>[
              _largeScreenHeader(apple),
              // The page owns the whole area under the capsule. TV has no
              // persistent bottom player, so content uses the full height.
              Expanded(child: RepaintBoundary(child: _content())),
            ],
          ),
        );
      },
    );
  }

  /// Keeps the TV header flush to the top over the shared page canvas.
  Widget _largeScreenHeader(AppleSemanticColors apple) {
    return SizedBox(
      height: LargeScreenMetrics.navBarHeight + 10,
      child: LargeScreenNavBar(
        showLikes: !state.isLocalPlayback,
        showRitsu: state.ritsuEnabled,
        selected: _largeScreenTab,
        searchActive: _section == _AppSection.search && !_hasOpenDetail,
        canGoBack: _hasOpenDetail,
        onBack: _backToRoot,
        onTab: (LargeScreenTab tab) => _select(switch (tab) {
          LargeScreenTab.home => _AppSection.home,
          LargeScreenTab.library => _AppSection.library,
          LargeScreenTab.likes => _AppSection.likes,
          LargeScreenTab.ritsu => _AppSection.ritsu,
          LargeScreenTab.settings => _AppSection.settings,
        }),
        onSearch: () => _select(_AppSection.search),
        onNowPlaying: _openNowPlaying,
        account: _accountButton(apple, radius: 22),
        playing: state.playing,
        nowPlaying: LargeScreenNowPlaying(
          state: state,
          onOpen: _openNowPlaying,
        ),
        onListenTogether: state.supportsMusic(MusicCapability.listenTogether)
            ? () => unawaited(showListenTogetherDialog(context, state))
            : null,
      ),
    );
  }

  LargeScreenTab get _largeScreenTab => switch (_section) {
    _AppSection.home || _AppSection.search => LargeScreenTab.home,
    _AppSection.library => LargeScreenTab.library,
    _AppSection.likes => LargeScreenTab.likes,
    _AppSection.ritsu => LargeScreenTab.ritsu,
    _AppSection.settings => LargeScreenTab.settings,
  };

  /// Builds the current large-screen page.
  ///
  /// The page selection mirrors [_contentPage], but the pages themselves are
  /// the shelf-and-rail composition instead of the desktop lists. Details that
  /// are not worth a second implementation on a television (settings, local
  /// music, comments) are reused at a larger reading measure.
  Widget _largeScreenPage() {
    final LargeScreenActions actions = LargeScreenActions(
      onOpenPlaylist: _openPlaylist,
      onOpenAlbum: _openAlbum,
      onOpenArtist: (ArtistRef artist) => artistDetailRequest.value = artist,
      onOpenChart: _openChart,
      onOpenLikes: () => _select(_AppSection.likes),
      onOpenLocalMusic: _openLocalMusic,
      onOpenSavedAlbums: _openSavedAlbums,
      onOpenNetworkSources: _openNetworkSources,
      onPlayTracks: (List<Track> tracks, int index) =>
          state.playQueue(tracks, startIndex: index),
    );
    if (_comments) {
      final Track? track = state.current;
      final SongCommentsController? controller = _commentsController;
      if (track == null || controller == null) {
        return const LargeScreenNotice(message: '还没有播放中的歌曲。');
      }
      return LargeScreenCommentsPage(
        state: state,
        track: track,
        controller: controller,
      );
    }
    if (_localMusic) return LargeScreenLocalMusicPage(state: state);
    if (_savedAlbums) return LargeScreenSavedAlbumsPage(state: state);
    if (_networkPodcastId != null) {
      return LargeScreenReusedPage(
        maxWidth: 1180,
        bottomInset: LargeScreenMetrics.pageBottomInset,
        child: PodcastEpisodesPage(
          state: state,
          controller: state.networkSources,
          podcastId: _networkPodcastId!,
          embedded: true,
        ),
      );
    }
    if (_networkSourceId != null) {
      return LargeScreenReusedPage(
        maxWidth: 1180,
        bottomInset: LargeScreenMetrics.pageBottomInset,
        child: NetworkBrowsePage(
          state: state,
          controller: state.networkSources,
          sourceId: _networkSourceId!,
          initialPath: _networkSourcePath,
          embedded: true,
        ),
      );
    }
    if (_networkSources) {
      return LargeScreenReusedPage(
        maxWidth: 1180,
        bottomInset: LargeScreenMetrics.pageBottomInset,
        child: NetworkSourcesPage(
          state: state,
          embedded: true,
          onBrowse: (source) => _openNetworkSource(source.id, null),
          onOpenPodcast: (podcast) => _openNetworkPodcast(podcast.id),
        ),
      );
    }
    final MusicChart? chart = _chart;
    if (chart != null) return LargeScreenChartPage(state: state, chart: chart);
    final ArtistRef? artist = _artist;
    if (artist != null) {
      return LargeScreenArtistPage(state: state, artist: artist);
    }
    final Playlist? playlist = _playlist;
    if (playlist != null) {
      return LargeScreenCollectionPage(
        state: state,
        playlist:
            state.catalog.devicePlaylists.playlist(playlist.id) ?? playlist,
        album: _album,
      );
    }
    return switch (_section) {
      _AppSection.home => LargeScreenHomePage(state: state, actions: actions),
      _AppSection.search => LargeScreenSearchPage(
        state: state,
        actions: actions,
      ),
      _AppSection.library => LargeScreenLibraryPage(
        state: state,
        actions: actions,
      ),
      _AppSection.likes => LargeScreenLikesPage(state: state),
      _AppSection.ritsu => _ritsuPage(),
      _AppSection.settings => LargeScreenSettingsPage(
        state: state,
        categorized: widget.categorizedSettings,
        onOpenLocalMusic: _openLocalMusic,
      ),
    };
  }

  Widget _compactLayout(AppleSemanticColors apple) {
    return Column(
      children: <Widget>[
        _mobileToolbar(apple),
        Expanded(child: RepaintBoundary(child: _content())),
      ],
    );
  }

  Widget _ritsuPage({double topInset = 0}) {
    if (!state.ritsuEnabled) return const SizedBox.shrink();
    final agent = state.ritsu;
    return RitsuPage(key: ObjectKey(agent), agent: agent, state: state, topInset: topInset);
  }

  Widget _mobileBottomBar() {
    final sections = [
      _AppSection.home,
      _AppSection.search,
      _AppSection.library,
      if (!state.isLocalPlayback) _AppSection.likes,
      if (state.ritsuEnabled) _AppSection.ritsu,
      _AppSection.settings,
    ];
    // This surface floats over the page. Only AppleGlass paints a background;
    // its clip leaves the gutters and the gap between capsules transparent.
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: CapsuleNavigationBar(
                  selectedIndex: sections
                      .indexOf(_section)
                      .clamp(0, sections.length - 1),
                  blurEnabled: state.bottomBarBlurEnabled,
                  blurSigma: state.bottomBarBlur,
                  onDestinationSelected: (int index) =>
                      _select(sections[index]),
                  destinations: <NavigationDestination>[
                    NavigationDestination(
                      icon: const Icon(Icons.home_outlined),
                      selectedIcon: const Icon(Icons.home_rounded),
                      label: context.tr('主页'),
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.search_outlined),
                      selectedIcon: const Icon(Icons.search_rounded),
                      label: context.tr('搜索'),
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.library_music_outlined),
                      selectedIcon: const Icon(Icons.library_music_rounded),
                      label: context.tr('音乐库'),
                    ),
                    if (!state.isLocalPlayback)
                      NavigationDestination(
                        icon: const Icon(Icons.favorite_border_rounded),
                        selectedIcon: const Icon(Icons.favorite_rounded),
                        label: context.tr('我喜欢'),
                      ),
                    if (state.ritsuEnabled)
                      const NavigationDestination(icon: Icon(Icons.forum_outlined), label: 'Ritsu'),
                    NavigationDestination(
                      icon: const Icon(Icons.settings_outlined),
                      selectedIcon: const Icon(Icons.settings_rounded),
                      label: context.tr('设置'),
                    ),
                  ],
                ),
              ),
              if (state.current != null) ...<Widget>[
                const SizedBox(width: 10),
                _BottomTrackCover(state: state, onOpen: _openNowPlaying),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // -- sidebar and toolbars -------------------------------------------------

  Widget _sidebar(AppleSemanticColors apple) {
    // A skin may pin the rail width and turn the sidebar glass off entirely.
    final ui = LazerThemeTokens.of(context);
    return AppleGlass(
      key: const ValueKey('desktop-sidebar'),
      borderRadius: BorderRadius.zero,
      blurSigma: state.backgroundMode == AppBackgroundMode.windowsMica
          ? 0
          : ui.glassBlurSigma,
      color: apple.glass.withValues(
        alpha: state.backgroundMode == AppBackgroundMode.windowsMica
            ? .42
            : .80,
      ),
      child: SizedBox(
        width: ui.railWidth > 0
            ? ui.railWidth
            : (MediaQuery.sizeOf(context).width * .166).clamp(216.0, 264.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // The wordmark band is the rail's title bar: draggable in Inline
            // mode, where the page owns the top of the window.
            WindowDragArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 22, 18, 22),
                child: Text(
                  'Lazer',
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: apple.label,
                    fontWeight: FontWeight.w700,
                    fontSize: 24,
                    letterSpacing: -.5,
                  ),
                ),
              ),
            ),
            Expanded(
              child: CustomScrollView(
                slivers: <Widget>[
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
                    sliver: SliverList.list(
                      children: <Widget>[
                        _sidebarLabel(apple, '浏览'), // i18n:key
                        AppRailItem(
                          icon: Icons.home_rounded,
                          label: '主页',
                          selected:
                              _section == _AppSection.home &&
                              _playlist == null &&
                              _artist == null &&
                              _chart == null &&
                              !_comments,
                          onTap: () => _select(_AppSection.home),
                        ),
                        const SizedBox(height: 2),
                        AppRailItem(
                          icon: Icons.search_rounded,
                          label: '搜索',
                          selected:
                              _section == _AppSection.search &&
                              _playlist == null &&
                              _artist == null &&
                              _chart == null &&
                              !_comments,
                          onTap: () => _select(_AppSection.search),
                        ),
                        const SizedBox(height: 2),
                        AppRailItem(
                          icon: Icons.library_music_rounded,
                          label: '音乐库',
                          selected:
                              _section == _AppSection.library &&
                              _playlist == null &&
                              _artist == null &&
                              _chart == null &&
                              !_comments,
                          onTap: () => _select(_AppSection.library),
                        ),
                        const SizedBox(height: 2),
                        if (!state.isLocalPlayback)
                          AppRailItem(
                            icon: Icons.favorite_rounded,
                            label: '我喜欢',
                            selected:
                                _section == _AppSection.likes &&
                                _playlist == null &&
                                _artist == null &&
                                _chart == null &&
                                !_comments,
                            onTap: () => _select(_AppSection.likes),
                          ),
                        if (state.ritsuEnabled)
                          AppRailItem(icon: Icons.forum_outlined, label: 'Ritsu',
                            selected: _section == _AppSection.ritsu && !_hasOpenDetail,
                            onTap: () => _select(_AppSection.ritsu)),
                        const SizedBox(height: 22),
                        SizedBox(
                          height: 33,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 9),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: <Widget>[
                                Text(
                                  context.tr('资料库'),
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        color: apple.secondaryLabel,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                                if (state.activeMusicSignedIn) ...<Widget>[
                                  const SizedBox(width: 9),
                                  Transform.translate(
                                    offset: const Offset(0, 1),
                                    child: _LibraryRefreshButton(
                                      onRefresh: () =>
                                          state.refreshCollections(force: true),
                                    ),
                                  ),
                                ],
                                const Spacer(),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 5),
                      ],
                    ),
                  ),
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                    sliver: _railPlaylists(apple),
                  ),
                ],
              ),
            ),
            Container(height: .5, color: apple.separator),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 10),
              child: Row(
                children: <Widget>[Expanded(child: _accountRow(apple))],
              ),
            ),
            // A direct way into settings, right under the account block.
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 8, 10),
              child: AppRailItem(
                icon: Icons.settings_rounded,
                label: '设置',
                // The same detail guards the destinations above keep: opening a
                // playlist, album or chart from this rail leaves the section
                // alone, so a bare section check kept 设置 lit while the
                // content pane showed something else entirely.
                selected:
                    _section == _AppSection.settings &&
                    _playlist == null &&
                    _album == null &&
                    _artist == null &&
                    _chart == null &&
                    !_comments &&
                    !_localMusic &&
                    !_savedAlbums &&
                    !_networkSources,
                onTap: () => _select(_AppSection.settings),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sidebarLabel(AppleSemanticColors apple, String label) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(9, 12, 9, 5),
      child: Text(
        context.tr(label),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: apple.secondaryLabel,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _mobileToolbar(AppleSemanticColors apple) {
    final bool canGoBack =
        _playlist != null ||
        _artist != null ||
        _chart != null ||
        _comments ||
        _localMusic ||
        _savedAlbums ||
        _networkSources;
    final double topInset = MediaQuery.paddingOf(context).top;
    return SizedBox(
      height: 50 + topInset,
      // The status-bar inset and toolbar reveal the same backdrop as content.
      child: Padding(
        padding: EdgeInsets.fromLTRB(8, topInset, 8, 0),
        child: Row(
          children: <Widget>[
            if (canGoBack) ...<Widget>[
              _ToolbarButton(
                tooltip: '返回',
                icon: Icons.chevron_left_rounded,
                onPressed: _backToRoot,
              ),
              const SizedBox(width: 10),
            ],
            const Spacer(),
            _accountButton(apple, radius: 15),
          ],
        ),
      ),
    );
  }

  Widget _railPlaylists(AppleSemanticColors apple) {
    final List<Playlist> playlists = state.libraryPlaylists;
    if (playlists.isEmpty) {
      return SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(9, 5, 9, 8),
          child: Text(
            context.tr(state.isGuest ? '登录后同步你的歌单' : '暂无歌单'),
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: apple.tertiaryLabel),
          ),
        ),
      );
    }
    // Only the rows on screen are mounted: an account can hold a thousand
    // playlists, and every shell rebuild used to rebuild all of them.
    return SliverList.builder(
      itemCount: playlists.length,
      itemBuilder: (BuildContext context, int index) {
        final Playlist playlist = playlists[index];
        return _RailPlaylist(
          playlist: playlist,
          selected: _playlist?.id == playlist.id,
          onTap: () => _openPlaylist(playlist),
        );
      },
    );
  }

  String get _accountInitial {
    if (state.isGuest) return '访'; // i18n:key
    final String name = state.user.name.trim();
    if (name.isEmpty) return '你'; // i18n:key
    return name.characters.first;
  }

  void _onAccountSelected(String value) {
    if (value == 'login' || value == 'platform') {
      unawaited(showAppLoginDialog(context, state));
    } else if (value == 'logout') {
      state.signOut();
    }
  }

  List<PopupMenuEntry<String>> _accountMenuItems(
    BuildContext context,
    AppleSemanticColors apple,
  ) => <PopupMenuEntry<String>>[
    PopupMenuItem<String>(
      value: 'header',
      enabled: false,
      child: Text(
        state.isGuest
            ? context.tr('游客模式')
            : '${state.user.name} · ${context.tr(state.user.vipLabel ?? '普通用户')}',
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: apple.secondaryLabel),
      ),
    ),
    if (state.isGuest)
      PopupMenuItem<String>(value: 'login', child: TrText('登录'))
    else
      PopupMenuItem<String>(value: 'logout', child: TrText('退出登录')),
    PopupMenuItem<String>(
      value: 'platform',
      child: Row(
        children: [
          const Expanded(child: TrText('音乐平台')),
          if (state.musicProvider.experimental) const ExperimentalMusicBadge(),
        ],
      ),
    ),
  ];

  /// avatar + name on the left, the theme toggle on its right. Tapping the
  /// avatar opens the account menu; a guest gets the login flow instead.
  Widget _accountRow(AppleSemanticColors apple) {
    final String name = state.isGuest ? context.tr('游客') : state.user.name;
    final String detail = state.user.isGuest
        ? context.tr('登录账户')
        : context.tr(state.user.vipLabel ?? '普通账户');
    final Widget button = PopupMenuButton<String>(
      key: const ValueKey('rail-account'),
      tooltip: context.tr(state.isGuest ? '登录' : state.user.name),
      offset: const Offset(0, -6),
      color: apple.tertiaryBackground,
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12 * AppleShape.scaleOf(context))),
      onSelected: _onAccountSelected,
      itemBuilder: (BuildContext context) => _accountMenuItems(context, apple),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
        child: Row(
          children: <Widget>[
            _Avatar(
              apple: apple,
              radius: 14,
              label: _accountInitial,
              avatarUrl: state.isGuest ? null : state.user.avatarUrl,
              signedIn: !state.isGuest,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: apple.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: apple.secondaryLabel,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return _remoteAccountFocus(button, BorderRadius.circular(12 * AppleShape.scaleOf(context)));
  }

  Widget _accountButton(AppleSemanticColors apple, {double radius = 15}) {
    final Widget button = PopupMenuButton<String>(
      key: const ValueKey('header-account'),
      tooltip: context.tr(state.isGuest ? '登录' : state.user.name),
      offset: const Offset(0, 42),
      color: apple.tertiaryBackground,
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12 * AppleShape.scaleOf(context))),
      onSelected: _onAccountSelected,
      itemBuilder: (BuildContext context) => _accountMenuItems(context, apple),
      child: _Avatar(
        apple: apple,
        radius: radius,
        label: _accountInitial,
        avatarUrl: state.isGuest ? null : state.user.avatarUrl,
        signedIn: !state.isGuest,
      ),
    );
    return _remoteAccountFocus(
      button,
      BorderRadius.circular((radius + 6) * AppleShape.scaleOf(context)),
      padding: const EdgeInsets.all(6),
    );
  }

  Widget _remoteAccountFocus(
    Widget button,
    BorderRadius borderRadius, {
    EdgeInsets padding = EdgeInsets.zero,
  }) {
    if (!TvScope.isActive(context)) return button;
    return TvFocusHighlight(
      borderRadius: borderRadius,
      child: Theme(
        data: Theme.of(context).copyWith(
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
        ),
        child: Padding(padding: padding, child: button),
      ),
    );
  }

  // -- content --------------------------------------------------------------

  Widget _content({double topInset = 0}) {
    final bool motion = !MediaQuery.disableAnimationsOf(context);
    final bool largeScreen = _isLargeScreen(context);
    return RetainedContentSwitcher(
      key: _contentHostKey,
      currentKey: _contentKey,
      retainKeys: {
        ..._browseHistory.map((location) => location.key),
        if (!largeScreen) '$activePlatformContentKey:section:home',
      },
      backProgress: _backProgress,
      backTargetKey: _backTarget,
      backCommitted: _backCommitted,
      duration: motion ? const Duration(milliseconds: 420) : Duration.zero,
      onTransitionChanged: _onContentTransitionChanged,
      slideFraction: largeScreen ? .012 : .04,
      page: TvFocusRegion(
        focusToken: _nowPlayingOpen,
        child: _contentPage(topInset: topInset),
      ),
    );
  }

  // Search owns its source and reruns the committed query when that source changes.
  String _scopedContentKey(String page) => page == 'section:search'
      ? page
      : '$activePlatformContentKey:$page';
  String get _contentKey => _scopedContentKey(_pageContentKey);
  String get activePlatformContentKey => state.activeContentKey;
  String get _pageContentKey {
    if (_comments) return 'comments';
    if (_localMusic) return 'local-music';
    if (_savedAlbums) return 'saved-albums';
    // Each network level is its own content key so RetainedContentSwitcher
    // animates hub → folder → episodes like any other page.
    final String? podcastId = _networkPodcastId;
    if (podcastId != null) return 'network-podcast:$podcastId';
    final String? sourceId = _networkSourceId;
    if (sourceId != null) {
      return 'network-browse:$sourceId:${_networkSourcePath ?? '/'}';
    }
    if (_networkSources) return 'network-sources';
    if (_chart != null) return 'chart:${_chart!.id}';
    if (_artist != null) {
      final String view = _artistSongs
          ? 'songs'
          : _artistReleases == null
          ? 'overview'
          : 'releases:${_artistReleases!.name}';
      return 'artist:${_artist!.key}:$view';
    }
    final Playlist? playlist = _playlist;
    if (playlist != null) return 'playlist:${playlist.id}';
    return 'section:${_section.name}';
  }

  Widget _contentPage({double topInset = 0}) {
    // A television gets the ten-foot composition: same state, same catalogue,
    // same playback — a different page tree.
    if (_isLargeScreen(context)) return _largeScreenPage();
    if (_comments) {
      final Track? track = state.current;
      final SongCommentsController? controller = _commentsController;
      if (track == null || controller == null) {
        return const AppNotice(message: '还没有播放中的歌曲。');
      }
      return Column(
        children: <Widget>[
          ApplePageTitle(
            title: '评论',
            subtitle: track.title,
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 6),
          ),
          Expanded(
            child: SongCommentsView(
              state: state,
              track: track,
              controller: controller,
            ),
          ),
        ],
      );
    }
    final MusicChart? chart = _chart;
    if (chart != null) {
      return AppChartPage(state: state, chart: chart);
    }
    if (_localMusic) {
      return LocalMusicPage(state: state);
    }
    if (_savedAlbums) {
      return AppSavedAlbumsPage(state: state);
    }
    if (_networkPodcastId != null) {
      return PodcastEpisodesPage(
        state: state,
        controller: state.networkSources,
        podcastId: _networkPodcastId!,
        embedded: true,
      );
    }
    if (_networkSourceId != null) {
      return NetworkBrowsePage(
        state: state,
        controller: state.networkSources,
        sourceId: _networkSourceId!,
        initialPath: _networkSourcePath,
        embedded: true,
      );
    }
    if (_networkSources) {
      return NetworkSourcesPage(
        state: state,
        embedded: true,
        onBrowse: (source) => _openNetworkSource(source.id, null),
        onOpenPodcast: (podcast) => _openNetworkPodcast(podcast.id),
      );
    }
    final ArtistRef? artist = _artist;
    if (artist != null) {
      if (_artistSongs) {
        return AppArtistSongsPage(state: state, artist: artist);
      }
      final AlbumReleaseGroup? releaseGroup = _artistReleases;
      if (releaseGroup != null) {
        return AppArtistReleasesPage(
          state: state,
          artist: artist,
          group: releaseGroup,
        );
      }
      return AppArtistPage(
        state: state,
        artist: artist,
        onOpenAllSongs: _openArtistSongs,
        onOpenAlbums: () => _openArtistReleases(AlbumReleaseGroup.album),
        onOpenSingles: () => _openArtistReleases(AlbumReleaseGroup.singleEp),
      );
    }
    final Playlist? playlist = _playlist;
    if (playlist != null) {
      final double width = MediaQuery.sizeOf(context).width;
      final bool desktop =
          !useCompactLayout(
            state.uiMode,
            width,
            layoutStyle: state.layoutStyle,
          ) &&
          !useTabletLayout(state.uiMode, width, layoutStyle: state.layoutStyle);
      return AppPlaylistPage(
        state: state,
        playlist: playlist,
        album: _album,
        onBack: desktop ? _backToRoot : null,
      );
    }
    return switch (_section) {
      _AppSection.home => AppHomePage(
        state: state,
        topInset: topInset,
        onOpenPlaylist: _openPlaylist,
        onOpenChart: _openChart,
        onPlayTrack: (List<Track> tracks, int index) =>
            state.playQueue(tracks, startIndex: index),
      ),
      _AppSection.search => AppSearchPage(
        state: state,
        topInset: topInset,
        onOpenPlaylist: _openPlaylist,
      ),
      _AppSection.library => SettingsDetailHost(
        compact: useCompactLayout(
          state.uiMode,
          MediaQuery.sizeOf(context).width,
          layoutStyle: state.layoutStyle,
        ),
        child: Builder(
          builder: (detailContext) => AppLibraryPage(
            state: state,
            topInset: topInset,
            onOpenPlaylist: _openPlaylist,
            onOpenLocalMusic: _openLocalMusic,
            onOpenSavedAlbums: _openSavedAlbums,
            onOpenNetworkSources: _openNetworkSources,
            onOpenListeningStatistics: () => SettingsDetailHost.open(
              detailContext,
              page: (_) => AppListeningStatisticsPage(
                statistics: state.listeningStatistics,
                providers: state.musicProviderNames,
              ),
              view: (_) => AppListeningStatisticsPage(
                statistics: state.listeningStatistics,
                providers: state.musicProviderNames,
              ),
            ),
          ),
        ),
      ),
      _AppSection.likes => AppLikesPage(state: state, topInset: topInset),
      _AppSection.ritsu => _ritsuPage(topInset: topInset),
      _AppSection.settings => AppSettingsPage(
        state: state,
        topInset: topInset,
        categorized: widget.categorizedSettings,
        onOpenLocalMusic: _openLocalMusic,
      ),
    };
  }
}

class _ToolbarButton extends StatefulWidget {
  const _ToolbarButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  State<_ToolbarButton> createState() => _ToolbarButtonState();
}

class _ToolbarButtonState extends State<_ToolbarButton>
    with BuildSafeState<_ToolbarButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Tooltip(
        message: context.tr(widget.tooltip),
        child: TvTapTarget(
          onTap: feedbackAction(context, widget.onPressed),
          borderRadius: BorderRadius.circular(17 * AppleShape.scaleOf(context)),
          focusScale: 1.08,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: feedbackAction(context, widget.onPressed),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: _hovering ? apple.tertiaryFill : Colors.transparent,
                shape: BoxShape.circle,
              ),
              child: Icon(widget.icon, size: 20, color: apple.secondaryLabel),
            ),
          ),
        ),
      ),
    );
  }
}

class _LibraryRefreshButton extends StatefulWidget {
  const _LibraryRefreshButton({required this.onRefresh});
  final Future<void> Function() onRefresh;

  @override
  State<_LibraryRefreshButton> createState() => _LibraryRefreshButtonState();
}

class _LibraryRefreshButtonState extends State<_LibraryRefreshButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 520),
  );
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _rotation;
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    _refreshing = true;
    if (!MediaQuery.disableAnimationsOf(context)) _rotation.forward(from: 0);
    try {
      await widget.onRefresh();
    } finally {
      if (mounted) _refreshing = false;
    }
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: context.tr('同步歌单'),
    button: true,
    child: TvTapTarget(
      onTap: () => unawaited(_refresh()),
      borderRadius: BorderRadius.circular(9 * AppleShape.scaleOf(context)),
      focusScale: 1.15,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_refresh()),
        child: SizedBox.square(
          dimension: 16,
          child: RotationTransition(
            turns: _rotation.drive(CurveTween(curve: const AppleSpringCurve())),
            child: Icon(
              Icons.sync_rounded,
              size: 12,
              color: AppleSemanticColors.of(context).secondaryLabel,
            ),
          ),
        ),
      ),
    ),
  );
}

class _Avatar extends StatelessWidget {
  const _Avatar({
    required this.apple,
    required this.radius,
    required this.label,
    this.avatarUrl,
    this.signedIn = false,
  });

  final AppleSemanticColors apple;
  final double radius;
  final String label;
  final String? avatarUrl;
  final bool signedIn;

  @override
  Widget build(BuildContext context) {
    final String? url = enlargedArtworkUrl(avatarUrl, sizePx: 96);
    final solid = LazerThemeTokens.of(
      context,
    ).colorsFor(Theme.of(context).brightness)['iconTileFill'];
    final ink = solid == null ? Colors.white : contrastingLabel(solid);
    final Widget fallback = Center(
      child: signedIn
          ? Icon(Icons.person_rounded, size: radius * 1.15, color: ink)
          : Text(
              context.tr(label),
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: ink,
                fontWeight: FontWeight.w700,
              ),
            ),
    );
    return Container(
      width: radius * 2,
      height: radius * 2,
      alignment: Alignment.center,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: solid,
        gradient: solid != null
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  Color.lerp(apple.accent, Colors.white, .18)!,
                  apple.accent,
                ],
              ),
        shape: BoxShape.circle,
      ),
      child: url == null
          ? fallback
          : Image(
              image: ArtworkImage.forSize(
                url,
                logicalEdge: radius * 2,
                devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
              ),
              fit: BoxFit.cover,
              width: radius * 2,
              height: radius * 2,
              gaplessPlayback: true,
              frameBuilder:
                  (
                    BuildContext context,
                    Widget child,
                    int? frame,
                    bool wasSynchronouslyLoaded,
                  ) => wasSynchronouslyLoaded || frame != null
                  ? child
                  : fallback,
              errorBuilder:
                  (
                    BuildContext context,
                    Object error,
                    StackTrace? stackTrace,
                  ) => fallback,
            ),
    );
  }
}

class _RailPlaylist extends StatefulWidget {
  const _RailPlaylist({
    required this.playlist,
    required this.selected,
    required this.onTap,
  });

  final Playlist playlist;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_RailPlaylist> createState() => _RailPlaylistState();
}

class _RailPlaylistState extends State<_RailPlaylist>
    with BuildSafeState<_RailPlaylist> {
  bool _hovering = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: Semantics(
        button: true,
        selected: widget.selected,
        child: TvFocusHighlight(
          borderRadius: BorderRadius.circular(AppleShape.cardRadiusOf(context, LazerThemeTokens.of(context))),
          child: InkWell(
            onTap: feedbackAction(context, widget.onTap),
            onFocusChange: (value) => setState(() => _focused = value),
            borderRadius: BorderRadius.circular(AppleShape.cardRadiusOf(context, LazerThemeTokens.of(context))),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              height: 40,
              margin: const EdgeInsets.only(bottom: 2),
              padding: const EdgeInsets.symmetric(horizontal: 7),
              decoration: BoxDecoration(
                color: widget.selected
                    ? apple.accentSoft
                    : _hovering || _focused
                    ? apple.tertiaryFill
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(AppleShape.cardRadiusOf(context, LazerThemeTokens.of(context))),
                border: Border.all(
                  color: _focused
                      ? apple.accent.withValues(alpha: .65)
                      : Colors.transparent,
                ),
              ),
              child: Row(
                children: <Widget>[
                  AppCover(
                    url: widget.playlist.coverUrl,
                    size: 28,
                    radius: 5,
                    iconSize: 12,
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      widget.playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: widget.selected || _focused
                            ? apple.label
                            : apple.secondaryLabel,
                        fontWeight: widget.selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The shell's side of the player's pull-down: it drives the very motion that
/// opens the player, so a drag is continuous with the open and close
/// transitions instead of a separate animation.
class _PlayerPull implements PlayerPullDown {
  _PlayerPull(this._shell);

  final _AppShellState _shell;
  double _initialOpen = 1;
  bool _dragging = false;
  bool _retired = false;

  bool get retired => _retired;

  bool get _presentationActive =>
      !retired &&
      _shell.mounted &&
      _shell._nowPlayingOpen &&
      _shell._playerChromeActive.value &&
      _shell._backProgress.value == null;

  void retire() {
    // A pointer can finish after dismissal, disposal or a new opening. Its
    // callbacks belong to this presentation and must never drive the next one.
    _retired = true;
    _dragging = false;
  }

  @override
  bool get canStart =>
      _presentationActive &&
      !_dragging &&
      _shell._nowPlayingMotion.value > .001;

  @override
  void startPull() {
    if (!canStart) return;
    _dragging = true;
    _initialOpen = _shell._nowPlayingMotion.value;
    _shell._nowPlayingMotion.stop();
    _shell._playerSettled.value = false;
  }

  @override
  void updatePull(double progress) {
    if (!_dragging || !_presentationActive) return;
    // Stay off the lower bound: the controller reports a dismissal as soon as
    // it reaches zero, and the pull is not committed until the finger lifts.
    _shell._nowPlayingMotion.value = (_initialOpen - progress).clamp(
      .001,
      _initialOpen > 1 ? _initialOpen : 1.0,
    );
  }

  @override
  void endPull(double velocity) {
    if (!_dragging || !_presentationActive) return;
    _dragging = false;
    _shell._settlePlayerPull(velocity);
  }

  @override
  void cancelPull() {
    if (!_dragging || !_presentationActive) return;
    _dragging = false;
    _shell._settlePlayerPull(0, cancel: true);
  }
}

/// Draws playback progress around a cover's actual rounded-rectangle shape.
class RoundedProgressIndicator extends StatelessWidget {
  const RoundedProgressIndicator({
    super.key,
    required this.value,
    required this.radius,
    required this.strokeWidth,
    required this.color,
    required this.backgroundColor,
  });

  final double value;
  final double radius;
  final double strokeWidth;
  final Color color;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _RoundedProgressPainter(
      value: value,
      radius: radius,
      strokeWidth: strokeWidth,
      color: color,
      backgroundColor: backgroundColor,
    ),
    child: const SizedBox.expand(),
  );
}

class _RoundedProgressPainter extends CustomPainter {
  const _RoundedProgressPainter({
    required this.value,
    required this.radius,
    required this.strokeWidth,
    required this.color,
    required this.backgroundColor,
  });

  final double value;
  final double radius;
  final double strokeWidth;
  final Color color;
  final Color backgroundColor;

  Path _path(Size size) {
    final Rect rect = Rect.fromLTWH(
      strokeWidth / 2,
      strokeWidth / 2,
      size.width - strokeWidth,
      size.height - strokeWidth,
    );
    final double corner = math.min(
      radius,
      math.min(rect.width, rect.height) / 2,
    );
    final double left = rect.left;
    final double right = rect.right;
    final double top = rect.top;
    final double bottom = rect.bottom;
    final Path path = Path()..moveTo(rect.center.dx, top);
    if (corner == 0) {
      path
        ..lineTo(right, top)
        ..lineTo(right, bottom)
        ..lineTo(left, bottom)
        ..lineTo(left, top)
        ..lineTo(rect.center.dx, top);
      return path;
    }
    path
      ..lineTo(right - corner, top)
      ..arcToPoint(
        Offset(right, top + corner),
        radius: Radius.circular(corner),
      )
      ..lineTo(right, bottom - corner)
      ..arcToPoint(
        Offset(right - corner, bottom),
        radius: Radius.circular(corner),
      )
      ..lineTo(left + corner, bottom)
      ..arcToPoint(
        Offset(left, bottom - corner),
        radius: Radius.circular(corner),
      )
      ..lineTo(left, top + corner)
      ..arcToPoint(
        Offset(left + corner, top),
        radius: Radius.circular(corner),
      )
      ..lineTo(rect.center.dx, top);
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final Path path = _path(size);
    final Paint background = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..color = backgroundColor;
    final Paint foreground = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..color = color;
    canvas.drawPath(path, background);
    final double progress = value.clamp(0, 1);
    if (progress == 0) return;
    final metric = path.computeMetrics().first;
    canvas.drawPath(
      metric.extractPath(0, metric.length * progress),
      foreground,
    );
  }

  @override
  bool shouldRepaint(_RoundedProgressPainter oldDelegate) =>
      oldDelegate.value != value ||
      oldDelegate.radius != radius ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.color != color ||
      oldDelegate.backgroundColor != backgroundColor;
}

/// The phone's player entry shares one row with the navigation capsule.
/// Position ticks update only the ring, leaving artwork and navigation intact.
class _BottomTrackCover extends StatelessWidget {
  const _BottomTrackCover({required this.state, required this.onOpen});

  final AppState state;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final track = state.current;
    if (track == null) return const SizedBox.shrink();
    final apple = AppleSemanticColors.of(context);
    return TextButton(
      onPressed: onOpen,
      style: TextButton.styleFrom(
        padding: EdgeInsets.zero,
        fixedSize: const Size.square(48),
        minimumSize: const Size.square(48),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const CircleBorder(),
      ),
      child: Semantics(
        key: const ValueKey<String>('bottom-track-cover'),
        label: track.title,
        onTap: onOpen,
        child: RepaintBoundary(
          child: SizedBox.square(
            dimension: 48,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.all(2),
                  child: AppCover(
                    url: track.coverUrl,
                    size: 44,
                    radius: 22,
                    followCornerSetting: true,
                  ),
                ),
                ExcludeSemantics(
                  child: AnimatedBuilder(
                    // TickerMode alone does not mute ChangeNotifier ticks.
                    // The full player covers this ring, so detach its position
                    // listener until the shell becomes visible again.
                    animation: TickerMode.valuesOf(context).enabled
                        ? state.all
                        : state,
                    builder: (context, _) {
                      final double coverRadius = math.min(
                        11,
                        AppleShape.cardRadiusOf(
                          context,
                          LazerThemeTokens.of(context),
                        ),
                      );
                      return RoundedProgressIndicator(
                        value: state.progress.clamp(0, 1),
                        radius: coverRadius,
                        strokeWidth: 2.5,
                        color: apple.accent,
                        backgroundColor: apple.separator.withValues(alpha: .45),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A [ChangeNotifier] the shell pings when it wants a rebuild, so playback
/// reports can be filtered instead of rebuilding the page ten times a second.
class _ShellRepaint extends ChangeNotifier with BuildSafeNotifier {
  void ping() => notifyListeners();
}
