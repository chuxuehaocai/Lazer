// i18n:data — interface strings declared here are translated at their render sites.
/// Interface preferences shared by the shell and the settings page: which
/// presentation the app forces, how large the interface is drawn, and which
/// device form the density is tuned for.
library;

import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart' show TargetPlatform, kIsWeb;

/// Window width below which the shell normally switches to its compact
/// (phone) presentation: bottom tab bar, floating transport, pushed details.
const double kCompactBreakpoint = 720;

/// Width at which the shell has enough room for a tablet rail and content
/// pane, while still needing the narrower tablet composition.
const double kTabletBreakpoint = 1024;

const double kBackgroundImageAlignmentMin = -1;
const double kBackgroundImageAlignmentMax = 1;
const double kBackgroundImageScaleMin = 1;
const double kBackgroundImageScaleMax = 3;
const double kBackgroundBlurMin = 0;
const double kBackgroundBlurMax = 32;

/// 全局圆角大小，单位 px：0 = 全直角，16 = 组件原本的圆角，32 = 加倍。
///
/// 内部仍然是系数（px / 16，见 theme/shape_scale.dart），但设置页显示 px：
/// 「16 px」比「100%」更容易判断自己调到了多圆。
const double kCornerPxMin = 0;
const double kCornerPxMax = 32;
const double kCornerPxDefault = 16;
const double kHeaderOpacityMin = 0.25;
const double kHeaderOpacityMax = 1;
const double kHeaderOpacityDefault = 0.72;
const double kHeaderBlurMin = 0;
const double kHeaderBlurMax = 32;
const double kHeaderBlurDefault = 14;
const double kBottomBarBlurMin = 0;
const double kBottomBarBlurMax = 32;
const double kBottomBarBlurDefault = 14;

/// Lua VM instruction budget used by plugin calls and the developer console.
/// -1 disables the budget. Other values are clamped to the supported range.
const int kLuaVmInstructionLimitUnlimited = -1;
const int kLuaVmInstructionLimitMin = 10000;
// JavaScript settings values must round-trip as exact integers; the native VM
// keeps its full signed 64-bit budget. The separate -1 sentinel is unchanged.
const int kLuaVmInstructionLimitMax = kIsWeb ? 0x1FFFFFFFFFFFFF : (-1 >>> 1);
const int kLuaVmInstructionLimitDefault = 250000;

int normalizeLuaVmInstructionLimit(int value) {
  if (value == kLuaVmInstructionLimitUnlimited) {
    return kLuaVmInstructionLimitUnlimited;
  }
  return value.clamp(kLuaVmInstructionLimitMin, kLuaVmInstructionLimitMax);
}

/// Inline window-capsule paint: the backdrop blur it may run, the tint
/// opacity that blur sits behind, and the optional custom tint colour.
///
/// The default opacity follows the page header's (72%): opaque enough that the
/// caption glyphs always read, transparent enough that the blur underneath is
/// actually visible.
const double kWindowChromeBlurMin = 0;
const double kWindowChromeBlurMax = 32;
const double kWindowChromeBlurDefault = 14;
const double kWindowChromeOpacityMin = 0.2;
const double kWindowChromeOpacityMax = 1;
const double kWindowChromeOpacityDefault = 0.72;

/// How many cards the library lays its playlists out in per row.
///
/// `0` asks the grid to follow the window width — the density the library
/// opens with — while the other entries are the fixed counts 歌单排列 offers.
const List<int> kPlaylistColumnChoices = <int>[0, 2, 3, 4, 5, 6];

/// Widest fixed count 歌单排列 offers.
const int kPlaylistColumnsMax = 6;

/// How the shell picks its accent palette.
///
/// [fixed] uses the active layout's default accent. [nowPlaying] derives the accent and
/// ambient tint from the current cover, matching the app's album-led chrome.
/// [custom] uses the colour the listener picked in Settings.
enum AppPaletteMode { fixed, nowPlaying, custom }

