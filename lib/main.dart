import 'widgets/build_safe_state.dart';
import 'dart:async';
import 'storage/app_storage.dart';
import 'storage/desktop_preferences.dart';
import 'storage/oobe_preferences.dart';
import 'navigation/plugin_page_routes.dart';
import 'ui/oobe_page.dart';
import 'animation/apple_spring.dart';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';
import 'theme/lazer_theme.dart';
import 'theme/shape_scale.dart';
import 'utils/system_http.dart';
import 'utils/web_egress_preferences.dart';

import 'audio/audio_engine.dart';
import 'audio/engine_factory.dart';
import 'audio/native/engine_selection.dart';
import 'audio/hifi_controller.dart';
import 'audio/system_media_handler.dart';
import 'audio/native/lazer_audio_library.dart';
import 'audio/playback_session.dart';
import 'integrations/discord_rpc.dart';
import 'desktop_lyrics/desktop_lyrics_controller.dart';
import 'desktop_lyrics/lyrics_overlay.dart';
import 'desktop_lyrics/overlay_protocol.dart';
import 'diagnostics/frame_stats.dart';
import 'diagnostics/app_log.dart';
import 'diagnostics/console_window.dart';
import 'diagnostics/crash_dump.dart';
import 'diagnostics/exception_policy.dart';
import 'diagnostics/exception_dialog.dart';
import 'diagnostics/playback_error_dialog.dart';
import 'ui/shell.dart';
import 'theme/apple_design.dart';
import 'theme/adaptive_app_theme.dart';
import 'state/app_state.dart';
import 'local/local_autoscan.dart';
import 'state/ui_preferences.dart';
import 'plugins/plugin_manager.dart';
import 'theme/font_preferences.dart';
import 'accessibility/lazer_binding.dart';
import 'state/hifi_settings.dart';
import 'tv/tv_mode.dart';
import 'tv/lan_remote.dart';
import 'updates/update_install.dart';
import 'watch/watch_shell.dart';
import 'widgets/window_frame.dart';
import 'widgets/windows_backdrop.dart';
import 'widgets/app_system_tray.dart';
import 'widgets/media_shortcut_listener.dart';
import 'widgets/interaction_feedback.dart';
import 'widgets/shared_browse_background.dart';
import 'widgets/app_scroll_behavior.dart';
import 'widgets/ui_scaling.dart';
import 'platform/android_system_ui.dart';

/// Lines the media backend prints that we cannot silence upstream.
///
/// `just_audio_media_kit` forwards every MPV log message through a bare
/// `print`, and media_kit's native reference holder does the same in debug
/// builds. Two of those channels are pure noise for us: the `osc` property
/// probe (media_kit sets `osc` unconditionally; MPV builds without the
/// on-screen-controller reject it, and the error is emitted outside the
/// `msg-level` filter) and the `lavf` file-cache probe. Neither affects
/// playback — network streams keep working; only local file *caching* is
/// skipped. The NativeReferenceHolder allocations are debug-only bookkeeping.
const List<String> _mutedLogMarkers = <String>[
  'property not found _setProperty(osc',
  'Failed to create file cache',
  'media_kit: NativeReferenceHolder:',
];

bool _isMutedLog(Object? line) {
  final String text = '$line';
  return _mutedLogMarkers.any(text.contains);
}

bool _debugPrintBridgeInstalled = false;

/// How long a native start-up step may hold the first frame.
///
/// Windows plugin calls are answered on one thread shared by every window and
/// engine in the process, including the ones an earlier `flutter run` isolate
/// created and never disposed. A hot restart inherits that queue, so "slow" and
/// "never" are the same failure from the listener's seat: the work is given a
/// deadline, and whatever it was preparing is optional.
const Duration _startupDeadline = Duration(seconds: 5);

void _installDebugPrintBridge() {
  if (_debugPrintBridgeInstalled) return;
  _debugPrintBridgeInstalled = true;
  final previous = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (_isMutedLog(message)) return;
    AppLog.shared.record('[debugPrint] ${message ?? ""}');
    final safe = message == null ? null : AppLog.redact(message);
    Zone.root.run(() => previous(safe, wrapWidth: wrapWidth));
  };
}

