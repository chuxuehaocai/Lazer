import '../widgets/build_safe_state.dart';
import '../widgets/spring_buttons.dart';
import '../storage/app_storage.dart';
import '../storage/storage_settings.dart';
import 'dart:async';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/system_http.dart';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../animation/apple_modal.dart';
import '../animation/apple_spring.dart';

import '../audio/audio_device_report.dart';
import '../cache/playback_cache_settings.dart';
import '../data/audio_quality.dart';
import '../data/track_transition.dart';
import '../diagnostics/build_info.dart';
import '../diagnostics/console_window.dart';
import '../diagnostics/app_log.dart';
import '../diagnostics/export_logs.dart';
import '../downloads/download_queue_sheet.dart';
import '../easter_egg/still_alive_page.dart';
import '../l10n/app_language.dart';
import '../l10n/app_localizations.dart';
import '../scrolling/scroll_motion.dart';
import '../state/app_state.dart';
import '../lyrics/spacing.dart';
import '../state/ui_preferences.dart';
import '../theme/apple_design.dart';
import '../widgets/accessible_controls.dart';
import '../widgets/apple_ui.dart';
import '../widgets/hifi_settings_section.dart';
import '../widgets/settings_detail.dart';
import '../widgets/settings_choice.dart';
import '../widgets/settings_row.dart';
import '../widgets/text_input_dialog.dart';
import '../widgets/window_chrome.dart';
import '../tv/tv_mode.dart';
import '../tv/lan_remote.dart';
import '../updates/open_external.dart';
import '../updates/update_checker.dart';
import '../updates/update_dialog.dart';
import '../utils/background_image.dart';
import '../utils/byte_format.dart';
import '../widgets/ui_scaling.dart';
import '../widgets/windows_backdrop.dart';
import 'login.dart';
import 'widgets.dart';
import 'lyrics_cache_settings.dart';
import 'font_settings_page.dart';
import 'shortcut_settings_page.dart';
import 'scheduled_pause_settings.dart';
import '../widgets/music_provider_badge.dart';
import 'plugin_manager_page.dart';
import 'plugin_settings.dart';
import 'developer_console_page.dart';
import 'custom_image_backdrop.dart';
import 'web_egress_settings.dart';
import '../theme/shape_scale.dart';
import '../theme/lazer_theme.dart';

// Preferences may have been restored from another platform. Keep a portable
// theme fallback selected rather than an unavailable dropdown entry.
AppBackgroundMode _availableBackgroundMode(AppBackgroundMode mode) =>
    mode == AppBackgroundMode.windowsMica && !supportsWindowsMica
    ? AppBackgroundMode.off
    : mode;

/// 设置页显示的圆角数值（px）：跟随主题时是皮肤自己的卡片圆角，
/// 自行调节时是用户的滑块 —— 显示的必须是真正生效的那个数。
double _cornerPx(AppState state, BuildContext context) => AppleShape.cardPxFor(
  followTheme: state.cornerFollowsTheme,
  customPx: state.cornerPx,
  theme: LazerThemeTokens.of(context),
);

/// 两个「玻璃药丸」部件的圆角显示值。
enum _CornerPart { capsule, navBar }

/// 药丸部件真正生效的圆角（px）。
///
/// 和卡片一样：跟随某一来源时显示那个来源算出的数，手动时显示用户滑块。
/// 「跟随全局」用的是上面那行「圆角大小」显示的同一个数，不做任何换算 ——
/// 全局 6 px，胶囊和底边栏的读数就都是 6 px。
double _partPx(
  AppState state,
  BuildContext context, {
  required _CornerPart part,
}) {
  final LazerThemeTokens ui = LazerThemeTokens.of(context);
  final double globalPx = AppleShape.cardPxFor(
    followTheme: state.cornerFollowsTheme,
    customPx: state.cornerPx,
    theme: ui,
  );
  return AppleShape.partPxFor(
    source: part == _CornerPart.capsule
        ? state.capsuleCornerSource
        : state.navBarCornerSource,
    customPx: part == _CornerPart.capsule
        ? state.capsuleCornerPx
        : state.navBarCornerPx,
    maxPx: part == _CornerPart.capsule
        ? AppleShape.capsulePxMax
        : AppleShape.navBarPxMax,
    themeScale: ui.cornerScale,
    globalPx: globalPx,
    themePx: part == _CornerPart.capsule ? ui.capsuleRadius : ui.navBarRadius,
  );
}

/// 「（主题）」「（全局）」这类后缀：只在跟随来源时出现，手动时留空。
String _partSuffix(CornerSource source) => switch (source) {
  CornerSource.theme => '（主题）',
  CornerSource.global => '（全局）',
  CornerSource.manual => '',
};

/// 设置页正文的顶部内距。
///
/// Inline 标题栏把胶囊浮在页面之上，而设置页是导航栈最底下那一页
/// （`canPop()` 为 false），[SettingsDetailScaffold.topInsetOf] 对它答 0，
/// 大标题就会从胶囊底下钻出来。这里按胶囊底边兜底：内容从胶囊下面 12 px 开始。
/// 经典标题栏本来就有自己的一条横带，不加任何额外空隙。
double _settingsBodyTopPadding(BuildContext context, double bodyTopInset) {
  final double base =
      8 + bodyTopInset + SettingsDetailScaffold.topInsetOf(context);
  final bool inline = WindowChromeScope.maybeLayoutOf(context)?.inline == true;
  if (!inline) return base;
  final double belowCapsule = kWindowChromeHeight + 12;
  return base > belowCapsule ? base : belowCapsule;
}

double _settingsTopInset(BuildContext context, double topInset) {
  if (topInset <= 0 ||
      WindowChromeScope.maybeLayoutOf(context)?.inline != true ||
      SettingsDetailHost.isEmbedded(context)) {
    return topInset;
  }
  // The settings overview has no back control. Its shell inset used to carry
  // the detail-page back region as well, leaving an oversized empty header in
  // Inline mode. Keep only the capsule's own band for the overview.
  final reduced = topInset - kPageBackControlSize;
  return reduced > 0 ? reduced : 0;
}

/// A single-column, inset-grouped Settings page, following the iOS Settings
/// information architecture rather than a desktop form grid.
class AppSettingsPage extends StatelessWidget {
  const AppSettingsPage({
    super.key,
    required this.state,
    this.onOpenLocalMusic,
    this.backgroundImagePicker,
    this.categorized = false,
    this.topInset = 0,
  });

  final AppState state;
  final double topInset;

  /// Jumps to the local-music page from the download settings group.
  final VoidCallback? onOpenLocalMusic;

  /// Overrides the platform picture picker. Tests and platform forks can
  /// supply a stored file without opening a system dialog.
  final Future<String?> Function()? backgroundImagePicker;

  /// The shell uses the category landing page. Embedded callers retain the
  /// complete overview surface unless they explicitly opt into categories.
  final bool categorized;

  @override
  Widget build(BuildContext context) => SettingsDetailHost(
    // AppShell may retain the settings page while its AppState source is
    // replaced (for example when switching test variants or accounts). A
    // detail host owns local-history state, so it must not carry an open
    // subview into the new state instance.
    key: ObjectKey(state),
    compact: useCompactLayout(
      state.uiMode,
      MediaQuery.sizeOf(context).width,
      layoutStyle: state.layoutStyle,
    ),
    child: categorized
        ? _SettingsCategoryHome(
            state: state,
            topInset: topInset,
            onOpenLocalMusic: onOpenLocalMusic,
            backgroundImagePicker: backgroundImagePicker,
          )
        : _SettingsOverview(
            state: state,
            topInset: topInset,
            onOpenLocalMusic: onOpenLocalMusic,
            backgroundImagePicker: backgroundImagePicker,
          ),
  );
}

enum _SettingsCategory {
  interface,
  playback,
  lyrics,
  storage,
  interaction,
  performance,
  account,
  network,
  about,
}

extension _SettingsCategoryLabels on _SettingsCategory {
  // Call sites translate these source labels. Keep the declarations visible
  // to the coverage checker even though the text sinks receive variables.
  String get label => switch (this) {
    _SettingsCategory.interface => '界面与布局', // i18n:key
    _SettingsCategory.playback => '播放与滚动', // i18n:key
    _SettingsCategory.lyrics => '歌词', // i18n:key
    _SettingsCategory.storage => '存储与下载', // i18n:key
    _SettingsCategory.interaction => '交互与快捷键', // i18n:key
    _SettingsCategory.performance => '性能与调试', // i18n:key
    _SettingsCategory.account => '账户与扩展', // i18n:key
    _SettingsCategory.network => '网络代理', // i18n:key
    _SettingsCategory.about => '关于 Lazer', // i18n:key
  };

  String get detail => switch (this) {
    _SettingsCategory.interface => '布局、字体、主题和背景', // i18n:key
    _SettingsCategory.playback => '音质、切歌衔接和滚动手感', // i18n:key
    _SettingsCategory.lyrics => '歌词显示、间距和歌词窗口', // i18n:key
    _SettingsCategory.storage => '本地音乐、缓存和下载任务', // i18n:key
    _SettingsCategory.interaction => '震动、返回行为和快捷键', // i18n:key
    _SettingsCategory.performance => '动画、开发者控制台和诊断', // i18n:key
    _SettingsCategory.account => '登录、平台连接和插件', // i18n:key
    _SettingsCategory.network =>
      kIsWeb
          ? 'Web 客户端 IP 所属国家或地区' // i18n:key
          : '直连、系统代理与自定义端点', // i18n:key
    _SettingsCategory.about => '版本、更新、日志和开源信息', // i18n:key
  };

  IconData get icon => switch (this) {
    _SettingsCategory.interface => Icons.dashboard_customize_outlined,
    _SettingsCategory.playback => Icons.play_circle_outline_rounded,
    _SettingsCategory.lyrics => Icons.lyrics_outlined,
    _SettingsCategory.storage => Icons.folder_open_outlined,
    _SettingsCategory.interaction => Icons.touch_app_outlined,
    _SettingsCategory.performance => Icons.speed_outlined,
    _SettingsCategory.account => Icons.account_circle_outlined,
    _SettingsCategory.network => Icons.lan_outlined,
    _SettingsCategory.about => Icons.info_outline_rounded,
  };
}

class _SettingsCategoryHome extends StatelessWidget {
  const _SettingsCategoryHome({
    required this.state,
    this.topInset = 0,
    this.onOpenLocalMusic,
    this.backgroundImagePicker,
  });

  final AppState state;
  final double topInset;
  final VoidCallback? onOpenLocalMusic;
  final Future<String?> Function()? backgroundImagePicker;