extension AppPaletteModeLabels on AppPaletteMode {
  /// Chinese source string, translated through `context.tr`.
  String get label => switch (this) {
    AppPaletteMode.fixed => '默认',
    AppPaletteMode.nowPlaying => '跟随当前歌曲',
    AppPaletteMode.custom => '自定义',
  };

  String get detail => switch (this) {
    AppPaletteMode.fixed => '随界面布局使用默认强调色',
    AppPaletteMode.nowPlaying => '由当前封面主色生成强调色与浏览背景',
    AppPaletteMode.custom => '使用你挑选的强调色',
  };

  /// Parses a persisted [name]; unknown or missing values keep the fixed
  /// scheme.
  static AppPaletteMode parse(String? name) => AppPaletteMode.values.firstWhere(
    (AppPaletteMode mode) => mode.name == name,
    orElse: () => AppPaletteMode.fixed,
  );
}

/// How the app shell paints its page backdrop.
///
/// The flowing album-colour canvas is ported from the Lazer project's
/// `AlbumFlowBackground`; [nowPlayingDynamic] animates it, [nowPlayingStatic]
/// freezes the palette to one flat base, [customImage] paints a picture the
/// listener chose, and [off] leaves the theme surface.
enum AppBackgroundMode {
  nowPlayingDynamic,
  nowPlayingStatic,
  customImage,
  solidColor,
  windowsMica,
  off,
}

extension AppBackgroundModeLabels on AppBackgroundMode {
  /// Chinese source string, translated through `context.tr`.
  String get label => switch (this) {
    AppBackgroundMode.nowPlayingDynamic => '跟随当前歌曲（流动）',
    AppBackgroundMode.nowPlayingStatic => '静态背景',
    AppBackgroundMode.customImage => '自定义图片',
    AppBackgroundMode.solidColor => '纯色背景',
    AppBackgroundMode.windowsMica => 'Windows DWM 云母材质',
    AppBackgroundMode.off => '不使用',
  };

  String get detail => switch (this) {
    AppBackgroundMode.nowPlayingDynamic => '使用当前歌曲封面主色渲染整页画布',
    AppBackgroundMode.nowPlayingStatic => '用动态背景生成一帧，保留为静态背景',
    AppBackgroundMode.customImage => '使用你选择的图片铺满整页',
    AppBackgroundMode.solidColor => '自选背景颜色，或根据主题色生成',
    AppBackgroundMode.windowsMica => '由 Windows 合成桌面云母材质，不支持时使用主题底色',
    AppBackgroundMode.off => '关闭画布，只保留主题底色',
  };

  /// Parses a persisted [name]; unknown or missing values keep the app's
  /// default — no backdrop — so a fresh install never paints the canvas.
  static AppBackgroundMode parse(String? name) =>
      AppBackgroundMode.values.firstWhere(
        (AppBackgroundMode mode) => mode.name == name,
        orElse: () => AppBackgroundMode.off,
      );
}

// ---------------------------------------------------------------------------
// Dynamic background precision
// ---------------------------------------------------------------------------

/// Mesh the flowing album canvas is authored at full precision: 28x18 quads,
/// i.e. 551 warped vertices over the whole page.
const int kFlowMeshColumns = 28;
const int kFlowMeshRows = 18;

/// Smallest precision the `动态背景渲染精度` slider offers.
const double kDynamicBackgroundQualityMin = 0.1;

/// Largest precision: the mesh exactly as it is authored.
const double kDynamicBackgroundQualityMax = 1;

/// One slider notch, five percent.
const double kDynamicBackgroundQualityStep = 0.05;

/// Default mesh precision. Frame cadence is controlled independently by the
/// background FPS setting, which can follow every display refresh.
const double kDynamicBackgroundQualityDefault = 0.8;

/// Clamps to the supported range and snaps to [kDynamicBackgroundQualityStep],
/// so the slider and a persisted value always agree.
double normalizeDynamicBackgroundQuality(double value) {
  if (!value.isFinite) return kDynamicBackgroundQualityDefault;
  final double snapped =
      (value / kDynamicBackgroundQualityStep).roundToDouble() *
      kDynamicBackgroundQualityStep;
  final double clamped = snapped.clamp(
    kDynamicBackgroundQualityMin,
    kDynamicBackgroundQualityMax,
  );
  return (clamped * 100).roundToDouble() / 100;
}