Future<void> main(List<String> args) async {
  // runZoned guards runApp and every later print from the audio backend:
  // the zone stays current for callbacks scheduled from here onward.
  await runZonedGuarded<Future<void>>(
    () async {
      LazerWidgetsBinding();
      _installDebugPrintBridge();
      final previousFlutterError = FlutterError.onError;
      FlutterError.onError = (details) {
        AppLog.shared.record(
          '${details.exceptionAsString()}\n${details.stack ?? ""}',
        );
        unawaited(
          writeCrashDump(
            _activeAppState,
            details.exception,
            details.stack ?? StackTrace.current,
            phase: 'flutter_error',
          ),
        );
        _reportUncaughtError(
          details.exception,
          details.stack ?? StackTrace.current,
          'flutter_error',
        );
        previousFlutterError?.call(details);
      };
      final dispatcher = WidgetsBinding.instance.platformDispatcher;
      final previousPlatformError = dispatcher.onError;
      dispatcher.onError = (error, stack) {
        AppLog.shared.record('$error\n$stack');
        unawaited(
          writeCrashDump(
            _activeAppState,
            error,
            stack,
            phase: 'platform_error',
          ),
        );
        _reportUncaughtError(error, stack, 'platform_error');
        return previousPlatformError?.call(error, stack) ?? false;
      };
      if (isConsoleWindow(args)) {
        await runConsoleWindow(args[1]);
        return;
      }
      if (args.isNotEmpty && args.first == 'multi_window') {
        if (await _runLyricsOverlay(args)) return;
        AppLog.shared.record('multi-window child rejected its launch payload');
        await _closeRejectedMultiWindow(args);
        return;
      }
      // Queue playback hands the next track to libmpv while the current one is
      // still playing, but mpv only opens that entry early with
      // `--prefetch-playlist`. Without it a streamed boundary waits for the
      // CDN round trip (measured: 171 ms of buffering at the switch with a
      // 150 ms server, versus 1 ms with the prefetch on) — an audible hole.
      // Desktop replaces the system title bar with the app's own parchment
      // frame; must run before the first frame, which is also when the
      // runner decides to show the window.
      // Window chrome, preferences and device detection do not depend on one
      // another. Start them together so a platform round trip does not postpone
      // opening the audio engine and restoring the usable application.
      try {
        installDesktopPreferences();
        // Every channel call below runs on the same platform thread as any
        // window and engine an earlier run of this isolate left behind, so a
        // hot restart can queue behind work that no longer has an owner. The
        // window frame and the audio session therefore have deadlines: the app
        // opens with the system title bar or on the fallback engine instead of
        // never opening at all, and the reason lands in the log.
        final Future<void> windowFrame = initWindowFrame(preventClose: true);
        // A frame that gives up on the deadline must not leave its own failure
        // unobserved: whatever arrives after the timeout is reported here instead
        // of surfacing as an uncaught zone error.
        unawaited(
          windowFrame.catchError((Object error) {
            debugPrint('startup: window frame setup failed: $error');
          }),
        );
        final Future<void> windowReady = windowFrame.timeout(
          _startupDeadline,
          onTimeout: () => debugPrint(
            'startup: window frame setup still waiting after '
            '${_startupDeadline.inSeconds}s; drawing the first frame '
            'without it',
          ),
        );
        // The television input model (D-pad focus) needs this before the first
        // frame: a television with no pointer would otherwise boot into a screen
        // where nothing can be operated.
        // The native HiFi engine (FFmpeg + WASAPI/ALSA/CoreAudio) when this build
        // ships one, otherwise just_audio/media_kit. Chosen once per launch.
        final Future<SharedPreferences> prefsFuture =
            SharedPreferences.getInstance();
        final Future<bool> televisionFuture = detectTelevision();
        final Future<bool> tabletFuture = detectAndroidTablet();
        final watchFuture = detectWatch();
        final prefs = await prefsFuture;
        final showOobe = await OobePreferences.shouldShowOnLaunch(prefs);
        await AppStorage.shared.initialize(prefs);
        // Off by default; the developer option in the Lua console turns the
        // uncaught-error dialog on and persists the choice with the rest of the
        // settings. Logging and the crash dump never depend on it.
        await ExceptionPolicy.shared.load(prefs);
        SystemHttpProxy.initFromPreferences(prefs);
        WebEgressPreferences.shared.initFromPreferences(prefs);
        // Release archives left by an earlier in-app update attempt are only
        // useful to the installer that already ran; sweeping them here keeps
        // the cache from growing across versions.
        unawaited(_pruneUpdateDownloads());
        LazerAudioLoader.importedLibraryPath = prefs.getString(
          'lazer_native_engine_path',
        );
        final Future<AudioEngineSelection> selectionFuture = createAudioEngine(
          preferNative: prefs.getBool('hifi_native_engine') ?? true,
          autoMixEnabled: prefs.getBool('lazer_automix_enabled') ?? false,
          libmpvPath: prefs.getString('lazer_system_mpv_path'),
        );
        final bool television = await televisionFuture;
        final bool tablet = await tabletFuture;
        final watch = await watchFuture;
        final AudioEngineSelection selection = await selectionFuture;
        final bool androidStatusBarHidden =
            prefs.getBool(androidImmersiveStatusBarPreferenceKey) ?? tablet;
        await applyAndroidStatusBarHidden(androidStatusBarHidden);
        await windowReady;
        if (prefs.getBool('lazer_minimize_to_taskbar_on_close') ?? false) {
          await syncWindowPreventClose(true);
        }
        final AudioEngine audio = selection.engine;
        debugPrint('Audio engine: ${selection.description}');
        // The HiFi page needs one owner for "apply these settings to whatever engine
        // is running"; it exists even on just_audio so the page can still show the
        // device catalog and why the native engine is not in use.
        final HifiController hifi = HifiController(
          HifiSettings.fromMap(<String, Object?>{
            'hifi_native_engine': prefs.getBool('hifi_native_engine'),
            'hifi_output_token': prefs.getString('hifi_output_token'),
            'hifi_output_name': prefs.getString('hifi_output_name'),
            'hifi_exclusive': prefs.getBool('hifi_exclusive'),
            'hifi_bit_perfect': prefs.getBool('hifi_bit_perfect'),
            'hifi_dsp_order': prefs.getString('hifi_dsp_order'),
            'hifi_dsd_mode': prefs.getString('hifi_dsd_mode'),
            'hifi_dsd_rate_policy': prefs.getString('hifi_dsd_rate_policy'),
            'hifi_volume_normalization': prefs.getString(
              'hifi_volume_normalization',
            ),
            'hifi_crossfeed': prefs.getString('hifi_crossfeed'),
            'hifi_buffer_millis': prefs.getInt('hifi_buffer_millis'),
            'hifi_equalizer': prefs.getString('hifi_equalizer'),
          }),
          engine: selection.native,
          catalogApi: selection.isNative ? LazerAudioLoader.load().api : null,
          persist: (HifiSettings value) async {
            final SharedPreferences prefs =
                await SharedPreferences.getInstance();
            for (final MapEntry<String, Object?> entry
                in value.toMap().entries) {
              final Object? stored = entry.value;
              if (stored == null) {
                await prefs.remove(entry.key);
              } else if (stored is bool) {
                await prefs.setBool(entry.key, stored);
              } else if (stored is int) {
                await prefs.setInt(entry.key, stored);
              } else {
                await prefs.setString(entry.key, '$stored');
              }
            }
          },
        )..attach();
        final state = AppState(
          audioEngine: audio,
          enableExternalCharts: true,
          deviceIsTelevision: television,
          deviceIsTablet: tablet,
          androidStatusBarHidden: androidStatusBarHidden,
          deviceIsWatch: watch.watch,
          deviceIsRoundWatch: watch.round,
          independentPlayback:
              prefs.getBool('lazer_independent_playback') ?? false,
          autoMixEnabled: prefs.getBool('lazer_automix_enabled') ?? false,
          hifiSettings: hifi.settings,
          hifi: hifi,
          // Null on the native engine. Otherwise the player shows this verbatim,
          // so a fallback this launch cannot be mistaken for a HiFi session.
          hifiPathNotice: selection.path.notice,
          // 「自己在设置里选了系统引擎」不算故障，别再弹一条横幅提醒一遍。
          hifiFallbackIsUserChoice:
              selection.path.fallback ==
              AudioPathFallback.userSelectedSystemEngine,
        );
        _activeAppState = state;
        await state.restoreStartupAppearance(prefs);
        // Restore the queue before cold media commands arrive. A legacy skin
        // may ask for plugin permissions, so start that migration after the
        // window has installed its navigator and permission handler.
        if (!state.startupSkinNeedsRuntime) unawaited(state.bootstrap());
        final session = PlaybackSession(state, audio);
        final media = SystemMediaController(state);
        final discord = DiscordRpcController(state);
        runApp(
          LazerApp(
            state: state,
            audio: audio,
            media: media,
            showOobe: showOobe,
            session: session,
            discord: discord,
          ),
        );
      } catch (error, stack) {
        // Nothing above this point has a widget tree yet. Without this catch a
        // failed plugin channel, engine start-up or storage initialisation
        // escaped the zone and left a window with no content and no log record.
        AppLog.shared.record('startup failed: $error\n$stack');
        unawaited(
          writeCrashDump(_activeAppState, error, stack, phase: 'startup'),
        );
        runApp(_StartupFailureApp(error: '$error'));
      }
    },
    (Object error, StackTrace stack) {
      AppLog.shared.record('uncaught: $error\n$stack');
      unawaited(
        writeCrashDump(_activeAppState, error, stack, phase: 'uncaught'),
      );
      _reportUncaughtError(error, stack, 'uncaught');
    },
    zoneSpecification: ZoneSpecification(
      print: (Zone self, ZoneDelegate parent, Zone zone, String line) {
        if (_isMutedLog(line)) return;
        AppLog.shared.record(line);
        parent.print(self, AppLog.redact(line));
      },
    ),
  );
}