  void _open(BuildContext context, _SettingsCategory category) {
    SettingsDetailHost.open(
      context,
      page: (_) => _SettingsCategoryScaffold(
        category: category,
        state: state,
        onOpenLocalMusic: onOpenLocalMusic,
        backgroundImagePicker: backgroundImagePicker,
      ),
      view: (_) => _SettingsCategoryScaffold(
        category: category,
        state: state,
        onOpenLocalMusic: onOpenLocalMusic,
        backgroundImagePicker: backgroundImagePicker,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final double inset = pageInset(context);
    final bool compact = compactBrowsePresentation(context);
    final double bodyTopInset = _settingsTopInset(context, topInset);
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: compact ? 760 : 980),
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            inset,
            _settingsBodyTopPadding(context, bodyTopInset),
            inset,
            36 + MediaQuery.paddingOf(context).bottom,
          ),
          children: <Widget>[
            ApplePageTitle(
              title: '设置',
              subtitle: compact ? '按分类整理常用选项，减少滚动和查找。' : null,
              padding: const EdgeInsets.fromLTRB(0, 12, 0, 20),
            ),
            LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                final bool twoColumns = constraints.maxWidth >= 560;
                final double width = twoColumns
                    ? (constraints.maxWidth - 12) / 2
                    : constraints.maxWidth;
                return Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: <Widget>[
                    for (final _SettingsCategory category
                        in _SettingsCategory.values)
                      // 关于 gets its own full-width row below the grid: the
                      // category count is odd, so leaving it here would pair it
                      // with empty space and turn a readable list into a ragged
                      // last row.
                      if (category != _SettingsCategory.about)
                        SizedBox(
                          width: width,
                          child: AppleGroupedCard(
                            margin: EdgeInsets.zero,
                            child: TvFocusHighlight(
                              borderRadius: BorderRadius.circular(
                                12 * AppleShape.scaleOf(context),
                              ),
                              child: AppleListTile(
                                minHeight: compact
                                    ? (twoColumns ? 88 : 76)
                                    : (twoColumns ? 96 : 80),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 12,
                                ),
                                leading: AppleIconTile(
                                  icon: category.icon,
                                  color: apple.accent,
                                ),
                                title: context.tr(category.label),
                                subtitle: context.tr(category.detail),
                                trailing: const Icon(
                                  Icons.chevron_right_rounded,
                                ),
                                onTap: () => _open(context, category),
                              ),
                            ),
                          ),
                        ),
                  ],
                );
              },
            ),
            const SizedBox(height: 14),
            // The grid above holds the eight browsing categories; 关于 takes the
            // full card width so it reads as the page's closing row.
            AppleGroupedCard(
              margin: EdgeInsets.zero,
              child: AppleListTile(
                key: const ValueKey('open-about-lazer'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                minHeight: 72,
                leading: AppleIconTile(
                  icon: _SettingsCategory.about.icon,
                  color: apple.accent,
                ),
                title: context.tr(_SettingsCategory.about.label),
                subtitle: context.tr(_SettingsCategory.about.detail),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _open(context, _SettingsCategory.about),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingsCategoryScaffold extends StatelessWidget {
  const _SettingsCategoryScaffold({
    required this.category,
    required this.state,
    this.onOpenLocalMusic,
    this.backgroundImagePicker,
  });

  final _SettingsCategory category;
  final AppState state;
  final VoidCallback? onOpenLocalMusic;
  final Future<String?> Function()? backgroundImagePicker;

  @override
  Widget build(BuildContext context) => SettingsDetailScaffold(
    title: category.label,
    child: _SettingsOverview(
      category: category,
      state: state,
      onOpenLocalMusic: onOpenLocalMusic,
      backgroundImagePicker: backgroundImagePicker,
    ),
  );
}

class _SettingsOverview extends StatelessWidget {
  const _SettingsOverview({
    this.category,
    required this.state,
    this.topInset = 0,
    this.onOpenLocalMusic,
    this.backgroundImagePicker,
  });
  final _SettingsCategory? category;
  final AppState state;
  final double topInset;
  final VoidCallback? onOpenLocalMusic;
  final Future<String?> Function()? backgroundImagePicker;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    // Category pages can be pushed as their own route on compact layouts.
    // That route is not inside the shell's rebuild, so without listening here
    // a slider, button or dropdown updated the state but the visible row kept
    // the value it was built with.
    animation: state,
    builder: (BuildContext context, Widget? _) => _buildBody(context),
  );

  Widget _buildBody(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final double minScale = UiMetrics.minScaleOf(context);
    final double shownScale = UiMetrics.scaleOf(context);
    final bool car = UiMetrics.carOf(context);
    final displayRefresh = View.of(context).display.refreshRate;
    final frameBudget =
        1000 /
        (displayRefresh.isFinite && displayRefresh > 0 ? displayRefresh : 60);
    final double inset = pageInset(context);
    final double bodyTopInset = _settingsTopInset(context, topInset);
    bool show(_SettingsCategory value) => category == null || category == value;
    // The desktop player bar already has a volume control; the phone layout has
    // no persistent transport, so settings is the only place to reach it. Keyed
    // to the layout rather than the platform so a narrow desktop window shows
    // the same row it would on a phone.
    final bool showAppVolume = compactBrowsePresentation(context);
    final String pageTitle = category?.label ?? '设置';
    final String pageSubtitle = category?.detail ?? '外观、界面和账户。'; // i18n:key
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListView(
          key: const PageStorageKey('settings-overview-scroll'),
          padding: EdgeInsets.fromLTRB(
            inset,
            _settingsBodyTopPadding(context, bodyTopInset),
            inset,
            36 + MediaQuery.paddingOf(context).bottom,
          ),
          children: <Widget>[
            Column(
              children: <Widget>[
                ApplePageTitle(
                  title: pageTitle,
                  subtitle: pageSubtitle,
                  padding: EdgeInsets.fromLTRB(0, 12, 0, 20),
                ),
                if (show(_SettingsCategory.interface)) ...[
                  const _AppSectionLabel('界面'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        AppleListTile(
                          padding: SettingsSpacing.rowPadding,
                          minHeight: SettingsSpacing.rowMinHeight,
                          key: const ValueKey('open-font-settings'),
                          title: context.tr('字体自定义'),
                          subtitle: context.tr(
                            '选择 MiSans、系统或导入字体，调节文字与歌词大小和粗细',
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => SettingsDetailHost.open(
                            context,
                            page: (_) => FontSettingsPage(state: state),
                            view: (_) => FontSettingsView(state: state),
                          ),
                        ),
                        _AppSettingRow(
                          label: '配色',
                          subtitle: state.paletteMode.detail,
                          trailing: SettingsChoice<AppPaletteMode>(
                            key: ValueKey<AppPaletteMode>(state.paletteMode),
                            value: state.paletteMode,
                            items: <DropdownMenuItem<AppPaletteMode>>[
                              for (final AppPaletteMode mode
                                  in AppPaletteMode.values)
                                DropdownMenuItem<AppPaletteMode>(
                                  value: mode,
                                  child: TrText(mode.label),
                                ),
                            ],
                            onChanged: (AppPaletteMode? value) {
                              if (value == null) return;
                              unawaited(state.setAppPalette(value));
                              if (value == AppPaletteMode.custom &&
                                  state.accentColor == null) {
                                unawaited(_pickAppAccent(context, state));
                              }
                            },
                          ),
                        ),
                        if (state.paletteMode == AppPaletteMode.custom)
                          _AppSettingRow(
                            label: '强调色',
                            subtitle: '点按色块挑选主题强调色',
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Text(
                                  _accentHex(
                                    state.accentColor ?? AppleColors.musicRed,
                                  ),
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: apple.secondaryLabel,
                                    fontFeatures: const <FontFeature>[
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 10),
                                _AppAccentSwatch(
                                  key: const ValueKey('accent-swatch'),
                                  color:
                                      state.accentColor ?? AppleColors.musicRed,
                                  onTap: () =>
                                      unawaited(_pickAppAccent(context, state)),
                                ),
                              ],
                            ),
                          ),
                        _AppSettingRow(
                          key: const ValueKey('layout-style-setting'),
                          label: '布局样式',
                          subtitle: state.layoutStyle.detail,
                          trailing: SettingsChoice<AppLayoutStyle>(
                            key: ValueKey<AppLayoutStyle>(state.layoutStyle),
                            value: state.layoutStyle,
                            items: <DropdownMenuItem<AppLayoutStyle>>[
                              for (final AppLayoutStyle style
                                  in AppLayoutStyle.values)
                                DropdownMenuItem<AppLayoutStyle>(
                                  value: style,
                                  child: TrText(style.label),
                                ),
                            ],
                            onChanged: (AppLayoutStyle? value) {
                              if (value != null) {
                                unawaited(state.setLayoutStyle(value));
                              }
                            },
                          ),
                        ),
                        if (!kIsWeb &&
                            defaultTargetPlatform == TargetPlatform.android)
                          _AppSwitchRow(
                            key: const ValueKey('android-status-bar-switch'),
                            label: '平板全屏沉浸',
                            subtitle: '隐藏系统状态栏，平板默认开启，也可手动切换',
                            value: state.androidStatusBarHidden,
                            onChanged: (bool value) => unawaited(
                              state.setAndroidStatusBarHidden(value),
                            ),
                          ),
                        if (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform == TargetPlatform.linux))
                          _AppSettingRow(
                            key: const ValueKey('title-bar-style'),
                            label: '标题栏样式',
                            subtitle: '内联窗口按钮或独立的经典标题栏，即时生效',
                            trailing: SettingsChoice<DesktopTitleBarStyle>(
                              value: state.titleBarStyle,
                              items: [
                                for (final style in DesktopTitleBarStyle.values)
                                  DropdownMenuItem(
                                    value: style,
                                    child: TrText(style.label),
                                  ),
                              ],
                              onChanged: (value) {
                                if (value != null) {
                                  unawaited(state.setTitleBarStyle(value));
                                }
                              },
                            ),
                          ),
                        if (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform ==
                                    TargetPlatform.linux)) ...<Widget>[
                          const _AppSectionLabel('窗口胶囊'),
                          _AppSwitchRow(
                            key: const ValueKey('window-chrome-blur-switch'),
                            label: '窗口胶囊模糊',
                            subtitle: '让胶囊与后方的页面融合，Inline 与经典标题栏共用这套材质',
                            value: state.windowChromeBlurEnabled,
                            onChanged: (bool value) => unawaited(
                              state.setWindowChromeBlurEnabled(value),
                            ),
                          ),
                          _AppSliderRow(
                            key: const ValueKey('window-chrome-blur-slider'),
                            label: '窗口胶囊模糊强度',
                            valueText: '${state.windowChromeBlur.round()} px',
                            subtitle: '数值越大，胶囊后方的背景越柔和',
                            value: state.windowChromeBlur,
                            min: kWindowChromeBlurMin,
                            max: kWindowChromeBlurMax,
                            divisions:
                                ((kWindowChromeBlurMax - kWindowChromeBlurMin) /
                                        2)
                                    .round(),
                            onChanged: state.windowChromeBlurEnabled
                                ? (double value) => unawaited(
                                    state.setWindowChromeBlur(value),
                                  )
                                : null,
                            action: SpringTextButton(
                              key: const ValueKey('window-chrome-blur-reset'),
                              onPressed: state.windowChromeBlurEnabled
                                  ? () => unawaited(
                                      state.setWindowChromeBlur(
                                        kWindowChromeBlurDefault,
                                      ),
                                    )
                                  : null,
                              child: const TrText('恢复默认'),
                            ),
                          ),
                          _AppSliderRow(
                            key: const ValueKey('window-chrome-opacity-slider'),
                            label: '窗口胶囊背景不透明度',
                            valueText:
                                '${(state.windowChromeOpacity * 100).round()}%',
                            subtitle: '只调整胶囊底色，不影响按钮与图标',
                            value: state.windowChromeOpacity,
                            min: kWindowChromeOpacityMin,
                            max: kWindowChromeOpacityMax,
                            divisions:
                                ((kWindowChromeOpacityMax -
                                            kWindowChromeOpacityMin) /
                                        .05)
                                    .round(),
                            onChanged: (double value) =>
                                unawaited(state.setWindowChromeOpacity(value)),
                            action: SpringTextButton(
                              key: const ValueKey(
                                'window-chrome-opacity-reset',
                              ),
                              onPressed: () => unawaited(
                                state.setWindowChromeOpacity(
                                  kWindowChromeOpacityDefault,
                                ),
                              ),
                              child: const TrText('恢复默认'),
                            ),
                          ),
                          _AppSwitchRow(
                            key: const ValueKey('window-chrome-color-switch'),
                            label: '自定义背景颜色',
                            subtitle: state.windowChromeColor == null
                                ? '关闭时胶囊底色跟随界面背景色（暗色为深蓝 #191C23，亮色为白）'
                                : '关闭后回到界面背景色',
                            value: state.windowChromeColor != null,
                            onChanged: (bool value) => unawaited(
                              state.setWindowChromeColor(
                                // Seed the palette with the colour it is
                                // already showing, so switching the option on
                                // does not repaint the capsule.
                                value
                                    ? AppleSemanticColors.of(context).background
                                    : null,
                              ),
                            ),
                          ),
                          if (state.windowChromeColor case final Color tint)
                            _AppSettingRow(
                              key: const ValueKey(
                                'window-chrome-color-setting',
                              ),
                              label: '窗口胶囊背景颜色',
                              subtitle: _accentHex(tint),
                              trailing: _AppAccentSwatch(
                                key: const ValueKey(
                                  'window-chrome-color-swatch',
                                ),
                                color: tint,
                                onTap: () async {
                                  final Color? chosen =
                                      await showAppleDialog<Color>(
                                        context: context,
                                        builder: (_) =>
                                            _AppAccentDialog(initial: tint),
                                      );
                                  if (chosen != null) {
                                    await state.setWindowChromeColor(chosen);
                                  }
                                },
                              ),
                            ),
                        ],
                        const LanRemoteSettings(),
                        _AppSliderRow(
                          key: const ValueKey('dpi-scale-slider'),
                          label: 'DPI 缩放',
                          valueText: '${(shownScale * 100).round()}%',
                          subtitle: state.autoDpiScale
                              ? '自动推算 · 拖动拉杆即改为手动'
                              : car
                              ? '车机形态已把界面放大到 ${(minScale * 100).round()}% 起'
                              : '按比例放大整块界面，适合高分屏',
                          value: shownScale.clamp(minScale, kDpiScaleMax),
                          min: minScale,
                          max: kDpiScaleMax,
                          divisions: ((kDpiScaleMax - minScale) / kDpiScaleStep)
                              .round(),
                          onChanged: (double value) =>
                              unawaited(state.setDpiScale(value)),
                          action: SpringTextButton(
                            key: const ValueKey('dpi-scale-reset'),
                            onPressed: () => unawaited(state.resetDpiScale()),
                            child: const TrText('恢复默认'),
                          ),
                        ),
                        _AppSwitchRow(
                          key: const ValueKey('auto-dpi-switch'),
                          label: '自动调节 DPI 缩放',
                          subtitle: '按窗口可用空间自动推算',
                          value: state.autoDpiScale,
                          onChanged: (bool value) =>
                              unawaited(state.setAutoDpiScale(value)),
                        ),
                        _AppSliderRow(
                          key: const ValueKey('animation-speed-slider'),
                          label: '动画速率',
                          valueText:
                              '${state.animationSpeed.toStringAsFixed(1)}×',
                          subtitle: '数值越大动画越快，作用于页面、播放页和其他弹簧过渡',
                          value: state.animationSpeed,
                          min: MotionTiming.minSpeed,
                          max: MotionTiming.maxSpeed,
                          divisions:
                              ((MotionTiming.maxSpeed - MotionTiming.minSpeed) /
                                      MotionTiming.step)
                                  .round(),
                          onChanged: (double value) =>
                              unawaited(state.setAnimationSpeed(value)),
                          action: SpringTextButton(
                            key: const ValueKey('animation-speed-reset'),
                            onPressed: () =>
                                unawaited(state.resetAnimationSpeed()),
                            child: const TrText('恢复默认'),
                          ),
                        ),
                        const _AppSectionLabel('底部胶囊栏'),
                        _AppSwitchRow(
                          key: const ValueKey('bottom-bar-blur-switch'),
                          label: '底部胶囊栏模糊',
                          subtitle: '让底部胶囊导航与后方背景融合',
                          value: state.bottomBarBlurEnabled,
                          onChanged: (bool value) =>
                              unawaited(state.setBottomBarBlurEnabled(value)),
                        ),
                        _AppSliderRow(
                          key: const ValueKey('bottom-bar-blur-slider'),
                          label: '底部胶囊栏模糊强度',
                          valueText: '${state.bottomBarBlur.round()} px',
                          subtitle: '数值越大，胶囊后方的背景越柔和',
                          value: state.bottomBarBlur,
                          min: kBottomBarBlurMin,
                          max: kBottomBarBlurMax,
                          divisions:
                              ((kBottomBarBlurMax - kBottomBarBlurMin) / 2)
                                  .round(),
                          onChanged: state.bottomBarBlurEnabled
                              ? (double value) =>
                                    unawaited(state.setBottomBarBlur(value))
                              : null,
                          action: SpringTextButton(
                            key: const ValueKey('bottom-bar-blur-reset'),
                            onPressed: state.bottomBarBlurEnabled
                                ? () => unawaited(
                                    state.setBottomBarBlur(
                                      kBottomBarBlurDefault,
                                    ),
                                  )
                                : null,
                            child: const TrText('恢复默认'),
                          ),
                        ),
                        const _AppSectionLabel('应用背景设置'),
                        _AppSettingRow(
                          label: '背景',
                          subtitle: _availableBackgroundMode(
                            state.backgroundMode,
                          ).detail,
                          trailing: SettingsChoice<AppBackgroundMode>(
                            key: const ValueKey('browse-background-mode'),
                            value: _availableBackgroundMode(
                              state.backgroundMode,
                            ),
                            items: <DropdownMenuItem<AppBackgroundMode>>[
                              for (final AppBackgroundMode mode
                                  in AppBackgroundMode.values.where(
                                    (mode) =>
                                        mode != AppBackgroundMode.windowsMica ||
                                        supportsWindowsMica,
                                  ))
                                DropdownMenuItem<AppBackgroundMode>(
                                  value: mode,
                                  child: TrText(mode.label),
                                ),
                            ],
                            onChanged: (AppBackgroundMode? value) {
                              if (value == null) return;
                              if (value == AppBackgroundMode.customImage &&
                                  state.backgroundImagePath == null) {
                                // Do not leave the app in custom-image mode
                                // when the picker is cancelled. The mode is
                                // switched after a file has been stored.
                                unawaited(
                                  _pickBackgroundImage(
                                    context,
                                    state,
                                    backgroundImagePicker,
                                  ),
                                );
                              } else {
                                unawaited(state.setAppBackground(value));
                              }
                            },
                          ),
                        ),
                        if (state.backgroundMode ==
                            AppBackgroundMode.customImage)
                          _AppSettingRow(
                            label: '背景图片',
                            subtitle: state.backgroundImagePath == null
                                ? '尚未选择图片，点按右侧选择'
                                : '已选择图片，可更换或移除',
                            trailing: Wrap(
                              spacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: <Widget>[
                                if (state.backgroundImagePath != null)
                                  SpringTextButton(
                                    key: const ValueKey(
                                      'background-image-clear',
                                    ),
                                    onPressed: () {
                                      final String? path =
                                          state.backgroundImagePath;
                                      unawaited(
                                        state.setAppBackgroundImage(null),
                                      );
                                      unawaited(
                                        state.setAppBackground(
                                          AppBackgroundMode.off,
                                        ),
                                      );
                                      unawaited(
                                        deleteCustomBackgroundImage(path),
                                      );
                                    },
                                    child: const TrText('移除'),
                                  ),
                                if (state.backgroundImagePath != null)
                                  SpringTextButton(
                                    key: const ValueKey(
                                      'background-image-position',
                                    ),
                                    onPressed: () => unawaited(
                                      _editBackgroundImageCrop(context, state),
                                    ),
                                    child: const TrText('调整位置'),
                                  ),
                                SpringOutlinedButton(
                                  key: const ValueKey('background-image-pick'),
                                  onPressed: () => unawaited(
                                    _pickBackgroundImage(
                                      context,
                                      state,
                                      backgroundImagePicker,
                                    ),
                                  ),
                                  child: Text(
                                    context.tr(
                                      state.backgroundImagePath == null
                                          ? '选择图片'
                                          : '更换',
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        _AppSliderRow(
                          key: const ValueKey('ui-alpha'),
                          label: '内容不透明度',
                          valueText: '${(state.uiAlpha * 100).round()}%',
                          subtitle: '调整文字、按钮与卡片的可见度，不影响背景',
                          value: state.uiAlpha.clamp(0.4, 1.0),
                          min: 0.4,
                          max: 1.0,
                          divisions: 12,
                          onChanged: (double value) =>
                              unawaited(state.setAppUiAlpha(value)),
                        ),
                        _BackgroundPreferences(state: state, player: false),
                        // The flowing canvas is the app's only continuously
                        // repainting surface, so its precision is the setting a
                        // struggling GPU needs. Both halves of it are shown —
                        // the mesh it draws and how often it redraws it — so the
                        // value is verifiable rather than a blind percentage.
                        if (state.backgroundMode ==
                                AppBackgroundMode.nowPlayingDynamic ||
                            state.backgroundMode ==
                                AppBackgroundMode.nowPlayingStatic)
                          _AppSliderRow(
                            key: const ValueKey('dynamic-background-quality'),
                            label: '动态背景渲染精度',
                            valueText:
                                '${(state.dynamicBackgroundQuality * 100).round()}%',
                            // One literal on purpose: the translation table matches
                            // it as a single pattern key.
                            subtitle: '降低精度可减少显卡负载，帧率单独设置',
                            value: state.dynamicBackgroundQuality,
                            min: kDynamicBackgroundQualityMin,
                            max: kDynamicBackgroundQualityMax,
                            divisions:
                                ((kDynamicBackgroundQualityMax -
                                            kDynamicBackgroundQualityMin) /
                                        kDynamicBackgroundQualityStep)
                                    .round(),
                            onChanged: (double value) => unawaited(
                              state.setDynamicBackgroundQuality(value),
                            ),
                            action: SpringTextButton(
                              key: const ValueKey(
                                'dynamic-background-quality-reset',
                              ),
                              onPressed: () => unawaited(
                                state.resetDynamicBackgroundQuality(),
                              ),
                              child: const TrText('恢复默认'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                // Theme and language sit on the same page as layout and
                // background now; the two categories were merged, so this block
                // keeps the interface guard.
                if (show(_SettingsCategory.interface)) ...[
                  const _AppSectionLabel('外观'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _AppSettingRow(
                          key: const ValueKey('theme-skin-setting'),
                          label: '主题风格',
                          subtitle: state.activeTheme.name,
                          trailing: SettingsChoice<String>(
                            key: ValueKey<String>(state.activeThemeId),
                            value: state.activeThemeId,
                            items: <DropdownMenuItem<String>>[
                              // 内置主题（Mio）+ 每个已启用主题插件提供的皮肤，
                              // 都在这一个列表里按名字排。启用插件本身不换皮。
                              for (final LazerThemeTokens theme
                                  in state.themeChoices)
                                DropdownMenuItem<String>(
                                  value: theme.id,
                                  child: TrText(theme.name),
                                ),
                            ],
                            onChanged: (String? value) {
                              if (value != null) {
                                unawaited(state.setActiveTheme(value));
                              }
                            },
                          ),
                        ),
                        _AppSettingRow(
                          label: '主题',
                          subtitle: switch (state.themeMode) {
                            ThemeMode.system => '跟随系统',
                            ThemeMode.light => '浅色',
                            ThemeMode.dark => '深色',
                          },
                          trailing: SettingsChoice<ThemeMode>(
                            key: ValueKey<ThemeMode>(state.themeMode),
                            value: state.themeMode,
                            items: const <DropdownMenuItem<ThemeMode>>[
                              DropdownMenuItem<ThemeMode>(
                                value: ThemeMode.system,
                                child: TrText('跟随系统'),
                              ),
                              DropdownMenuItem<ThemeMode>(
                                value: ThemeMode.light,
                                child: TrText('浅色'),
                              ),
                              DropdownMenuItem<ThemeMode>(
                                value: ThemeMode.dark,
                                child: TrText('深色'),
                              ),
                            ],
                            onChanged: (ThemeMode? value) {
                              if (value != null) {
                                unawaited(state.setThemeMode(value));
                              }
                            },
                          ),
                        ),
                        _AppSettingRow(
                          key: const ValueKey('corner-mode-setting'),
                          label: '圆角设置',
                          subtitle: '选择主题圆角或自行调节',
                          trailing: SettingsChoice<bool>(
                            key: const ValueKey('corner-mode-choice'),
                            value: state.cornerFollowsTheme,
                            items: const <DropdownMenuItem<bool>>[
                              DropdownMenuItem<bool>(
                                value: true,
                                child: TrText('跟随主题设置'),
                              ),
                              DropdownMenuItem<bool>(
                                value: false,
                                child: TrText('自行调节'),
                              ),
                            ],
                            onChanged: (bool? value) {
                              if (value != null) {
                                unawaited(state.setCornerFollowsTheme(value));
                              }
                            },
                          ),
                        ),
                        // 滑块一直在：跟随主题时它显示主题的角（拖动即切到自行调节），
                        // 自行调节时显示用户的 px。以前它只在「自行调节」下出现，
                        // 结果大部分用户根本看不到这个设置。
                        _AppSliderRow(
                          key: const ValueKey('corner-strength-slider'),
                          label: '圆角大小',
                          valueText:
                              '${_cornerPx(state, context).round()} px'
                              '${state.cornerFollowsTheme ? '（主题）' : ''}',
                          value: _cornerPx(state, context),
                          min: kCornerPxMin,
                          max: kCornerPxMax,
                          divisions: kCornerPxMax.round(),
                          onChanged: (double value) =>
                              unawaited(state.setCornerPxAndFollow(value)),
                          action: state.cornerFollowsTheme
                              ? null
                              : SpringTextButton(
                                  key: const ValueKey('corner-px-reset'),
                                  onPressed: () => unawaited(
                                    state.setCornerPx(kCornerPxDefault),
                                  ),
                                  child: const TrText('恢复默认'),
                                ),
                        ),
                        // 窗口胶囊与移动端底边栏是整块玻璃药丸：满圆半径由自身
                        // 高度决定（40 dp 的胶囊 = 20 px，56 dp 的底边栏 = 28 px），
                        // 所以它们比全局多一档「跟随全局」，并且各有自己的 px。
                        _AppSettingRow(
                          key: const ValueKey('capsule-corner-source'),
                          label: '窗口胶囊圆角',
                          subtitle: 'Inline 内联标题栏右上角那颗玻璃胶囊',
                          trailing: SettingsChoice<CornerSource>(
                            key: ValueKey<CornerSource>(
                              state.capsuleCornerSource,
                            ),
                            value: state.capsuleCornerSource,
                            items: <DropdownMenuItem<CornerSource>>[
                              for (final CornerSource source
                                  in CornerSource.values)
                                DropdownMenuItem<CornerSource>(
                                  value: source,
                                  child: TrText(source.label),
                                ),
                            ],
                            onChanged: (CornerSource? value) {
                              if (value != null) {
                                unawaited(state.setCapsuleCornerSource(value));
                              }
                            },
                          ),
                        ),
                        _AppSliderRow(
                          key: const ValueKey('capsule-corner-slider'),
                          label: '胶囊圆角大小',
                          valueText:
                              '${_partPx(state, context, part: _CornerPart.capsule).round()} px'
                              '${_partSuffix(state.capsuleCornerSource)}',
                          value: _partPx(
                            state,
                            context,
                            part: _CornerPart.capsule,
                          ),
                          min: 0,
                          max: AppleShape.capsulePxMax,
                          divisions: AppleShape.capsulePxMax.round(),
                          onChanged: (double value) => unawaited(
                            state.setCapsuleCornerPxAndManual(value),
                          ),
                          action:
                              state.capsuleCornerSource == CornerSource.manual
                              ? SpringTextButton(
                                  key: const ValueKey('capsule-corner-reset'),
                                  onPressed: () => unawaited(
                                    state.setCapsuleCornerPx(
                                      AppleShape.capsulePxDefault,
                                    ),
                                  ),
                                  child: const TrText('恢复默认'),
                                )
                              : null,
                        ),
                        _AppSettingRow(
                          key: const ValueKey('navbar-corner-source'),
                          label: '底边栏圆角',
                          subtitle: '手机 / 平板底部那条玻璃导航药丸',
                          trailing: SettingsChoice<CornerSource>(
                            key: ValueKey<CornerSource>(
                              state.navBarCornerSource,
                            ),
                            value: state.navBarCornerSource,
                            items: <DropdownMenuItem<CornerSource>>[
                              for (final CornerSource source
                                  in CornerSource.values)
                                DropdownMenuItem<CornerSource>(
                                  value: source,
                                  child: TrText(source.label),
                                ),
                            ],
                            onChanged: (CornerSource? value) {
                              if (value != null) {
                                unawaited(state.setNavBarCornerSource(value));
                              }
                            },
                          ),
                        ),
                        _AppSliderRow(
                          key: const ValueKey('navbar-corner-slider'),
                          label: '底边栏圆角大小',
                          valueText:
                              '${_partPx(state, context, part: _CornerPart.navBar).round()} px'
                              '${_partSuffix(state.navBarCornerSource)}',
                          value: _partPx(
                            state,
                            context,
                            part: _CornerPart.navBar,
                          ),
                          min: 0,
                          max: AppleShape.navBarPxMax,
                          divisions: AppleShape.navBarPxMax.round(),
                          onChanged: (double value) => unawaited(
                            state.setNavBarCornerPxAndManual(value),
                          ),
                          action:
                              state.navBarCornerSource == CornerSource.manual
                              ? SpringTextButton(
                                  key: const ValueKey('navbar-corner-reset'),
                                  onPressed: () => unawaited(
                                    state.setNavBarCornerPx(
                                      AppleShape.navBarPxDefault,
                                    ),
                                  ),
                                  child: const TrText('恢复默认'),
                                )
                              : null,
                        ),
                        _AppSettingRow(
                          label: '语言',
                          subtitle: state.language.name,
                          trailing: SettingsChoice<AppLanguage>(
                            key: ValueKey<AppLanguage>(state.language),
                            value: state.language,
                            items: <DropdownMenuItem<AppLanguage>>[
                              for (final AppLanguage language
                                  in AppLanguage.values)
                                DropdownMenuItem<AppLanguage>(
                                  value: language,
                                  // Language endonyms stay as written; only the
                                  // "follow system" entry is interface text.
                                  child: TrText(language.name),
                                ),
                            ],
                            onChanged: (AppLanguage? value) {
                              if (value != null) {
                                unawaited(state.setLanguage(value));
                              }
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Named for what it configures: the player's own backdrop.
                  // The old label reused 「外观」 in the combined view and
                  // 「动态背景」 on the category page, which read as a duplicate
                  // of 应用背景设置 above once the two pages were merged.
                  const _AppSectionLabel('播放背景'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: _BackgroundPreferences(
                      state: state,
                      player: true,
                      picker: backgroundImagePicker,
                    ),
                  ),
                ],
                if (show(_SettingsCategory.playback)) ...[
                  const _AppSectionLabel('播放'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        if (showAppVolume)
                          _AppSliderRow(
                            key: const ValueKey('app-volume'),
                            label: '应用音量',
                            valueText: '${(state.volume * 100).round()}%',
                            subtitle: '只调节 Lazer 自己的音量，系统音量不受影响',
                            value: state.volume,
                            min: 0,
                            max: 1,
                            divisions: 20,
                            onChanged: (double value) =>
                                unawaited(state.setVolume(value)),
                          ),
                        _AppSettingRow(
                          label: '播放音质',
                          subtitle: state.audioQualityDetail(
                            state.playbackQuality,
                          ),
                          trailing: SettingsChoice<AudioQuality>(
                            key: const ValueKey('playback-quality'),
                            value: state.playbackQuality,
                            items: <DropdownMenuItem<AudioQuality>>[
                              for (final AudioQuality quality
                                  in AudioQuality.values)
                                DropdownMenuItem<AudioQuality>(
                                  value: quality,
                                  child: TrText(
                                    state.audioQualityLabel(quality),
                                  ),
                                ),
                            ],
                            onChanged: (AudioQuality? value) {
                              if (value != null) {
                                unawaited(state.setPlaybackQuality(value));
                              }
                            },
                          ),
                        ),
                        _AppSwitchRow(
                          label: '独立播放',
                          subtitle: '不接入系统媒体控制',
                          value: state.independentPlayback,
                          onChanged: (bool value) =>
                              unawaited(state.setIndependentPlayback(value)),
                        ),
                        _AppSwitchRow(
                          key: const ValueKey('auto-resume-playback'),
                          label: '启动后自动续播',
                          subtitle: '打开应用后自动播放上次歌曲，并从保存的位置继续',
                          value: state.autoResumePlayback,
                          onChanged: (bool value) =>
                              unawaited(state.setAutoResumePlayback(value)),
                        ),
                        _AppSwitchRow(
                          key: const ValueKey('skip-unavailable-songs'),
                          label: '自动跳过无法播放歌曲',
                          subtitle: '遇到 VIP 歌曲或服务器错误等无法播放时自动跳到下一首',
                          value: state.skipUnavailableSongs,
                          onChanged: (bool value) =>
                              unawaited(state.setSkipUnavailableSongs(value)),
                        ),
                        _AppSettingRow(
                          key: const ValueKey('track-transition'),
                          label: '切歌衔接',
                          subtitle: state.trackTransitionDetail,
                          trailing: SettingsChoice<TrackTransition>(
                            key: const ValueKey('track-transition-mode'),
                            value: state.trackTransition,
                            items: <DropdownMenuItem<TrackTransition>>[
                              for (final TrackTransition mode
                                  in TrackTransition.values)
                                DropdownMenuItem<TrackTransition>(
                                  value: mode,
                                  child: TrText(mode.label),
                                ),
                            ],
                            onChanged: (TrackTransition? value) {
                              if (value != null) {
                                unawaited(state.setTrackTransition(value));
                              }
                            },
                          ),
                        ),
                        if (state.trackTransition == TrackTransition.autoMix)
                          _AppSliderRow(
                            key: const ValueKey('automix-duration-slider'),
                            label: '混音重叠时长',
                            valueText: '${state.autoMixDurationSeconds} 秒',
                            subtitle: '上一首与下一首在切歌时共同播放交叠的时长',
                            value: state.autoMixDurationSeconds.toDouble(),
                            min: AppState.minAutoMixDurationSeconds.toDouble(),
                            max: AppState.maxAutoMixDurationSeconds.toDouble(),
                            divisions:
                                AppState.maxAutoMixDurationSeconds -
                                AppState.minAutoMixDurationSeconds,
                            onChanged: (double value) => unawaited(
                              state.setAutoMixDurationSeconds(value.round()),
                            ),
                          ),
                        AppleListTile(
                          padding: SettingsSpacing.rowPadding,
                          minHeight: SettingsSpacing.rowMinHeight,
                          key: const ValueKey('open-scheduled-pause'),
                          title: context.tr('定时关闭'),
                          subtitle: context.tr('每天到点暂停当前播放'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => SettingsDetailHost.open(
                            context,
                            page: (_) =>
                                ScheduledPauseSettingsPage(state: state),
                            view: (_) =>
                                ScheduledPauseSettingsPage(state: state),
                          ),
                        ),
                      ],
                    ),
                  ),
                  HifiSettingsSection(state: state),
                ],
                if (show(_SettingsCategory.storage)) ...[
                  if (AppStorage.shared.supported) ...[
                    const _AppSectionLabel('数据存储'),
                    const StorageSettings(),
                  ],
                  const _AppSectionLabel('歌词'),
                  LyricsCacheSettings(
                    onClear: state.catalog.clearLyricsCache,
                    onCount: state.catalog.countLyricsCache,
                  ),
                  const _AppSectionLabel('下载'),
                  PlaybackCacheSettings(controller: state.playbackCache),
                  const SizedBox(height: SettingsSpacing.groupGap),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _AppSettingRow(
                          label: '下载音质',
                          subtitle: state.audioQualityDetail(
                            state.downloadQuality,
                          ),
                          trailing: KeyedSubtree(
                            key: ValueKey<AudioQuality>(state.downloadQuality),
                            child: SettingsChoice<AudioQuality>(
                              key: const ValueKey('download-quality'),
                              value: state.downloadQuality,
                              items: <DropdownMenuItem<AudioQuality>>[
                                for (final AudioQuality quality
                                    in AudioQuality.values)
                                  DropdownMenuItem<AudioQuality>(
                                    value: quality,
                                    child: TrText(
                                      state.audioQualityLabel(quality),
                                    ),
                                  ),
                              ],
                              onChanged: (AudioQuality? value) {
                                if (value != null) {
                                  unawaited(state.setDownloadQuality(value));
                                }
                              },
                            ),
                          ),
                        ),
                        _AppSettingRow(
                          label: '下载任务',
                          subtitle: '查看进度、取消或重试下载',
                          trailing: AnimatedBuilder(
                            animation: state.downloadManager,
                            builder: (BuildContext context, Widget? child) {
                              final int active =
                                  state.downloadManager.activeCount;
                              final int done =
                                  state.downloadManager.completedCount;
                              return Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Text(
                                    context.tr(
                                      active > 0 ? '$active 进行中' : '$done 已完成',
                                    ),
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: apple.secondaryLabel,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  SpringTextButton(
                                    key: const ValueKey('open-download-queue'),
                                    onPressed: () =>
                                        showDownloadQueueSheet(context, state),
                                    child: const TrText('查看'),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                        if (onOpenLocalMusic != null)
                          AnimatedBuilder(
                            animation: state.localLibrary,
                            builder: (BuildContext context, Widget? child) {
                              final int count =
                                  state.localLibrary.availableCount;
                              return _AppSettingRow(
                                label: '本地音乐',
                                subtitle: count == 0
                                    ? '下载和导入的歌曲会保存在这里'
                                    : '$count 首 · ${formatBytes(state.localLibrary.totalBytes)}',
                                trailing: SpringTextButton(
                                  key: const ValueKey(
                                    'open-local-music-settings',
                                  ),
                                  onPressed: onOpenLocalMusic,
                                  child: const TrText('管理'),
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                ],
                if (show(_SettingsCategory.interaction)) ...[
                  const _AppSectionLabel('交互'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        if (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform == TargetPlatform.linux ||
                                defaultTargetPlatform == TargetPlatform.macOS))
                          _AppSwitchRow(
                            key: const ValueKey('minimize-to-taskbar-switch'),
                            label: '关闭后最小化到系统托盘',
                            subtitle: '关闭窗口时不退出程序，在系统托盘保持后台运行与控制',
                            value: state.minimizeToTaskbarOnClose,
                            onChanged: (bool value) => unawaited(
                              state.setMinimizeToTaskbarOnClose(value),
                            ),
                          ),
                        if (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform == TargetPlatform.linux ||
                                defaultTargetPlatform == TargetPlatform.macOS))
                          _AppSettingRow(
                            key: const ValueKey('desktop-close-action-choice'),
                            label: '关闭窗口默认行为',
                            subtitle: state.desktopCloseAction.detail,
                            trailing: SizedBox(
                              width: 220,
                              child: SettingsChoice<DesktopCloseAction>(
                                value: state.desktopCloseAction,
                                items: <DropdownMenuItem<DesktopCloseAction>>[
                                  for (final DesktopCloseAction action
                                      in DesktopCloseAction.values)
                                    DropdownMenuItem<DesktopCloseAction>(
                                      value: action,
                                      child: Text(context.tr(action.label)),
                                    ),
                                ],
                                onChanged: (DesktopCloseAction? action) {
                                  if (action != null) {
                                    unawaited(
                                      state.setDesktopCloseAction(action),
                                    );
                                  }
                                },
                              ),
                            ),
                          ),
                        if (state.deviceIsTelevision ||
                            state.surface == AppSurface.tv)
                          _AppSwitchRow(
                            key: const ValueKey('tv-exit-action'),
                            label: '电视端双击返回退到后台',
                            subtitle: state.tvExitAction.detail,
                            value:
                                state.tvExitAction == TvExitAction.background,
                            onChanged: (bool value) => unawaited(
                              state.setTvExitAction(
                                value
                                    ? TvExitAction.background
                                    : TvExitAction.exit,
                              ),
                            ),
                          ),
                        _AppSwitchRow(
                          label: '震动反馈',
                          subtitle: '点击可操作的元素和拖动进度条、数值条时反馈',
                          value: state.hapticsEnabled,
                          onChanged: (bool value) =>
                              unawaited(state.setHapticsEnabled(value)),
                        ),
                        if (defaultTargetPlatform == TargetPlatform.iOS ||
                            defaultTargetPlatform == TargetPlatform.android)
                          _AppSliderRow(
                            label: '震动强度',
                            valueText:
                                '${(state.hapticIntensity * 100).round()}%',
                            value: state.hapticIntensity.clamp(0.0, 1.0),
                            min: 0,
                            max: 1,
                            divisions: 20,
                            onChanged: state.hapticsEnabled
                                ? (double value) =>
                                      unawaited(state.setHapticIntensity(value))
                                : null,
                          ),
                        _AppSliderRow(
                          label: '歌词控件自动隐藏',
                          valueText:
                              '${state.lyricControlsSeconds.toStringAsFixed(1)} 秒',
                          subtitle: '闲置一会儿后收起歌词页的控件',
                          value: state.lyricControlsSeconds.clamp(1.0, 10.0),
                          min: 1,
                          max: 10,
                          divisions: 18,
                          onChanged: (double value) =>
                              unawaited(state.setLyricControlsSeconds(value)),
                        ),
                      ],
                    ),
                  ),
                  const _AppSectionLabel('快捷键'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: AppleListTile(
                      padding: SettingsSpacing.rowPadding,
                      minHeight: SettingsSpacing.rowMinHeight,
                      key: const ValueKey('open-shortcut-settings'),
                      title: context.tr('快捷键设置'),
                      subtitle: context.tr('自定义播放控制的键盘快捷键'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => SettingsDetailHost.open(
                        context,
                        page: (_) => ShortcutSettingsPage(state: state),
                        view: (_) => ShortcutSettingsView(state: state),
                      ),
                    ),
                  ),
                ],
                if (show(_SettingsCategory.lyrics)) ...[
                  const _AppSectionLabel('歌词'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        if (!kIsWeb &&
                            (defaultTargetPlatform == TargetPlatform.windows ||
                                defaultTargetPlatform == TargetPlatform.macOS ||
                                defaultTargetPlatform ==
                                    TargetPlatform.linux)) ...[
                          _AppSwitchRow(
                            key: const ValueKey('floating-lyrics-switch'),
                            label: '悬浮歌词',
                            subtitle: '在桌面上显示可拖动的歌词窗口',
                            value: state.floatingLyricsEnabled,
                            onChanged: (bool value) => unawaited(
                              state.setFloatingLyricsEnabled(value),
                            ),
                          ),
                          if (state.floatingLyricsEnabled)
                            _AppSwitchRow(
                              key: const ValueKey(
                                'floating-lyrics-lock-switch',
                              ),
                              label: '锁定悬浮歌词',
                              subtitle: '锁定位置并穿透鼠标点击，关闭后可再次拖动',
                              value: state.floatingLyricsLocked,
                              onChanged: (bool value) => unawaited(
                                state.setFloatingLyricsLocked(value),
                              ),
                            ),
                          if (!kIsWeb &&
                              defaultTargetPlatform == TargetPlatform.windows)
                            _AppSwitchRow(
                              key: const ValueKey('desktop-lyrics-switch'),
                              label: '桌面歌词',
                              subtitle: '把歌词固定在壁纸上，位于其他窗口下方；左侧把手可拖动位置',
                              value: state.desktopLyricsEnabled,
                              onChanged: (bool value) => unawaited(
                                state.setDesktopLyricsEnabled(value),
                              ),
                            ),
                          _AppSettingRow(
                            label: '歌词窗口行数',
                            subtitle: '悬浮和桌面歌词显示的行数',
                            trailing: SizedBox(
                              width: 104,
                              child: SettingsChoice<int>(
                                key: const ValueKey('lyrics-overlay-lines'),
                                value: state.lyricsOverlayLines,
                                items: <DropdownMenuItem<int>>[
                                  for (
                                    int lines = kLyricsOverlayMinLines;
                                    lines <= kLyricsOverlayMaxLines;
                                    lines++
                                  )
                                    DropdownMenuItem<int>(
                                      value: lines,
                                      child: Text(context.tr('$lines 行')),
                                    ),
                                ],
                                onChanged: (int? value) {
                                  if (value == null) return;
                                  unawaited(state.setLyricsOverlayLines(value));
                                },
                              ),
                            ),
                          ),
                        ],
                        _AppSwitchRow(
                          key: const ValueKey('lyric-romanization-switch'),
                          label: '显示罗马音',
                          subtitle: '仅在歌词文件或插件提供罗马音时显示',
                          value: state.showLyricRomanization,
                          onChanged: (value) =>
                              unawaited(state.setShowLyricRomanization(value)),
                        ),
                        _AppSwitchRow(
                          label: '歌词模糊',
                          subtitle: '距离当前歌词越远，模糊越强；手动浏览时渐隐',
                          value: state.lyricBlurEnabled,
                          onChanged: (bool value) =>
                              unawaited(state.setLyricBlurEnabled(value)),
                        ),
                        _AppSliderRow(
                          key: const ValueKey('lyric-line-spacing'),
                          label: '歌词行间距',
                          valueText: '${state.lyricLineSpacing.round()} dp',
                          subtitle: '正在播放和悬浮歌词使用相同的行间距',
                          value: state.lyricLineSpacing,
                          min: kLyricsLineSpacingMin,
                          max: kLyricsLineSpacingMax,
                          divisions: 24,
                          onChanged: (double value) =>
                              unawaited(state.setLyricLineSpacing(value)),
                        ),
                        _AppSliderRow(
                          label: '歌词模糊强度',
                          valueText:
                              '${(state.lyricBlurIntensity * 100).round()}%',
                          subtitle: '0% 最清晰，100% 为默认强度',
                          value: state.lyricBlurIntensity,
                          min: 0,
                          max: 1,
                          divisions: 20,
                          onChanged: state.lyricBlurEnabled
                              ? (double value) => unawaited(
                                  state.setLyricBlurIntensity(value),
                                )
                              : null,
                        ),
                        _AppSwitchRow(
                          key: const ValueKey('system-media-lyrics-switch'),
                          label: '系统媒体控件显示歌词',
                          subtitle: '通知、锁屏和灵动岛显示当前这一句，关闭后显示歌手',
                          value: state.systemMediaLyrics,
                          onChanged: (bool value) =>
                              unawaited(state.setSystemMediaLyrics(value)),
                        ),
                        _AppSliderRow(
                          label: '手动浏览后恢复跟随',
                          valueText:
                              '${state.lyricResumeSeconds.toStringAsFixed(1)} 秒',
                          subtitle: '松开手后多久回到当前行',
                          value: state.lyricResumeSeconds.clamp(1.0, 10.0),
                          min: 1,
                          max: 10,
                          divisions: 18,
                          onChanged: (double value) =>
                              unawaited(state.setLyricResumeSeconds(value)),
                        ),
                      ],
                    ),
                  ),
                ],
                if (show(_SettingsCategory.playback)) ...[
                  const _AppSectionLabel('滚动'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _AppSliderRow(
                          label: '滚动惯性',
                          valueText:
                              '${(state.scrollRetention * 100).round()}%',
                          subtitle: '85–98%；数值越高，松手后滑行越久、越远',
                          value: state.scrollRetention,
                          min: ScrollMotion.minRetention,
                          max: ScrollMotion.maxRetention,
                          divisions: 13,
                          onChanged: (double value) =>
                              unawaited(state.setScrollRetention(value)),
                          action: SpringTextButton(
                            onPressed: () => unawaited(
                              state.setScrollRetention(
                                ScrollMotion.defaultRetention,
                              ),
                            ),
                            child: const TrText('恢复默认'),
                          ),
                        ),
                        _AppSliderRow(
                          label: '滚动加速度',
                          valueText:
                              '${(state.scrollAcceleration * 100).round()}%',
                          subtitle: '50–300%；数值越高，滚轮和连续甩动提速越明显',
                          value: state.scrollAcceleration,
                          min: ScrollMotion.minAcceleration,
                          max: ScrollMotion.maxAcceleration,
                          divisions: 25,
                          onChanged: (double value) =>
                              unawaited(state.setScrollAcceleration(value)),
                          action: SpringTextButton(
                            onPressed: () => unawaited(
                              state.setScrollAcceleration(
                                ScrollMotion.defaultAcceleration,
                              ),
                            ),
                            child: const TrText('恢复默认'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (show(_SettingsCategory.performance)) ...[
                  const _AppSectionLabel('性能'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _AppSettingRow(
                          label: '动画帧预算',
                          subtitle: '按当前显示器刷新率计算每帧预算',
                          trailing: Text(
                            '${frameBudget.toStringAsFixed(2)} ms',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: apple.secondaryLabel,
                              fontFeatures: const <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const _AppSectionLabel('调试'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _AppSwitchRow(
                          label: '启用开发者控制台',
                          subtitle: '运行 Lua、检查播放状态和查看调试日志',
                          value: state.developerConsoleEnabled,
                          onChanged: (bool value) => unawaited(
                            state.setDeveloperConsoleEnabled(value),
                          ),
                        ),
                        _AppSettingRow(
                          key: const ValueKey('lua-vm-instruction-limit-row'),
                          label: 'Lua VM 最大指令数',
                          subtitle: '默认 250000，最小 10000，输入 -1 表示无限制',
                          trailing: SpringOutlinedButton(
                            key: const ValueKey(
                              'lua-vm-instruction-limit-edit',
                            ),
                            onPressed: () async {
                              final value = await showDialog<int>(
                                context: context,
                                builder: (_) => _LuaVmInstructionLimitDialog(
                                  initial: state.luaVmInstructionLimit,
                                ),
                              );
                              if (value != null) {
                                await state.setLuaVmInstructionLimit(value);
                              }
                            },
                            child: Text(
                              state.luaVmInstructionLimit ==
                                      kLuaVmInstructionLimitUnlimited
                                  ? context.tr('无限制')
                                  : '${state.luaVmInstructionLimit}',
                            ),
                          ),
                        ),
                        if (state.developerConsoleEnabled)
                          _AppSettingRow(
                            label: 'Lua 开发者控制台',
                            subtitle: 'Lua 表达式、调试指令和实时日志',
                            trailing: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                SpringOutlinedButton(
                                  key: const ValueKey('open-developer-console'),
                                  onPressed: () => SettingsDetailHost.open(
                                    context,
                                    page: (_) =>
                                        DeveloperConsolePage(state: state),
                                    view: (_) =>
                                        DeveloperConsoleView(state: state),
                                  ),
                                  child: const TrText('打开'),
                                ),
                                if (supportsConsoleWindow &&
                                    ConsoleWindowController.instance != null)
                                  SpringOutlinedButton(
                                    key: const ValueKey('open-console-window'),
                                    onPressed: () async {
                                      try {
                                        await ConsoleWindowController.instance
                                            ?.open();
                                      } catch (error, stack) {
                                        AppLog.shared.record(
                                          'console window: $error\n$stack',
                                        );
                                        if (context.mounted) {
                                          ScaffoldMessenger.of(
                                            context,
                                          ).showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                context.tr(
                                                  '无法打开独立窗口，请在应用内打开控制台。',
                                                ),
                                              ),
                                            ),
                                          );
                                        }
                                      }
                                    },
                                    child: const TrText('独立窗口'),
                                  ),
                              ],
                            ),
                          ),
                        _AppSwitchRow(
                          label: '显示帧数',
                          subtitle: '实时显示 UI、栅格耗时、低帧和显示器刷新预算',
                          value: state.showFrameStats,
                          onChanged: (bool value) =>
                              unawaited(state.setShowFrameStats(value)),
                        ),
                        _AppSettingRow(
                          label: '音频设备',
                          subtitle: '查看当前音频输出端点和音频会话详情',
                          trailing: SpringOutlinedButton(
                            key: const ValueKey('open-audio-device-info'),
                            onPressed: () =>
                                unawaited(showAudioDeviceInfoDialog(context)),
                            child: const TrText('查看'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (show(_SettingsCategory.account)) ...[
                  const _AppSectionLabel('账户'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        AppleListTile(
                          padding: SettingsSpacing.rowPadding,
                          minHeight: SettingsSpacing.rowMinHeight,
                          key: const ValueKey('music-platform-settings'),
                          title: context.tr('音乐平台'),
                          subtitle: state.musicProvider.name,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (state.musicProvider.experimental)
                                const ExperimentalMusicBadge(),
                              const SizedBox(width: 8),
                              const Icon(Icons.chevron_right_rounded),
                            ],
                          ),
                          onTap: () =>
                              unawaited(showAppLoginDialog(context, state)),
                        ),
                        _AppSettingRow(
                          label: state.isGuest ? '游客' : state.user.name,
                          labelMaxLines: 1,
                          subtitle: state.isGuest
                              ? '登录后同步歌单和每日推荐'
                              : state.user.vipLabel ?? '普通用户',
                          trailing: state.isGuest
                              ? SpringFilledButton(
                                  onPressed: () => unawaited(
                                    showAppLoginDialog(context, state),
                                  ),
                                  child: const TrText('登录'),
                                )
                              : SpringTextButton(
                                  onPressed: state.signOut,
                                  child: const TrText('退出登录'),
                                ),
                        ),
                        if (state.musicAuthenticationMethods.contains(
                          'exportCookie',
                        ))
                          _AppSettingRow(
                            label: '导出 Cookie',
                            subtitle: state.isGuest
                                ? '登录后可导出当前平台登录 Cookie'
                                : '复制当前平台登录 Cookie 到剪贴板',
                            trailing: SpringOutlinedButton(
                              key: const ValueKey('export-session-cookie'),
                              onPressed: state.isGuest
                                  ? null
                                  : () => unawaited(
                                      _copySessionCookie(context, state),
                                    ),
                              child: const TrText('复制'),
                            ),
                          ),
                        _AppSettingRow(
                          label: 'Discord Rich Presence',
                          subtitle: state.discordClientId.isEmpty
                              ? '填写 Discord 应用 ID 后显示歌曲与进度'
                              : state.discordRpcEnabled
                              ? '已启用 · 桌面端显示当前播放'
                              : '已配置但未启用',
                          trailing: state.discordClientId.isEmpty
                              ? SpringOutlinedButton(
                                  onPressed: () => unawaited(
                                    _editDiscordRpc(context, state),
                                  ),
                                  child: const TrText('配置'),
                                )
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    SpringOutlinedButton(
                                      key: const ValueKey(
                                        'edit-discord-client-id',
                                      ),
                                      onPressed: () => unawaited(
                                        _editDiscordRpc(context, state),
                                      ),
                                      child: const TrText('编辑'),
                                    ),
                                    const SizedBox(width: 8),
                                    Switch(
                                      key: const ValueKey(
                                        'discord-rpc-enabled',
                                      ),
                                      value: state.discordRpcEnabled,
                                      onChanged: (value) => unawaited(
                                        state.setDiscordRpcEnabled(value),
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                  const _AppSectionLabel('扩展'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: AppleListTile(
                      padding: SettingsSpacing.rowPadding,
                      minHeight: SettingsSpacing.rowMinHeight,
                      key: const ValueKey('open-plugin-manager'),
                      title: context.tr('插件管理'),
                      subtitle: context.tr('导入 ZIP、启用或卸载 Lua 音乐平台'),
                      leading: AppleIconTile(
                        icon: Icons.extension_rounded,
                        color: apple.accent,
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => SettingsDetailHost.open(
                        context,
                        page: (_) => PluginManagerPage(state: state),
                        view: (_) => PluginManagerView(state: state),
                      ),
                    ),
                  ),
                  if (state.pluginManager.pluginSettings.isNotEmpty ||
                      state.pluginManager.pluginPages.isNotEmpty)
                    LuaPluginSettingsSection(state: state),
                ],
                if (show(_SettingsCategory.network)) ...[
                  const _AppSectionLabel('网络代理'),
                  if (kIsWeb)
                    const WebEgressSettingsSection()
                  else
                    _NetworkProxySection(state: state),
                  const _AppSectionLabel('应用更新'),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: _AppSwitchRow(
                      key: const ValueKey('update-gh-proxy'),
                      label: '通过 gh-proxy.com 下载更新',
                      subtitle: '中国大陆网络更稳定；关闭后直接从 GitHub 下载',
                      value: state.ghProxyEnabled,
                      onChanged: (bool value) =>
                          unawaited(state.setGhProxyEnabled(value)),
                    ),
                  ),
                ],
                if (show(_SettingsCategory.about)) ...[
                  const _AppSectionLabel('关于'),
                  AppleGroupedCard(
                    key: const ValueKey('free-open-source-declaration'),
                    margin: EdgeInsets.zero,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            context.tr('Lazer是免费开源软件，如果你是付费买了这个播放器的，那么你被骗了。'),
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: apple.label,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 14),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(
                              12 * AppleShape.scaleOf(context),
                            ),
                            child: Image.asset(
                              'assets/antiresell.png',
                              width: double.infinity,
                              fit: BoxFit.cover,
                              filterQuality: FilterQuality.medium,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  AppleGroupedCard(
                    margin: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        _VersionSecretTile(state: state),
                        AppleListTile(
                          padding: SettingsSpacing.rowPadding,
                          minHeight: SettingsSpacing.rowMinHeight,
                          key: const ValueKey('open-github-project'),
                          title: context.tr('GitHub 项目'),
                          subtitle: UpdateChecker.repositoryUrl,
                          trailing: const Icon(Icons.open_in_new_rounded),
                          onTap: () =>
                              unawaited(_openProjectRepository(context)),
                        ),
                        AppleListTile(
                          padding: SettingsSpacing.rowPadding,
                          minHeight: SettingsSpacing.rowMinHeight,
                          key: const ValueKey('export-logs'),
                          title: context.tr('导出日志'),
                          subtitle: context.tr('保存运行日志与播放诊断信息'),
                          trailing: const Icon(Icons.file_download_outlined),
                          onTap: () => unawaited(exportLogs(context, state)),
                        ),
                        _AppSettingRow(
                          label: '检查更新',
                          subtitle: '从 GitHub 获取最新版本',
                          trailing: state.updateChecking
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : SpringOutlinedButton(
                                  onPressed: () => unawaited(
                                    checkUpdatesFromSettings(context, state),
                                  ),
                                  child: const TrText('检查更新'),
                                ),
                        ),
                        if (state.skippedUpdateVersion != null)
                          _AppSettingRow(
                            label: context.tr(
                              '已跳过 v${state.skippedUpdateVersion}',
                            ),
                            subtitle: '自动提醒不再提示这个版本',
                            trailing: SpringTextButton(
                              onPressed: () =>
                                  unawaited(state.clearSkippedUpdate()),
                              child: const TrText('恢复提醒'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _openProjectRepository(BuildContext context) async {
  final opened = await openExternalUrl(UpdateChecker.repositoryUrl);
  if (opened || !context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(
          context.tr('无法打开浏览器，请手动访问 ${UpdateChecker.repositoryUrl}'),
        ),
      ),
    );
}

Future<void> _copySessionCookie(BuildContext context, AppState state) async {
  final String cookie = (await state.exportSessionCookie())?.trim() ?? '';
  if (cookie.isNotEmpty) {
    await Clipboard.setData(ClipboardData(text: cookie));
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(
          context.tr(
            cookie.isEmpty ? '当前没有可导出的登录 Cookie。' : '登录 Cookie 已复制到剪贴板。',
          ),
        ),
      ),
    );
}

Future<void> _editDiscordRpc(BuildContext context, AppState state) async {
  final value = await showAppleDialog<String>(
    context: context,
    builder: (_) => AppTextInputDialog(
      title: context.tr('Discord 应用 ID'),
      initialValue: state.discordClientId,
      hintText: 'Client ID',
    ),
  );
  if (!context.mounted || value == null) return;
  await state.setDiscordClientId(value);
}

class _AppSectionLabel extends StatelessWidget {
  const _AppSectionLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 22, 12, 7),
      child: Text(
        context.tr(label),
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
          color: apple.secondaryLabel,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

class _AppSettingRow extends SettingsRow {
  const _AppSettingRow({
    super.key,
    required super.label,
    required super.subtitle,
    required super.trailing,
    super.labelMaxLines,
  });
}

class _AppSwitchRow extends StatelessWidget {
  const _AppSwitchRow({
    super.key,
    required this.label,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return _AppSettingRow(
      label: label,
      subtitle: subtitle,
      trailing: Switch(value: value, onChanged: onChanged),
    );
  }
}

/// Seven taps within four seconds open the terminal credits easter egg.
class _VersionSecretTile extends StatefulWidget {
  const _VersionSecretTile({required this.state});

  final AppState state;

  @override
  State<_VersionSecretTile> createState() => _VersionSecretTileState();
}

class _VersionSecretTileState extends State<_VersionSecretTile> {
  static const int _tapsToOpen = 7;
  static const Duration _window = Duration(seconds: 4);

  int _taps = 0;
  Timer? _tapReset;

  void _tap() {
    _tapReset ??= Timer(_window, () {
      _taps = 0;
      _tapReset = null;
    });
    if (++_taps < _tapsToOpen) return;
    _taps = 0;
    _tapReset?.cancel();
    _tapReset = null;
    unawaited(openStillAlive(context, widget.state));
  }

  @override
  void dispose() {
    _tapReset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return AppleListTile(
      padding: SettingsSpacing.rowPadding,
      minHeight: SettingsSpacing.rowMinHeight,
      title: 'Lazer',
      subtitle: context.tr('提交 ${BuildInfo.shortCommit}'),
      onTap: _tap,
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(7 * AppleShape.scaleOf(context)),
        child: Image.asset(
          'assets/app_icon.png',
          width: 30,
          height: 30,
          fit: BoxFit.cover,
        ),
      ),
      trailing: SpringTextButton(
        key: const ValueKey('still-alive-version'),
        onPressed: _tap,
        style: TextButton.styleFrom(
          foregroundColor: apple.secondaryLabel,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          minimumSize: const Size(36, 36),
        ),
        child: Text(
          BuildInfo.displayVersion,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: apple.secondaryLabel,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

/// Debug-only panel listing the current audio endpoints and the session
/// attributes the player asked the platform for.
Future<void> showAudioDeviceInfoDialog(BuildContext context) =>
    showAppleDialog<void>(
      context: context,
      builder: (BuildContext context) => const _AudioDeviceDialog(),
    );

class _AudioDeviceDialog extends StatefulWidget {
  const _AudioDeviceDialog();

  @override
  State<_AudioDeviceDialog> createState() => _AudioDeviceDialogState();
}

class _AudioDeviceDialogState extends State<_AudioDeviceDialog>
    with BuildSafeState<_AudioDeviceDialog> {
  late Future<AudioDeviceReport> _report = AudioDeviceReport.collect();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const TrText('音频设备'),
      contentPadding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      content: SizedBox(
        width: 420,
        child: FutureBuilder<AudioDeviceReport>(
          future: _report,
          builder:
              (
                BuildContext context,
                AsyncSnapshot<AudioDeviceReport> snapshot,
              ) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const SizedBox(
                    height: 120,
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                return _body(context, snapshot.data);
              },
        ),
      ),
      actions: <Widget>[
        SpringTextButton(
          onPressed: () => setState(() {
            _report = AudioDeviceReport.collect();
          }),
          child: const TrText('刷新'),
        ),
        SpringTextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const TrText('完成'),
        ),
      ],
    );
  }

  Widget _body(BuildContext context, AudioDeviceReport? report) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final TextStyle labelStyle =
        theme.textTheme.bodyMedium?.copyWith(color: apple.label) ??
        const TextStyle();
    final TextStyle valueStyle =
        theme.textTheme.bodySmall?.copyWith(color: apple.secondaryLabel) ??
        const TextStyle();
    final List<Widget> children = <Widget>[];
    if (report == null) {
      children.add(Text(context.tr('读取音频设备失败。'), style: valueStyle));
    } else {
      for (final AudioSessionAttribute attribute in report.attributes) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 84,
                  child: Text(context.tr(attribute.label), style: valueStyle),
                ),
                Expanded(child: Text(attribute.value, style: valueStyle)),
              ],
            ),
          ),
        );
      }
      if (report.error != null) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              context.tr('读取失败：${report.error}'),
              style: valueStyle.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
        );
      }
      if (report.outputs.isEmpty) {
        if (report.error == null) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                context.tr('当前平台不支持读取音频设备（仅 Android 与 iOS 支持）。'),
                style: valueStyle,
              ),
            ),
          );
        }
      } else {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 6),
            child: Text(
              context.tr('可用输出设备（${report.outputs.length}）'),
              style: labelStyle,
            ),
          ),
        );
        for (final AudioDeviceInfo device in report.outputs) {
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(device.name, style: labelStyle),
                  const SizedBox(height: 1),
                  Text(context.tr(device.typeLabel), style: valueStyle),
                  Text(
                    context.tr('ID：${device.id}'),
                    style: valueStyle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          );
        }
      }
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 360),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      ),
    );
  }
}

class _AppSliderRow extends StatelessWidget {
  const _AppSliderRow({
    super.key,
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.subtitle,
    this.divisions,
    this.action,
  });

  final String label;
  final String valueText;
  final String? subtitle;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final ValueChanged<double>? onChanged;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return TvFocusHighlight(
      borderRadius: BorderRadius.circular(10 * AppleShape.scaleOf(context)),
      child: Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: apple.separator, width: .5)),
        ),
        padding: const EdgeInsets.fromLTRB(16, 13, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    context.tr(label),
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: apple.label,
                    ),
                  ),
                ),
                if (action != null) ...<Widget>[
                  action!,
                  const SizedBox(width: 4),
                ],
                Text(
                  context.tr(valueText),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: apple.secondaryLabel,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ],
            ),
            if (subtitle != null) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                context.tr(subtitle!),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: apple.secondaryLabel,
                ),
              ),
            ],
            AccessibleSlider(
              semanticLabel: label,
              label: valueText,
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              detentFeedback: onChanged != null,
              onChanged: onChanged,
            ),
          ],
        ),
      ),
    );
  }
}

/// `#RRGGBB` label shown beside the custom accent swatch.
String _accentHex(Color color) =>
    '#${((color.toARGB32() & 0xFFFFFF).toRadixString(16)).padLeft(6, '0').toUpperCase()}';

/// Opens the custom-accent picker and persists the chosen colour.
Future<void> _pickAppAccent(BuildContext context, AppState state) async {
  final Color initial = state.accentColor ?? AppleColors.musicRed;
  final Color? picked = await showAppleDialog<Color>(
    context: context,
    builder: (BuildContext context) => _AppAccentDialog(initial: initial),
  );
  if (picked != null) await state.setAppAccent(picked);
}

/// Picks a picture, stores a copy and switches the backdrop to it.
Future<void> _pickBackgroundImage(
  BuildContext context,
  AppState state, [
  Future<String?> Function()? picker,
  bool player = false,
]) async {
  String? stored;
  try {
    stored = await (picker ?? pickCustomBackgroundImage)();
  } catch (_) {
    // No picker on this platform, or the copy failed; leave the setting as is.
    return;
  }
  if (stored == null) return;
  final String? previous = player
      ? state.playerBackgroundImagePath
      : state.backgroundImagePath;
  if (player) {
    await state.setPlayerBackgroundImage(stored);
    await state.setPlayerBackground(AppBackgroundMode.customImage);
  } else {
    await state.setAppBackgroundImage(stored);
    await state.setAppBackground(AppBackgroundMode.customImage);
  }
  if (previous != stored &&
      previous != state.playerBackgroundImagePath &&
      previous != state.backgroundImagePath) {
    await deleteCustomBackgroundImage(previous);
  }
}

Future<void> _editBackgroundImageCrop(
  BuildContext context,
  AppState state, {
  bool player = false,
}) async {
  final String? path = player
      ? state.playerBackgroundImagePath
      : state.backgroundImagePath;
  if (path == null || path.isEmpty) return;
  final result = await showAppleDialog<({double x, double y, double scale})>(
    context: context,
    builder: (_) => _BackgroundImageCropDialog(
      path: path,
      alignmentX: player
          ? state.playerBackgroundImageAlignmentX
          : state.backgroundImageAlignmentX,
      alignmentY: player
          ? state.playerBackgroundImageAlignmentY
          : state.backgroundImageAlignmentY,
      scale: player
          ? state.playerBackgroundImageScale
          : state.backgroundImageScale,
    ),
  );
  if (result == null) return;
  await state.setBackgroundImageTransform(
    player: player,
    alignmentX: result.x,
    alignmentY: result.y,
    scale: result.scale,
  );
}

class _BackgroundImageCropDialog extends StatefulWidget {
  const _BackgroundImageCropDialog({
    required this.path,
    required this.alignmentX,
    required this.alignmentY,
    required this.scale,
  });

  final String path;
  final double alignmentX;
  final double alignmentY;
  final double scale;

  @override
  State<_BackgroundImageCropDialog> createState() =>
      _BackgroundImageCropDialogState();
}

class _BackgroundImageCropDialogState
    extends State<_BackgroundImageCropDialog> {
  late double _x = widget.alignmentX;
  late double _y = widget.alignmentY;
  late double _scale = widget.scale;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(context.tr('调整背景图片')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                final double width = constraints.maxWidth;
                final double height = width * .56;
                return ClipRRect(
                  borderRadius: BorderRadius.circular(
                    14 * AppleShape.scaleOf(context),
                  ),
                  child: SizedBox(
                    width: width,
                    height: height,
                    child: GestureDetector(
                      onPanUpdate: (DragUpdateDetails details) {
                        setState(() {
                          _x = (_x - details.delta.dx / width * 2).clamp(
                            kBackgroundImageAlignmentMin,
                            kBackgroundImageAlignmentMax,
                          );
                          _y = (_y - details.delta.dy / height * 2).clamp(
                            kBackgroundImageAlignmentMin,
                            kBackgroundImageAlignmentMax,
                          );
                        });
                      },
                      child: ColoredBox(
                        color: scheme.surfaceContainerHighest,
                        child: Transform.scale(
                          scale: _scale,
                          alignment: Alignment(_x, _y),
                          child: Image(
                            image: backgroundImageProvider(widget.path),
                            width: width,
                            height: height,
                            fit: BoxFit.cover,
                            alignment: Alignment(_x, _y),
                            errorBuilder: (context, error, stack) =>
                                const Center(child: Icon(Icons.broken_image)),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Text(context.tr('放大')),
                Expanded(
                  child: Slider(
                    value: _scale,
                    min: kBackgroundImageScaleMin,
                    max: kBackgroundImageScaleMax,
                    divisions: 20,
                    label: '${_scale.toStringAsFixed(1)}×',
                    onChanged: (double value) => setState(() => _scale = value),
                  ),
                ),
                Text('${_scale.toStringAsFixed(1)}×'),
              ],
            ),
            Text(
              context.tr('拖动图片选择要展示的区域'),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.tr('取消')),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context).pop((x: _x, y: _y, scale: _scale)),
          child: Text(context.tr('保存')),
        ),
      ],
    );
  }
}

class _BackgroundPreferences extends StatelessWidget {
  const _BackgroundPreferences({
    required this.state,
    required this.player,
    this.picker,
  });
  final AppState state;
  final bool player;
  final Future<String?> Function()? picker;

  @override
  Widget build(BuildContext context) {
    final mode = _availableBackgroundMode(
      player ? state.playerBackground : state.backgroundMode,
    );
    final double reported = View.of(context).display.refreshRate;
    final double refresh = (reported.isFinite && reported > 0 ? reported : 60.0)
        .clamp(10, 1000);
    final double stored = player
        ? state.playerBackgroundFps
        : state.browseBackgroundFps;
    final double shown = (stored == 0 ? refresh : stored).clamp(10, refresh);
    final color = player
        ? state.playerBackgroundColor
        : state.browseBackgroundColor;
    final String? imagePath = player
        ? state.playerBackgroundImagePath
        : state.backgroundImagePath;
    final bool hasCustomImage =
        mode == AppBackgroundMode.customImage && imagePath != null;
    return Column(
      children: [
        if (player)
          _AppSettingRow(
            label: '正在播放页面',
            subtitle: mode.detail,
            trailing: SettingsChoice<AppBackgroundMode>(
              key: const ValueKey('player-background-mode'),
              value: mode,
              items: [
                for (final option in AppBackgroundMode.values.where(
                  (mode) =>
                      mode != AppBackgroundMode.windowsMica ||
                      supportsWindowsMica,
                ))
                  DropdownMenuItem(value: option, child: TrText(option.label)),
              ],
              onChanged: (value) {
                if (value == null) return;
                if (value == AppBackgroundMode.customImage &&
                    state.playerBackgroundImagePath == null) {
                  unawaited(_pickBackgroundImage(context, state, picker, true));
                } else {
                  unawaited(state.setPlayerBackground(value));
                }
              },
            ),
          ),
        if (!player &&
            mode != AppBackgroundMode.off &&
            mode != AppBackgroundMode.windowsMica)
          _AppSwitchRow(
            key: const ValueKey('background-dark-edge'),
            label: '背景暗边',
            subtitle: '在背景四周叠加一层暗角，让上层文字更清晰；关闭后背景色彩更均匀',
            value: state.backgroundDarkEdgeEnabled,
            onChanged: mode == AppBackgroundMode.off
                ? null
                : (bool value) =>
                      unawaited(state.setBackgroundDarkEdgeEnabled(value)),
          ),
        if (player && mode == AppBackgroundMode.customImage)
          _AppSettingRow(
            label: '背景图片',
            subtitle: '正在播放页面的背景图片',
            trailing: Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (state.playerBackgroundImagePath != null)
                  SpringTextButton(
                    key: const ValueKey('player-background-image-clear'),
                    onPressed: () async {
                      final path = state.playerBackgroundImagePath;
                      await state.setPlayerBackgroundImage(null);
                      await state.setPlayerBackground(AppBackgroundMode.off);
                      if (path != state.backgroundImagePath) {
                        await deleteCustomBackgroundImage(path);
                      }
                    },
                    child: const TrText('移除'),
                  ),
                if (state.playerBackgroundImagePath != null)
                  SpringTextButton(
                    key: const ValueKey('player-background-image-position'),
                    onPressed: () => unawaited(
                      _editBackgroundImageCrop(context, state, player: true),
                    ),
                    child: const TrText('调整位置'),
                  ),
                SpringOutlinedButton(
                  key: const ValueKey('player-background-image-pick'),
                  onPressed: () => unawaited(
                    _pickBackgroundImage(context, state, picker, true),
                  ),
                  child: TrText(
                    state.playerBackgroundImagePath == null ? '选择图片' : '更换',
                  ),
                ),
              ],
            ),
          ),
        if (mode == AppBackgroundMode.solidColor)
          _AppSettingRow(
            label: '背景颜色',
            subtitle: color == null ? '根据主题色生成' : '自定义',
            trailing: Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SpringTextButton(
                  onPressed: () =>
                      unawaited(state.setBackgroundColor(null, player: player)),
                  child: const TrText('跟随主题色'),
                ),
                _AppAccentSwatch(
                  color: color ?? Theme.of(context).colorScheme.primary,
                  onTap: () async {
                    final chosen = await showAppleDialog<Color>(
                      context: context,
                      builder: (_) => _AppAccentDialog(
                        initial: color ?? Theme.of(context).colorScheme.primary,
                      ),
                    );
                    if (chosen != null) {
                      await state.setBackgroundColor(chosen, player: player);
                    }
                  },
                ),
              ],
            ),
          ),
        if (mode == AppBackgroundMode.customImage)
          _AppSwitchRow(
            key: ValueKey(
              player
                  ? 'player-background-blur-enabled'
                  : 'background-blur-enabled',
            ),
            label: '启用背景模糊',
            subtitle: '只对自定义图片背景生效，默认关闭',
            value: player
                ? state.playerBackgroundBlurEnabled
                : state.backgroundBlurEnabled,
            onChanged: hasCustomImage
                ? (bool value) => unawaited(
                    state.setBackgroundBlurEnabled(value, player: player),
                  )
                : null,
          ),
        if (mode == AppBackgroundMode.customImage)
          _AppSliderRow(
            key: ValueKey(
              player ? 'player-background-blur' : 'background-blur',
            ),
            label: '背景模糊强度',
            valueText:
                '${(player ? state.playerBackgroundBlur : state.backgroundBlur).clamp(kBackgroundBlurMin, kBackgroundBlurMax).round()} px',
            subtitle: '只影响自定义图片背景',
            value: player ? state.playerBackgroundBlur : state.backgroundBlur,
            min: kBackgroundBlurMin,
            max: kBackgroundBlurMax,
            divisions: 16,
            onChanged: hasCustomImage
                ? (double value) =>
                      unawaited(state.setBackgroundBlur(value, player: player))
                : null,
          ),
        if (mode != AppBackgroundMode.off)
          _AppSliderRow(
            key: ValueKey(
              player ? 'player-background-opacity' : 'background-opacity',
            ),
            label: '背景不透明度',
            subtitle: '只调整背景材质或图片，不影响文字与按钮',
            valueText:
                '${((player ? state.playerBackgroundOpacity : state.backgroundOpacity) * 100).round()}%',
            value: player
                ? state.playerBackgroundOpacity
                : state.backgroundOpacity,
            min: 0,
            max: 1,
            divisions: 20,
            onChanged: (value) =>
                unawaited(state.setBackgroundOpacity(value, player: player)),
          ),
        if (mode == AppBackgroundMode.nowPlayingDynamic)
          _AppSwitchRow(
            key: ValueKey(
              player
                  ? 'player-background-follow-display'
                  : 'browse-background-follow-display',
            ),
            label: '跟随屏幕刷新率',
            subtitle: player ? '播放背景按当前屏幕刷新率运行' : '浏览背景按当前屏幕刷新率运行',
            value: stored == 0,
            onChanged: (value) => unawaited(
              state.setBackgroundFps(value ? 0 : refresh, player: player),
            ),
          ),
        if (mode == AppBackgroundMode.nowPlayingDynamic)
          _AppSliderRow(
            key: ValueKey(
              player ? 'player-background-fps' : 'browse-background-fps',
            ),
            label: player ? '播放背景帧率' : '浏览背景帧率',
            valueText: '${shown.round()} fps',
            value: shown,
            min: 10,
            max: refresh,
            divisions: (refresh - 10).round().clamp(1, 990),
            subtitle: '最低 10fps；关闭跟随屏幕后可手动调节',
            onChanged: stored == 0
                ? null
                : (value) =>
                      unawaited(state.setBackgroundFps(value, player: player)),
          ),
        if (player &&
            (mode == AppBackgroundMode.nowPlayingDynamic ||
                mode == AppBackgroundMode.nowPlayingStatic))
          _AppSliderRow(
            key: const ValueKey('player-background-quality'),
            label: '播放背景渲染精度',
            valueText: '${(state.playerBackgroundQuality * 100).round()}%',
            value: state.playerBackgroundQuality,
            min: .1,
            max: 1,
            divisions: 18,
            onChanged:
                mode == AppBackgroundMode.nowPlayingDynamic ||
                    mode == AppBackgroundMode.nowPlayingStatic
                ? (value) => unawaited(state.setPlayerBackgroundQuality(value))
                : null,
          ),
      ],
    );
  }
}

/// Opens the key recorder for [action] and persists the chosen combination.
class _AppAccentSwatch extends StatelessWidget {
  const _AppAccentSwatch({super.key, required this.color, required this.onTap});

  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return Semantics(
      button: true,
      label: context.tr('选择强调色'),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: TvTapTarget(
          onTap: onTap,
          borderRadius: BorderRadius.circular(15 * AppleShape.scaleOf(context)),
          focusScale: 1.12,
          child: GestureDetector(
            onTap: onTap,
            child: Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                border: Border.all(color: apple.separator, width: .75),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Hue/saturation/value picker for the custom accent.
class _AppAccentDialog extends StatefulWidget {
  const _AppAccentDialog({required this.initial});

  final Color initial;

  @override
  State<_AppAccentDialog> createState() => _AppAccentDialogState();
}

class _AppAccentDialogState extends State<_AppAccentDialog>
    with BuildSafeState<_AppAccentDialog> {
  static const List<Color> _presets = <Color>[
    AppleColors.musicRed,
    AppleColors.systemPink,
    AppleColors.systemPurple,
    AppleColors.systemBlue,
    AppleColors.systemTeal,
    AppleColors.systemGreen,
    AppleColors.systemOrange,
    AppleColors.systemYellow,
  ];

  late HSVColor _hsv = HSVColor.fromColor(widget.initial);

  Color get _color => _hsv.toColor();

  void _selectPreset(Color color) =>
      setState(() => _hsv = HSVColor.fromColor(color));

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return AlertDialog(
      title: const TrText('自定义主题色'),
      content: SizedBox(
        width: 320,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                height: 54,
                decoration: BoxDecoration(
                  color: _color,
                  borderRadius: BorderRadius.circular(
                    12 * AppleShape.scaleOf(context),
                  ),
                  border: Border.all(color: apple.separator, width: .5),
                ),
              ),
              const SizedBox(height: 14),
              for (int row = 0; row < 2; row++) ...<Widget>[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    for (final Color preset in _presets.skip(row * 4).take(4))
                      _AppPresetSwatch(
                        color: preset,
                        selected: preset.toARGB32() == _color.toARGB32(),
                        onTap: () => _selectPreset(preset),
                      ),
                  ],
                ),
                if (row == 0) const SizedBox(height: 10),
              ],
              _AppGradientSlider(
                label: '色相',
                value: _hsv.hue,
                max: 360,
                colors: const <Color>[
                  Color(0xFFFF0000),
                  Color(0xFFFFFF00),
                  Color(0xFF00FF00),
                  Color(0xFF00FFFF),
                  Color(0xFF0000FF),
                  Color(0xFFFF00FF),
                  Color(0xFFFF0000),
                ],
                onChanged: (double value) =>
                    setState(() => _hsv = _hsv.withHue(value)),
              ),
              _AppGradientSlider(
                label: '饱和度',
                value: _hsv.saturation,
                colors: <Color>[
                  Colors.white,
                  HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                ],
                onChanged: (double value) =>
                    setState(() => _hsv = _hsv.withSaturation(value)),
              ),
              _AppGradientSlider(
                label: '明度',
                value: _hsv.value,
                colors: <Color>[
                  Colors.black,
                  HSVColor.fromAHSV(1, _hsv.hue, _hsv.saturation, 1).toColor(),
                ],
                onChanged: (double value) =>
                    setState(() => _hsv = _hsv.withValue(value)),
              ),
              const SizedBox(height: 4),
              Text(
                _accentHex(_color),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: apple.secondaryLabel,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        SpringTextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const TrText('取消'),
        ),
        SpringFilledButton(
          onPressed: () => Navigator.of(context).pop(_color),
          child: const TrText('完成'),
        ),
      ],
    );
  }
}

class _AppPresetSwatch extends StatelessWidget {
  const _AppPresetSwatch({
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final Color check =
        ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;
    return Semantics(
      button: true,
      selected: selected,
      child: InkResponse(
        onTap: onTap,
        radius: 20,
        child: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? apple.label : apple.separator,
              width: selected ? 2 : .5,
            ),
          ),
          child: selected
              ? Icon(Icons.check_rounded, size: 18, color: check)
              : null,
        ),
      ),
    );
  }
}

/// A slider painted over its own gradient track.
class _AppGradientSlider extends StatelessWidget {
  const _AppGradientSlider({
    required this.label,
    required this.value,
    required this.colors,
    required this.onChanged,
    this.max = 1,
  });

  final String label;
  final double value;
  final double max;
  final List<Color> colors;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            context.tr(label),
            style: theme.textTheme.labelMedium?.copyWith(
              color: apple.secondaryLabel,
            ),
          ),
          SizedBox(
            height: 40,
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                Positioned(
                  left: 0,
                  right: 0,
                  child: Container(
                    height: 14,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: colors),
                      borderRadius: BorderRadius.circular(
                        7 * AppleShape.scaleOf(context),
                      ),
                      border: Border.all(color: apple.separator, width: .5),
                    ),
                  ),
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 14,
                    activeTrackColor: Colors.transparent,
                    inactiveTrackColor: Colors.transparent,
                    secondaryActiveTrackColor: Colors.transparent,
                    thumbColor: Colors.white,
                    overlayColor: Colors.white.withValues(alpha: .18),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 18,
                    ),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 9,
                      elevation: 2,
                    ),
                    tickMarkShape: SliderTickMarkShape.noTickMark,
                  ),
                  child: SemanticsPortal(
                    child: Slider(
                      value: value.clamp(0, max),
                      min: 0,
                      max: max,
                      onChanged: onChanged,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NetworkProxySection extends StatefulWidget {
  const _NetworkProxySection({required this.state});
  final AppState state;

  @override
  State<_NetworkProxySection> createState() => _NetworkProxySectionState();
}

class _NetworkProxySectionState extends State<_NetworkProxySection>
    with BuildSafeState<_NetworkProxySection> {
  ProxyMode _mode = SystemHttpProxy.currentMode;
  String _endpoint = SystemHttpProxy.customEndpoint;

  Future<void> _updateMode(ProxyMode mode) async {
    setState(() => _mode = mode);
    SystemHttpProxy.setMode(mode, endpoint: _endpoint);
    widget.state.pluginManager.notifyProxyUpdated(
      mode: mode,
      endpoint: _endpoint,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(SystemHttpProxy.prefKeyMode, mode.name);
  }

  Future<void> _editEndpoint() async {
    final result = await showAppleDialog<String>(
      context: context,
      builder: (BuildContext context) =>
          _ProxyEndpointDialog(initial: _endpoint),
    );
    if (result != null && mounted) {
      final String trimmed = result.trim().isEmpty
          ? SystemHttpProxy.defaultEndpoint
          : result.trim();
      setState(() => _endpoint = trimmed);
      SystemHttpProxy.setMode(_mode, endpoint: trimmed);
      widget.state.pluginManager.notifyProxyUpdated(
        mode: _mode,
        endpoint: trimmed,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(SystemHttpProxy.prefKeyEndpoint, trimmed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return RadioGroup<ProxyMode>(
      groupValue: _mode,
      onChanged: (ProxyMode? value) {
        if (value != null) unawaited(_updateMode(value));
      },
      child: AppleGroupedCard(
        margin: EdgeInsets.zero,
        child: Column(
          children: <Widget>[
            AppleListTile(
              key: const ValueKey('network-proxy-direct'),
              padding: SettingsSpacing.rowPadding,
              minHeight: SettingsSpacing.rowMinHeight,
              leading: const Radio<ProxyMode>(value: ProxyMode.direct),
              title: context.tr('不使用代理'),
              subtitle: context.tr('直接连接到网络目标'),
              onTap: () => unawaited(_updateMode(ProxyMode.direct)),
            ),
            AppleListTile(
              key: const ValueKey('network-proxy-system'),
              padding: SettingsSpacing.rowPadding,
              minHeight: SettingsSpacing.rowMinHeight,
              leading: const Radio<ProxyMode>(value: ProxyMode.system),
              title: context.tr('使用系统代理'),
              subtitle: context.tr('遵循操作系统的网络代理设置（默认）'),
              onTap: () => unawaited(_updateMode(ProxyMode.system)),
            ),
            AppleListTile(
              key: const ValueKey('network-proxy-custom'),
              padding: SettingsSpacing.rowPadding,
              minHeight: SettingsSpacing.rowMinHeight,
              leading: const Radio<ProxyMode>(value: ProxyMode.custom),
              title: context.tr('手动配置代理'),
              subtitle: context.tr('通过指定的 HTTP 或 SOCKS 代理路由外部流量'),
              onTap: () => unawaited(_updateMode(ProxyMode.custom)),
            ),
            if (_mode == ProxyMode.custom)
              AppleListTile(
                padding: SettingsSpacing.rowPadding,
                minHeight: SettingsSpacing.rowMinHeight,
                key: const ValueKey('open-proxy-endpoint-dialog'),
                title: context.tr('代理服务器地址'),
                subtitle: _endpoint,
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _editEndpoint,
              ),
          ],
        ),
      ),
    );
  }
}

class _LuaVmInstructionLimitDialog extends StatefulWidget {
  const _LuaVmInstructionLimitDialog({required this.initial});
  final int initial;

  @override
  State<_LuaVmInstructionLimitDialog> createState() =>
      _LuaVmInstructionLimitDialogState();
}

class _LuaVmInstructionLimitDialogState
    extends State<_LuaVmInstructionLimitDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: '${widget.initial}',
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final value = int.tryParse(_controller.text.trim());
    if (value == null ||
        (value != kLuaVmInstructionLimitUnlimited &&
            value < kLuaVmInstructionLimitMin)) {
      setState(() => _error = '请输入 -1，或不小于 $kLuaVmInstructionLimitMin 的整数。');
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const TrText('Lua VM 最大指令数'),
    content: SizedBox(
      width: 360,
      child: TextField(
        key: const ValueKey('lua-vm-instruction-limit-input'),
        controller: _controller,
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(signed: true),
        decoration: InputDecoration(
          hintText: context.tr('输入 -1 表示无限制'),
          helperText: context.tr('范围为 -1 或 10000 至 Int.MAX_VALUE'),
          errorText: _error,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
        onSubmitted: (_) => _save(),
      ),
    ),
    actions: <Widget>[
      SpringTextButton(
        onPressed: () => _controller.text = '$kLuaVmInstructionLimitDefault',
        child: const TrText('恢复默认'),
      ),
      SpringTextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const TrText('取消'),
      ),
      SpringTextButton(onPressed: _save, child: const TrText('保存')),
    ],
  );
}

class _ProxyEndpointDialog extends StatefulWidget {
  const _ProxyEndpointDialog({required this.initial});
  final String initial;

  @override
  State<_ProxyEndpointDialog> createState() => _ProxyEndpointDialogState();
}

class _ProxyEndpointDialogState extends State<_ProxyEndpointDialog>
    with BuildSafeState<_ProxyEndpointDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const TrText('代理服务器地址'),
      contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: context.tr('输入代理地址，例如 http://127.0.0.1:7890'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        SpringTextButton(
          onPressed: () => _controller.text = SystemHttpProxy.defaultEndpoint,
          child: const TrText('恢复默认'),
        ),
        SpringTextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const TrText('取消'),
        ),
        SpringTextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const TrText('保存'),
        ),
      ],
    );
  }
}