/// Mesh geometry at a precision setting, independent of animation frame rate.
class DynamicBackgroundPrecision {
  const DynamicBackgroundPrecision({
    required this.quality,
    required this.columns,
    required this.rows,
  });

  /// The normalized 0.1 … 1.0 setting this plan was derived from.
  final double quality;

  /// Mesh quads across and down the canvas.
  final int columns;
  final int rows;

  factory DynamicBackgroundPrecision.of(double quality) {
    final double q = normalizeDynamicBackgroundQuality(quality);
    return DynamicBackgroundPrecision(
      quality: q,
      // Four quads across and three down is the floor: below that the warp
      // stops reading as a mesh and the vertices become visible corners.
      columns: math.max(4, (kFlowMeshColumns * q).round()),
      rows: math.max(3, (kFlowMeshRows * q).round()),
    );
  }

  /// Vertices the painter uploads per frame.
  int get vertexCount => (columns + 1) * (rows + 1);

  @override
  bool operator ==(Object other) =>
      other is DynamicBackgroundPrecision &&
      other.quality == quality &&
      other.columns == columns &&
      other.rows == rows;

  @override
  int get hashCode => Object.hash(quality, columns, rows);
}

/// How the shell picks between the desktop and the mobile presentation.
enum AppUiMode {
  /// Follow the window width — the desktop shell on wide windows, the compact
  /// one on narrow windows.
  auto,

  /// Always draw the desktop shell, whatever the window width.
  desktop,

  /// Always draw the compact shell, whatever the window width.
  mobile,
}

/// The single layout choice exposed to users. `auto` follows the operating
/// system and available window size; the other values are useful when a
/// detachable tablet or desktop window should keep one composition.
enum AppLayoutStyle { auto, phone, tablet, desktop, tv }

enum DesktopTitleBarStyle { inline, classic }

extension DesktopTitleBarStyleLabels on DesktopTitleBarStyle {
  String get label => switch (this) {
    DesktopTitleBarStyle.inline => 'Inline 内联标题栏',
    DesktopTitleBarStyle.classic => '经典标题栏',
  };

  static DesktopTitleBarStyle parse(String? value) =>
      DesktopTitleBarStyle.values.firstWhere(
        (style) => style.name == value,
        orElse: () => DesktopTitleBarStyle.inline,
      );
}

enum AppTabletRailPosition { left, right }

extension AppTabletRailPositionLabels on AppTabletRailPosition {
  String get label => switch (this) {
    AppTabletRailPosition.left => '左侧',
    AppTabletRailPosition.right => '右侧',
  };

  static AppTabletRailPosition parse(String? name) =>
      AppTabletRailPosition.values.firstWhere(
        (AppTabletRailPosition position) => position.name == name,
        orElse: () => AppTabletRailPosition.left,
      );
}

extension AppLayoutStyleLabels on AppLayoutStyle {
  String get label => switch (this) {
    AppLayoutStyle.auto => '自动选择',
    AppLayoutStyle.phone => '手机端',
    AppLayoutStyle.tablet => '平板端',
    AppLayoutStyle.desktop => '桌面端',
    AppLayoutStyle.tv => '电视端',
  };

  String get detail => switch (this) {
    AppLayoutStyle.auto => '由系统与窗口尺寸选择最合适的布局',
    AppLayoutStyle.phone => '底部胶囊导航与紧凑播放条',
    AppLayoutStyle.tablet => '左侧胶囊导航与内容分栏',
    AppLayoutStyle.desktop => '桌面侧栏与完整播放控制',
    AppLayoutStyle.tv => '适合遥控器与远距离观看的大屏布局',
  };