AppState? _activeAppState;

/// Presents the uncaught-error dialog, owned by the running app shell.
///
/// Null before [runApp] and after teardown, which is exactly when no dialog can
/// be shown; the error has been logged and dumped by then either way.
UncaughtErrorPresenter? _activeErrorPresenter;

/// Every uncaught error ends here once it is logged and dumped.
///
/// The dialog is the only user-visible part of that policy, and it is off
/// unless the developer option turned it on.
void _reportUncaughtError(Object error, StackTrace stack, String phase) {
  final UncaughtErrorPresenter? presenter = _activeErrorPresenter;
  if (presenter == null) return;
  unawaited(presenter.show(error, stack, phase: phase));
}

/// Deletes release archives an earlier in-app update left behind.
Future<void> _pruneUpdateDownloads() => pruneStaleUpdateDownloads();

Future<bool> _runLyricsOverlay(List<String> args) async {
  if (args.length < 3 || args.first != 'multi_window') return false;
  final LyricsOverlayLaunch? launch = LyricsOverlayLaunch.tryParse(args[2]);
  if (launch == null) return false;
  try {
    await runLyricsOverlay(WindowController.fromWindowId(args[1]), launch);
    return true;
  } catch (error, stack) {
    AppLog.shared.record('desktop lyrics startup: $error\n$stack');
    unawaited(
      writeCrashDump(_activeAppState, error, stack, phase: 'lyrics_overlay'),
    );
    return false;
  }
}