  static AppLayoutStyle parse(String? name) => AppLayoutStyle.values.firstWhere(
    (AppLayoutStyle style) => style.name == name,
    orElse: () => AppLayoutStyle.auto,
  );
}

/// What closing the desktop window should do when the choice was remembered.
enum DesktopCloseAction { ask, background, exit }

/// What the TV remote's double-back action does at the browse root.
enum TvExitAction { background, exit }

extension TvExitActionLabels on TvExitAction {
  static TvExitAction parse(String? value) => TvExitAction.values.firstWhere(
    (TvExitAction action) => action.name == value,
    orElse: () => TvExitAction.background,
  );

  String get label => switch (this) {
    TvExitAction.background => '退到后台并继续播放',
    TvExitAction.exit => '退出应用并停止播放',
  };

  String get detail => switch (this) {
    TvExitAction.background => '双击返回后隐藏应用，音乐继续播放',
    TvExitAction.exit => '双击返回后关闭应用和当前播放',
  };
}

extension DesktopCloseActionLabels on DesktopCloseAction {
  static DesktopCloseAction parse(String? value) =>
      DesktopCloseAction.values.firstWhere(
        (DesktopCloseAction action) => action.name == value,
        orElse: () => DesktopCloseAction.ask,
      );

  String get label => switch (this) {
    DesktopCloseAction.ask => '每次询问',
    DesktopCloseAction.background => '仅关闭窗口并后台运行',
    DesktopCloseAction.exit => '退出进程',
  };

  String get detail => switch (this) {
    DesktopCloseAction.ask => '点击关闭按钮时询问操作',
    DesktopCloseAction.background => '关闭窗口后继续播放并保留系统托盘控制',
    DesktopCloseAction.exit => '关闭窗口时退出 Lazer 和播放服务',
  };
}

extension AppUiModeLabels on AppUiMode {
  /// Chinese source string, translated through `context.tr`.
  String get label => switch (this) {
    AppUiMode.auto => '自动选择',
    AppUiMode.desktop => '强制桌面端',
    AppUiMode.mobile => '强制移动端',
  };

  String get detail => switch (this) {
    AppUiMode.auto => '按窗口宽度在桌面端和移动端之间切换',
    AppUiMode.desktop => '始终显示左侧导航栏和桌面播放条',
    AppUiMode.mobile => '始终显示底部标签栏和紧凑播放条',
  };

  /// Parses a persisted [name]; unknown or missing values fall back to
  /// [AppUiMode.auto].
  static AppUiMode parse(String? name) => AppUiMode.values.firstWhere(
    (AppUiMode mode) => mode.name == name,
    orElse: () => AppUiMode.auto,
  );
}

/// Whether a surface should draw the shared phone presentation.
///
/// [width] is the available width after interface scaling. A desktop/tablet
/// preference cannot force controls into a window narrower than the phone
/// breakpoint. Explicit television layouts keep their remote-first chrome.
bool useCompactLayout(
  AppUiMode mode,
  double width, {
  AppLayoutStyle layoutStyle = AppLayoutStyle.auto,
}) {
  if (layoutStyle == AppLayoutStyle.tv) return false;
  if (width < kCompactBreakpoint) return true;
  return layoutStyle == AppLayoutStyle.phone ||
      (layoutStyle == AppLayoutStyle.auto && mode == AppUiMode.mobile);
}

/// Tablet keeps a navigation rail and a full content pane without spending
/// the width of the desktop source list. Forced desktop/mobile modes retain
/// their explicit choice where the available width can accommodate it.
bool useTabletLayout(
  AppUiMode mode,
  double width, {
  AppLayoutStyle layoutStyle = AppLayoutStyle.auto,
}) {
  if (useCompactLayout(mode, width, layoutStyle: layoutStyle)) return false;
  if (layoutStyle == AppLayoutStyle.tablet) return true;
  if (layoutStyle != AppLayoutStyle.auto) return false;
  // Android and iOS tablets use the tablet composition by default. In a
  // desktop window the same breakpoint keeps the layout from becoming airy.
  return mode == AppUiMode.auto && width < kTabletBreakpoint;
}