Future<void> _closeRejectedMultiWindow(List<String> args) async {
  if (args.length < 2) return;
  try {
    await windowManager.ensureInitialized();
    await windowManager.close();
  } catch (error, stack) {
    AppLog.shared.record('multi-window child close failed: $error\n$stack');
  }
}

/// Music player backed by the ported music provider gateway.
class LazerApp extends StatefulWidget {
  const LazerApp({
    super.key,
    required this.state,
    required this.audio,
    required this.media,
    this.discord,
    this.session,
    this.windowFrameEnabled,
    this.showOobe = false,
  });
  final bool showOobe;
  final AppState state;
  final AudioEngine audio;
  final SystemMediaController media;
  final DiscordRpcController? discord;
  final PlaybackSession? session;

  /// Allows an embedded preview to exercise the complete desktop frame.
  final bool? windowFrameEnabled;

  @override
  State<LazerApp> createState() => _LazerAppState();
}

// Only values read while constructing MaterialApp and its builder belong in
// this signature. Playback, catalogue and account changes are consumed by
// their own listeners further down the tree.
typedef _RootUiSignature = (
  Color?,
  ThemeMode,
  Locale?,
  double,
  double,
  AppSurface,
  bool,
  double,
  bool,
  bool,
  FontPreferences,
  int,
  // 选中的内置主题：换了主题要重建根，否则 MaterialApp.builder 里的
  // AppleShape / Theme 还挂着旧令牌。
  String?,
  AppLayoutStyle,
  AppUiMode,
  DesktopTitleBarStyle,
  // 圆角设置进签名，否则 AppleShape 不会被替换，滑块就「改了没反应」：
  // 页面自己会重建（它监听 state），但包在 MaterialApp.builder 里的
  // AppleShape 只在根重建时才会拿到新的 scale / cardPx。
  bool,
  double,
  // 窗口胶囊 / 底边栏各自的来源与 px：同样要进签名，否则调了不重建根，
  // 药丸形状不会跟着变。
  CornerSource,
  double,
  CornerSource,
  double,
);

class _LazerAppState extends State<LazerApp> with BuildSafeState<LazerApp> {
  AppState get _state => widget.state;
  bool _rootRebuildScheduled = false;
  Timer? _legacySkinDeadline;
  late _RootUiSignature _rootUi;
  final BrowseNavigationObserver _browseNavigation = BrowseNavigationObserver();
  late final PluginPageRoutes _pluginPageRoutes;
  late bool _showOobe;
  late final AppLifecycleListener _playbackLifecycle;
  late final LanRemoteController _remote;
  late final DesktopLyricsController _desktopLyrics;
  ConsoleWindowController? _consoleWindow;
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>(
    debugLabel: 'lazer-root-navigator',
  );
  Future<void> _pluginPermissionQueue = Future<void>.value();
  bool _restartDialogOpen = false;

  _RootUiSignature get _rootUiSignature => (
    _state.accentSeed,
    _state.themeMode,
    _state.language.locale,
    _state.scrollRetention,
    _state.scrollAcceleration,
    _state.surface,
    _state.autoDpiScale,
    _state.dpiScale,
    _state.deviceIsTelevision,
    _state.showFrameStats,
    _state.fontPreferences,
    _state.pluginSkinRevision,
    _state.activeThemeId,
    _state.layoutStyle,
    _state.uiMode,
    _state.titleBarStyle,
    _state.cornerFollowsTheme,
    _state.cornerPx,
    _state.capsuleCornerSource,
    _state.capsuleCornerPx,
    _state.navBarCornerSource,
    _state.navBarCornerPx,
  );