// ---------------------------------------------------------------------------
// DPI scaling
// ---------------------------------------------------------------------------

/// Smallest interface scale the settings slider offers.
const double kDpiScaleMin = 0.8;

/// Largest interface scale the settings slider offers.
const double kDpiScaleMax = 1.75;

/// Grid the scale snaps to — one slider notch, i.e. five percent.
const double kDpiScaleStep = 0.05;

/// The 1× baseline: logical pixels exactly as the platform reports them.
const double kDpiScaleDefault = 1;

/// Large-screen components at the default DPI: 20% larger than the previous
/// 0.7 baseline, with manual/automatic DPI still applied on top.
const double kLargeScreenComponentScale = 0.84;

/// Clamps to the supported range and snaps to [kDpiScaleStep] so the slider
/// and a persisted value always agree.
double normalizeDpiScale(double value) {
  if (!value.isFinite) return kDpiScaleDefault;
  final double snapped =
      (value / kDpiScaleStep).roundToDouble() * kDpiScaleStep;
  final double clamped = snapped.clamp(kDpiScaleMin, kDpiScaleMax);
  return (clamped * 100).roundToDouble() / 100;
}

/// Largest scale the automatic mode will pick. The estimate only ever grows
/// the interface, so this is the ceiling for very large workspaces.
const double kAutoDpiScaleMax = 1.75;

/// The workspace the 1× layout is tuned for: a 1920×1080 logical desktop.
const double kDpiReferenceArea = 1920 * 1080;

/// Estimates the interface scale a workspace needs.
///
/// High-resolution displays running at a 100% system scale report a large
/// logical workspace, which renders the app physically small. The estimate
/// therefore scales with the square root of the workspace area relative to a
/// 1080p reference — the same factor as the diagonal, so 2560×1440 lands at
/// about 1.35× and 3840×2160 at the 1.75× ceiling. Small workspaces keep 1×,
/// and the result is never below it: an explicit user or system choice to
/// shrink the interface is respected instead of being second-guessed.
double dpiScaleForWorkspace(Size workspace) {
  final double area = workspace.width * workspace.height;
  if (!area.isFinite || area <= 0) return kDpiScaleDefault;
  final double estimate = math.sqrt(area / kDpiReferenceArea);
  if (estimate <= 1) return kDpiScaleDefault;
  return normalizeDpiScale(estimate.clamp(1, kAutoDpiScaleMax));
}

// ---------------------------------------------------------------------------
// Device form
// ---------------------------------------------------------------------------

/// Which device the interface is drawn for.
///
/// The interface is designed at desktop density: a 15 px body, 48 px controls,
/// rows a mouse can hit. A car head unit is a different place to use it — the
/// screen is large but sits an arm's length away behind glass, it is touched in
/// motion, and its pixels are not dense (a 1280×720 or 1920×720 panel reports a
/// 100% density, so the same logical pixels are physically big but far away).
/// The car profile answers that with a larger interface floor and roomier
/// controls. A television keeps the standard interface scale — its panel is
/// already large — and instead adds remote navigation: the TV profile turns
/// every tap target into a directional focus stop.
enum AppSurface {
  /// Recognise a head unit or television from the platform and switch by
  /// itself.
  auto,

  /// Whatever density the platform reports.
  standard,

  /// Large, arm's-length controls, whatever the platform reports.
  car,

  /// Ten-foot interface for a television, driven by a D-pad remote.
  tv,
}

extension AppSurfaceLabels on AppSurface {
  /// Chinese source string, translated through `context.tr`.
  String get label => switch (this) {
    AppSurface.auto => '自动选择',
    AppSurface.standard => '标准',
    AppSurface.car => '车机',
    AppSurface.tv => '大屏幕模式',
  };

  String get detail => switch (this) {
    AppSurface.auto => '在 Android 车机或电视上自动切换；电视默认进入大屏幕模式',
    AppSurface.standard => '按平台上报的密度显示，桌面与手机默认如此',
    AppSurface.car => '放大界面与控件，适合远距离、行进中的触控',
    AppSurface.tv => '十英尺界面：方向键浏览，封面与文字为沙发距离重排',
  };