  @override
  void initState() {
    super.initState();
    _rootUi = _rootUiSignature;
    _showOobe = widget.showOobe;
    _pluginPageRoutes = PluginPageRoutes(
      _state,
      showingWelcomeAtRoot: () => _showOobe,
    );
    _state.pluginManager.pageNavigation = _pluginPageRoutes;
    _activeErrorPresenter = UncaughtErrorPresenter(_navigatorKey);
    _state.pluginManager.onPermissionRequest = _requestPluginPermission;
    _state.pluginManager.addListener(_onPluginManagerChanged);
    _state.addListener(_onRootUiChanged);
    if (_state.startupSkinNeedsRuntime) {
      // Older installs saved the chosen plugin skin's ID without its colors.
      // Mount the navigator so plugin prompts work while its first skin loads.
      WidgetsBinding.instance.deferFirstFrame();
      _legacySkinDeadline = Timer(_startupDeadline, _releaseSkinFrame);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _legacySkinDeadline != null) {
          unawaited(_loadLegacySkin());
        }
      });
    }
    _playbackLifecycle = AppLifecycleListener(
      onResume: _state.synchronizePlaybackAfterResume,
      // A mobile app can be killed from the background without another frame.
      // Flush the queue index and the listening session while the process is
      // still alive; onPause covers the same window on platforms that only
      // report pause.
      onPause: () => unawaited(_state.flushPersistence()),
      onHide: () => unawaited(_state.flushPersistence()),
      onDetach: () => unawaited(_state.flushPersistence()),
    );
    // A fresh install has no music connection until a plugin is added, so the
    // first launch also picks up whatever already sits in the music folder.
    unawaited(
      _state.bootstrap().then(
        (_) => autoScanLocalMusicOnce(_state.localLibrary),
      ),
    );
    _desktopLyrics = DesktopLyricsController(_state);
    // 退出时先把悬浮歌词窗口收干净，再关主窗口（见 AppSystemTray.beforeExit）。
    AppSystemTray.beforeExit = () async {
      _desktopLyrics.dispose();
      await _desktopLyrics.closed;
    };
    if (supportsConsoleWindow) _consoleWindow = ConsoleWindowController(_state);
    _remote = LanRemoteController(_state);
    unawaited(_remote.initialize());
    unawaited(AppSystemTray.instance.initialize(_state));
  }

  Future<void> _loadLegacySkin() async {
    try {
      await _state.pluginManager.restore();
    } catch (error) {
      AppLog.shared.record(
        'startup: could not restore the selected skin: $error',
      );
    } finally {
      if (mounted && _legacySkinDeadline != null) {
        setState(() => _rootUi = _rootUiSignature);
        _releaseSkinFrame();
      }
    }
  }

  void _releaseSkinFrame() {
    if (_legacySkinDeadline == null) return;
    _legacySkinDeadline!.cancel();
    _legacySkinDeadline = null;
    WidgetsBinding.instance.allowFirstFrame();
  }

  /// Tells the user once when a plugin exhausted its automatic VM restarts.
  ///
  /// The manager exposes the notice instead of showing UI itself: the shell
  /// owns the navigator, and taking it here means a plugin that keeps failing
  /// after the dialog opened cannot queue a second one behind it.
  void _onPluginManagerChanged() {
    if (!mounted || _restartDialogOpen) return;
    final String? id = _state.pluginManager.acknowledgeRestartFailure();
    if (id == null) return;
    final String name =
        _state.pluginManager.plugins
            .where((plugin) => plugin.manifest.id == id)
            .map((plugin) => plugin.manifest.name)
            .firstOrNull ??
        id;
    unawaited(_showRestartFailureDialog(name));
  }

  Future<void> _showRestartFailureDialog(String name) async {
    _restartDialogOpen = true;
    try {
      final BuildContext? context = _navigatorKey.currentContext;
      if (!mounted || context == null || !context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.tr('插件自动重启失败')),
          content: Text(
            dialogContext
                .tr('插件「{name}」连续两次自动重启失败，已停止运行。请关闭应用后重新打开。')
                .replaceAll('{name}', name),
          ),
          actions: <Widget>[
            FilledButton(
              key: const ValueKey('plugin-restart-failure-dismiss'),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(dialogContext.tr('关闭')),
            ),
          ],
        ),
      );
    } catch (error, stack) {
      AppLog.shared.record('plugin restart dialog: $error\n$stack');
    } finally {
      _restartDialogOpen = false;
    }
  }

  void _onRootUiChanged() {
    if (!mounted) return;
    final _RootUiSignature next = _rootUiSignature;
    if (next == _rootUi) return;
    _rootUi = next;
    if (_legacySkinDeadline != null &&
        _state.activeTheme.id == _state.activeThemeId) {
      scheduleMicrotask(_releaseSkinFrame);
    }
    // Pages report state from initState/build (the library starting its play
    // record fetch is one example). Calling setState on the root while the
    // framework is already building throws; take that report on the frame
    // that is already running instead.
    final SchedulerPhase phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_rootRebuildScheduled) return;
      _rootRebuildScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _rootRebuildScheduled = false;
        if (mounted) setState(() {});
      });
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _releaseSkinFrame();
    AppSystemTray.instance.dispose();
    _playbackLifecycle.dispose();
    _desktopLyrics.dispose();
    _consoleWindow?.dispose();
    _remote.dispose();
    _browseNavigation.dispose();
    if (identical(_state.pluginManager.pageNavigation, _pluginPageRoutes)) {
      _state.pluginManager.pageNavigation = null;
    }
    if (AppSystemTray.beforeExit != null) AppSystemTray.beforeExit = null;
    _state.removeListener(_onRootUiChanged);
    _state.pluginManager.removeListener(_onPluginManagerChanged);
    _state.pluginManager.onPermissionRequest = null;
    if (identical(_activeErrorPresenter?.navigatorKey, _navigatorKey)) {
      _activeErrorPresenter = null;
    }
    widget.media.close();
    widget.discord?.dispose();
    widget.session?.close();
    _state.dispose();
    widget.audio.dispose();
    super.dispose();
  }

  Future<bool> _requestPluginPermission(
    InstalledPlugin plugin,
    String permission,
  ) {
    final result = Completer<bool>();
    _pluginPermissionQueue = _pluginPermissionQueue.then((_) async {
      try {
        if (!mounted) {
          result.complete(false);
          return;
        }
        final context = _navigatorKey.currentContext;
        if (context == null) {
          result.complete(false);
          return;
        }
        if (!mounted || !context.mounted) {
          result.complete(false);
          return;
        }
        final (title, description) = _pluginPermissionCopy(
          context,
          plugin,
          permission,
        );
        if (!mounted || !context.mounted) {
          result.complete(false);
          return;
        }
        _releaseSkinFrame();
        var responded = false;
        final granted = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) {
            void respond(bool allow) {
              // A popped dialog stays mounted during its reverse animation,
              // while the queue may already be showing the next permission.
              if (responded ||
                  !mounted ||
                  !dialogContext.mounted ||
                  ModalRoute.of(dialogContext)?.isCurrent != true) {
                return;
              }
              responded = true;
              Navigator.of(dialogContext).pop(allow);
            }

            return AlertDialog(
              title: Text(title),
              content: SingleChildScrollView(child: Text(description)),
              actions: [
                TextButton(
                  onPressed: () => respond(false),
                  child: Text(dialogContext.tr('拒绝')),
                ),
                FilledButton(
                  onPressed: () => respond(true),
                  child: Text(dialogContext.tr('允许')),
                ),
              ],
            );
          },
        );
        result.complete(granted == true);
      } catch (_) {
        result.complete(false);
      }
    });
    return result.future;
  }

  (String, String) _pluginPermissionCopy(
    BuildContext context,
    InstalledPlugin plugin,
    String permission,
  ) {
    final manifest = plugin.manifest;
    if (permission.startsWith('endpoint:')) {
      final duration = context.tr('授权仅对本次插件运行有效。');
      return (
        context.tr('允许插件访问服务器？'),
        '${manifest.name}\n\n${permission.substring(9)}\n\n$duration',
      );
    }
    switch (permission) {
      case 'data.native_audio':
        return (
          context.tr('允许插件读取原生音频诊断？'),
          context
              .tr('插件「{name}」请求读取音频格式、输出路径、缓冲指标和设备名称；不会获得文件路径、设备句柄或修改音频设备。')
              .replaceAll('{name}', manifest.name),
        );
      case 'data.native_control':
        return (
          context.tr('允许插件控制桌面歌词？'),
          context
              .tr('插件「{name}」请求读取和修改悬浮歌词、桌面歌词的启用状态、锁定状态和显示行数。可在插件详情中随时撤销。')
              .replaceAll('{name}', manifest.name),
        );
      case 'data.library':
        return (
          context.tr('允许插件读取音乐库？'),
          context
              .tr('插件「{name}」请求读取歌单内容、搜索音乐库并播放选定歌曲。可在插件详情中随时撤销。')
              .replaceAll('{name}', manifest.name),
        );
      case 'data.profile':
        return (
          context.tr('允许插件读取账号资料？'),
          context
              .tr('插件「{name}」请求读取已连接平台、账号 ID、昵称和头像；不会获得密码、Cookie 或登录令牌。')
              .replaceAll('{name}', manifest.name),
        );
      case 'data.history':
        return (
          context.tr('允许插件读取收听记录？'),
          context
              .tr('插件「{name}」请求读取最近播放、播放次数和本机收听时长。可在插件详情中随时撤销。')
              .replaceAll('{name}', manifest.name),
        );
      case 'network':
        return (
          context.tr('允许插件访问网络？'),
          context
              .tr('插件「{name}」请求访问以下 HTTPS 域名：\n{values}')
              .replaceAll('{name}', manifest.name)
              .replaceAll('{values}', manifest.domains.join('\n')),
        );
      case 'socket':
        return (
          context.tr('允许插件建立 Socket 连接？'),
          context
              .tr('插件「{name}」请求连接以下主机：\n{values}')
              .replaceAll('{name}', manifest.name)
              .replaceAll(
                '{values}',
                (manifest.socketDomains.isEmpty
                        ? manifest.domains
                        : manifest.socketDomains)
                    .join('\n'),
              ),
        );
      case 'socketServer':
        return (
          context.tr('允许插件监听 Socket 服务？'),
          context
              .tr('插件「{name}」请求监听以下地址：\n{values}')
              .replaceAll('{name}', manifest.name)
              .replaceAll('{values}', manifest.socketServerBindings.join('\n')),
        );
      case 'websocket':
        return (
          context.tr('允许插件连接 WebSocket？'),
          context
              .tr('插件「{name}」请求连接以下 WebSocket 域名：\n{values}')
              .replaceAll('{name}', manifest.name)
              .replaceAll('{values}', manifest.websocketDomains.join('\n')),
        );
      case 'websocketServer':
        return (
          context.tr('允许插件作为 WebSocket 服务端？'),
          context
              .tr('插件「{name}」请求监听以下地址：\n{values}')
              .replaceAll('{name}', manifest.name)
              .replaceAll(
                '{values}',
                manifest.websocketServerBindings.join('\n'),
              ),
        );
      case 'filesystem':
        return (
          context.tr('允许插件管理文件？'),
          context
              .tr('插件「{name}」请求在自己的文件沙箱中读写文件。')
              .replaceAll('{name}', manifest.name),
        );
      default:
        return (
          context.tr('允许插件使用额外权限？'),
          context.tr('插件「{name}」请求使用额外权限。').replaceAll('{name}', manifest.name),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    // The 配色 setting can seed the whole scheme from the current cover or a
    // colour the listener picked.
    final Color? seed = _state.accentSeed;
    final LazerThemeTokens ui = _state.pluginTheme ?? LazerThemeTokens.apple;
    final double cornerScale = AppleShape.resolve(
      followTheme: _state.cornerFollowsTheme,
      customPx: _state.cornerPx,
      theme: ui,
    );
    // 窗口胶囊与移动端底边栏是「满圆 = 自身高度一半」的玻璃药丸，各自有
    // 跟随主题 / 跟随全局 / 手动设置三档。
    // 「跟随全局」用的就是设置页「圆角大小」显示的那个 px 数，不再乘任何系数 ——
    // 全局 6 px，胶囊和底边栏就都是 6 px。
    final double globalCornerPx = AppleShape.cardPxFor(
      followTheme: _state.cornerFollowsTheme,
      customPx: _state.cornerPx,
      theme: ui,
    );
    final double capsulePx = AppleShape.resolvePartPx(
      source: _state.capsuleCornerSource,
      customPx: _state.capsuleCornerPx,
      maxPx: AppleShape.capsulePxMax,
      themeScale: ui.cornerScale,
      globalPx: globalCornerPx,
      themePx: ui.capsuleRadius,
    );
    final double navBarPx = AppleShape.resolvePartPx(
      source: _state.navBarCornerSource,
      customPx: _state.navBarCornerPx,
      maxPx: AppleShape.navBarPxMax,
      themeScale: ui.cornerScale,
      globalPx: globalCornerPx,
      themePx: ui.navBarRadius,
    );
    return LanRemoteScope(
      controller: _remote,
      child: InteractionFeedback(
        feedback: _state.feedback,
        child: MaterialApp(
          showSemanticsDebugger: false,
          title: 'Lazer',
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          navigatorObservers: [_browseNavigation, _pluginPageRoutes],
          themeAnimationCurve: const AppleSpringCurve(),
          // Skin data arrives asynchronously. A same-frame reload must not
          // animate the whole semantics tree for the default 200 ms.
          themeAnimationDuration: Duration.zero,
          // One Apple surface theme drives the custom window frame, root
          // dialogs and the adaptive shell. Pages refine their local player
          // theme where Apple Music intentionally switches to a dark canvas.
          theme: buildAppleTheme(
            brightness: Brightness.light,
            seedAccent: seed,
            fonts: _state.fontPreferences,
            ui: ui,
            cornerScale: cornerScale,
          ),
          darkTheme: buildAppleTheme(
            brightness: Brightness.dark,
            seedAccent: seed,
            fonts: _state.fontPreferences,
            ui: ui,
            cornerScale: cornerScale,
          ),
          themeMode: _state.themeMode,
          locale: _state.language.locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          localeListResolutionCallback: (locales, _) =>
              AppLocalizations.resolveLocales(locales),
          scrollBehavior: AppScrollBehavior(
            retention: _state.scrollRetention,
            acceleration: _state.scrollAcceleration,
          ),
          // The whole interface — custom title bar included — is drawn at the
          // resolved DPI scale, so the window frame and the pages agree. The car
          // profile additionally rooms out the framework's own tap targets.
          // WindowFrame is a pass-through off desktop: the system frame (and the
          // plain MaterialApp) stays as it was there.
          builder: (context, child) => Stack(
            fit: StackFit.expand,
            children: <Widget>[
              WindowsBackdrop(
                state: _state,
                child: UiScaling(
                  state: _state,
                  child: AdaptiveAppTheme(
                    state: _state,
                    child: CarMetrics(
                      // AppleShape 必须在 WindowFrame **外面**：
                      // Inline 标题栏那颗玻璃胶囊是 WindowFrame 自己画的，它一旦
                      // 在 provider 里侧就查不到 AppleShape，圆角会永远回落到满圆
                      // 20 px —— 设置页显示 0 px、药丸却还是全圆，看起来就是
                      // 「圆角强度调了没用」。放大一层之后，框架、页面、底边栏
                      // 读到的是同一份圆角。
                      child: AppleShape(
                        scale: AppleShape.resolve(
                          followTheme: _state.cornerFollowsTheme,
                          customPx: _state.cornerPx,
                          theme: LazerThemeTokens.of(context),
                        ),
                        cardPx: _state.cornerPx,
                        manual: !_state.cornerFollowsTheme,
                        capsulePx: capsulePx,
                        navBarPx: navBarPx,
                        child: WindowFrame(
                          enabled: widget.windowFrameEnabled,
                          state: _state,
                          navigatorKey: _navigatorKey,
                          child: Builder(
                            builder: (context) => Theme(
                              data: Theme.of(context).copyWith(
                                scaffoldBackgroundColor: Colors.transparent,
                              ),
                              child: SharedBrowseBackground(
                                state: _state,
                                navigation: _browseNavigation,
                                // Pages consume the frame's safe inset
                                // themselves. The desktop rail extends into the
                                // Inline row; reserving it for the whole
                                // Navigator would push both the logo and page
                                // padding down a second time.
                                child: PlaybackErrorHost(
                                  state: _state,
                                  navigatorKey: _navigatorKey,
                                  child: child!,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (_state.showFrameStats) const FrameStatsOverlay(),
            ],
          ),
          home: MediaShortcutListener(
            state: _state,
            child: _showOobe
                ? OobePage(
                    initialThemeMode: _state.themeMode,
                    onThemeModeChanged: _state.setThemeMode,
                    onFinished: () => setState(() => _showOobe = false),
                  )
                : _state.deviceIsWatch
                ? WatchShell(state: _state, round: _state.deviceIsRoundWatch)
                : AppShell(
                    key: const ValueKey('app-shell'),
                    state: _state,
                    autoCheckUpdates: true,
                    categorizedSettings: true,
                  ),
          ),
        ),
      ),
    );
  }
}

/// The smallest usable surface when start-up failed before the real app existed.
///
/// It cannot use `AppState`, the localisation tables or the Apple theme: those
/// are provided by the very bootstrap that failed. It still has to say what
/// happened and where the log is, instead of showing an empty window.
class _StartupFailureApp extends StatelessWidget {
  const _StartupFailureApp({required this.error});

  final String error;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      showSemanticsDebugger: false,
      debugShowCheckedModeBanner: false,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        AppLocalizations.delegate,
      ],
      home: Scaffold(
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Icon(Icons.error_outline_rounded, size: 44),
                const SizedBox(height: 16),
                // The localisation tables load from the asset bundle and do not
                // need the app state, so the fallback screen can still speak the
                // user's language even though start-up failed.
                const TrText(
                  'Lazer 启动失败 / Lazer could not start',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                const TrText(
                  '请重新启动应用。如果问题持续，请在设置中导出诊断日志。',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 18),
                SelectableText(
                  error,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