  /// Parses a persisted [name]; unknown or missing values fall back to
  /// [AppSurface.auto].
  static AppSurface parse(String? name) => AppSurface.values.firstWhere(
    (AppSurface surface) => surface.name == name,
    orElse: () => AppSurface.auto,
  );
}

/// Smallest interface scale the car profile allows.
///
/// A head unit is read from a metre away, through glass, while the car moves:
/// 1× desktop density is what made the interface look tiny there. The floor is
/// a starting point the DPI slider can still raise.
const double kCarScaleMin = 1.35;

/// Physical pixels below which a display is never a head unit.
const Size kCarMinPhysicalSize = Size(960, 540);

/// Highest device pixel ratio a head unit reports. Phones report 2–3.5×, so a
/// 1× panel is either an embedded/10-foot display or an old, low-density one —
/// both of which want the larger treatment.
const double kCarMaxDevicePixelRatio = 1.5;

/// Best-effort head-unit recognition.
///
/// The app cannot ask Android whether it is running on a vehicle head unit
/// without platform code, so this reads the shape such a device always has:
/// an embedded Android panel that renders at (or near) one physical pixel per
/// logical pixel, is landscape, and is at least 960×540. Android TV boxes pass
/// the same test and want the same large, far-viewed interface, so they share
/// it; phones (density ≥ 2) and portrait tablets never match. Desktop
/// platforms are excluded on purpose — a window's size says nothing about the
/// display behind it, so there the choice stays manual.
bool looksLikeCarDisplay({
  required TargetPlatform platform,
  required Size physicalSize,
  required double devicePixelRatio,
}) {
  if (platform != TargetPlatform.android) return false;
  if (!devicePixelRatio.isFinite || devicePixelRatio <= 0) return false;
  if (devicePixelRatio > kCarMaxDevicePixelRatio) return false;
  if (physicalSize.width < kCarMinPhysicalSize.width) return false;
  if (physicalSize.height < kCarMinPhysicalSize.height) return false;
  // Head units are mounted in landscape; a portrait window is not one.
  return physicalSize.width > physicalSize.height;
}

/// Whether the car profile is in effect for [surface], given the platform's
/// own answer ([detected]).
bool carSurfaceActive(AppSurface surface, {required bool detected}) =>
    switch (surface) {
      AppSurface.car => true,
      AppSurface.standard || AppSurface.tv => false,
      AppSurface.auto => detected,
    };

/// Whether the television interaction profile is in effect for [surface].
///
/// [detected] is the platform's answer — a Leanback/television Android device.
bool tvSurfaceActive(AppSurface surface, {required bool detected}) =>
    switch (surface) {
      AppSurface.tv => true,
      AppSurface.standard || AppSurface.car => false,
      AppSurface.auto => detected,
    };

/// The density profile the shell draws for.
enum DeviceProfile { standard, car, tv }

/// Resolves [surface] against what the platform reports.
///
/// An explicit choice always wins. In [AppSurface.auto] a television takes
/// priority over the car heuristic: both have large, low-density landscape
/// panels, but only the television is driven by a D-pad remote.
DeviceProfile resolveDeviceProfile(
  AppSurface surface, {
  required bool television,
  required bool car,
}) => switch (surface) {
  AppSurface.tv => DeviceProfile.tv,
  AppSurface.car => DeviceProfile.car,
  AppSurface.standard => DeviceProfile.standard,
  AppSurface.auto =>
    television
        ? DeviceProfile.tv
        : car
        ? DeviceProfile.car
        : DeviceProfile.standard,
};

/// The smallest interface scale the active profile allows.
///
/// Only the car profile raises the floor. A television keeps the standard
/// scale: its panel is already large, and the user can still enlarge it with
/// the DPI slider.
double dpiScaleFloor({required bool car}) => car ? kCarScaleMin : kDpiScaleMin;
