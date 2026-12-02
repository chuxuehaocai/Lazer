import '../widgets/build_safe_state.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import '../animation/apple_spring.dart';

import '../data/models.dart';
import '../l10n/app_localizations.dart';
import '../state/ui_preferences.dart' show kCompactBreakpoint;
import '../storage/cross_platform_playlist_store.dart';
import '../theme/apple_design.dart';
import '../theme/adaptive_contrast.dart';
import '../theme/font_preferences.dart';
import '../tv/tv_mode.dart';
import 'layout_system.dart';
import '../widgets/interaction_feedback.dart';
import '../utils/artwork.dart';
import '../widgets/apple_ui.dart';
import '../widgets/artwork_image.dart';
import '../widgets/artwork_reveal.dart';
import '../widgets/copyable_song_title.dart';
import '../widgets/cover_transition.dart';
import '../widgets/current_track_indicator.dart';
import '../theme/lazer_theme.dart';
import '../theme/shape_scale.dart';

export '../widgets/current_track_indicator.dart';

/// `mm:ss` for transport labels.
String formatDuration(Duration value) {
  final int seconds = value.inSeconds.clamp(0, 359999);
  final int minutes = seconds ~/ 60;
  final int rest = seconds % 60;
  return '$minutes:${rest.toString().padLeft(2, '0')}';
}

/// The display names of a track's credited artists, falling back to the
/// denormalised artist line.
String artistNames(Track track) {
  final List<String> names = <String>[
    for (final ArtistRef artist in track.artists)
      if (artist.hasIdentity && artist.name.trim().isNotEmpty)
        artist.name.trim(),
  ];
  return names.isEmpty ? track.artist : names.join(' / ');
}

/// Horizontal page margin for compact and tablet layouts; wide desktop pages
/// keep a little more breathing room around their reading column.
double pageInset(BuildContext context) => lazerPageInset(context);

/// Rounded album artwork with an Apple-like neutral placeholder.
///
/// 封面默认跟随「设置 → 圆角大小」：卡片圆角是多少，封面就是多少。
/// 需要固定形状的地方（头像、拼贴里被外层裁掉的小块）显式传
/// `followCornerSetting: false`，仍用 [radius] × 组件系数。
class AppCover extends StatelessWidget {
  const AppCover({
    super.key,
    this.url,
    this.size,
    this.radius = 8,
    this.iconSize = 20,
    this.fadeIn = false,
    this.followCornerSetting = true,
  });

  final String? url;
  final double? size;
  final double radius;
  final double iconSize;
  final bool fadeIn;
  final bool followCornerSetting;

  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final double requested = followCornerSetting
        ? AppleShape.cardRadiusOf(context, LazerThemeTokens.of(context))
        : radius * AppleShape.scaleOf(context);
    // 缩略图不让角撑满整张图：44 px 的列表小封面在 24 px 设置下会变成圆形。
    // 上限取短边的四分之一，大封面（歌单/专辑）仍然完全跟着设置走。
    final double corner = size == null
        ? requested
        : (requested > size! / 4 ? size! / 4 : requested);
    final String? resolved = artworkUrlForSize(
      url,
      logicalEdge: size ?? 1024,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
    );
    final Widget fallback = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[apple.tertiaryFill, apple.secondaryFill],
        ),
        borderRadius: BorderRadius.circular(corner),
      ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: iconSize,
          color: apple.tertiaryLabel,
        ),
      ),
    );
    final Widget art = resolved == null || resolved.isEmpty
        ? fallback
        : Image(
            image: ArtworkImage.forSize(
              resolved,
              logicalEdge: size,
              devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
            ),
            fit: BoxFit.cover,
            gaplessPlayback: true,
            frameBuilder: !fadeIn
                ? null
                : (context, child, frame, synchronous) => ArtworkReveal(
                    key: ValueKey(resolved),
                    ready: frame != null,
                    synchronous: synchronous,
                    placeholder: fallback,
                    child: child,
                  ),
            errorBuilder:
                (BuildContext context, Object? error, StackTrace? _) =>
                    fallback,
          );
    final Widget clipped = ClipRRect(
      borderRadius: BorderRadius.circular(corner),
      child: size == null ? art : SizedBox.square(dimension: size, child: art),
    );
    // A whisper of a border keeps white cover art from dissolving into the
    // light grouped background, matching the Hairline Apple applies to media.
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(corner),
        border: Border.all(
          color: apple.separator.withValues(alpha: .35),
          width: .5,
        ),
      ),
      child: clipped,
    );
  }
}

final Map<(TextStyle?, TextStyle?, TextScaler, TextDirection), double>
_mediaCardCaptionHeights = {};

/// Space for an artwork card's two caption lines at the active font size.
/// Horizontal shelves need a bounded height, including accessibility scaling.
double mediaCardCaptionHeight(BuildContext context, {TextStyle? titleStyle}) {
  final textTheme = Theme.of(context).textTheme;
  final title = titleStyle ?? textTheme.bodyMedium;
  final scaler = MediaQuery.textScalerOf(context);
  final direction = Directionality.of(context);
  final key = (title, textTheme.bodySmall, scaler, direction);
  final cached = _mediaCardCaptionHeights[key];
  if (cached != null) return cached;
  double lineHeight(TextStyle? style) {
    final painter = TextPainter(
      text: TextSpan(text: 'Ag国', style: style),
      textDirection: direction,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final height = painter.height;
    painter.dispose();
    return height;
  }

  final height = 9 + lineHeight(title) + lineHeight(textTheme.bodySmall);
  if (_mediaCardCaptionHeights.length >= 16) {
    _mediaCardCaptionHeights.remove(_mediaCardCaptionHeights.keys.first);
  }
  return _mediaCardCaptionHeights[key] = height;
}

bool compactBrowsePresentation(BuildContext context) =>
    !largeScreenModeOf(context) &&
    ((Theme.of(context).extension<AppThemePresentation>()?.compact ?? false) ||
        MediaQuery.sizeOf(context).width < kCompactBreakpoint);

double mediaTrackCardHeight(BuildContext context, {bool compact = false}) =>
    (mediaCardCaptionHeight(context) + (compact ? 7 : 9)).clamp(
      compact ? 66 : 72,
      double.infinity,
    );

/// A playlist card in the Apple Music browse/library style: artwork, title and
/// a quiet metadata line. On pointer platforms the cover raises a play badge.
class AppPlaylistCard extends StatefulWidget {
  const AppPlaylistCard({
    super.key,
    required this.playlist,
    required this.onTap,
    this.width = 148,
    this.subtitle,
  });

  final Playlist playlist;
  final VoidCallback onTap;
  final double width;
  final String? subtitle;

  @override
  State<AppPlaylistCard> createState() => _AppPlaylistCardState();
}

class _AppPlaylistCardState extends State<AppPlaylistCard>
    with BuildSafeState<AppPlaylistCard> {
  final GlobalKey _coverKey = GlobalKey();
  bool _hovering = false;
  bool _focused = false;

  void _open() {
    rememberCoverTransition('playlist:${widget.playlist.id}', _coverKey);
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final bool raised = _hovering || _focused;
    final String detail =
        widget.subtitle ??
        <String>[
          if (widget.playlist.trackCount > 0)
            context.tr('${widget.playlist.trackCount} 首'),
          if (CrossPlatformPlaylistStore.owns(widget.playlist.id))
            context.tr('跨平台歌单'),
          if (widget.playlist.description.isNotEmpty)
            widget.playlist.description,
        ].join(' · ');
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: TvTapTarget(
        onTap: feedbackAction(context, _open),
        onFocusChange: (bool value) => setState(() => _focused = value),
        borderRadius: BorderRadius.circular(12 * AppleShape.scaleOf(context)),
        child: GestureDetector(
          onTap: feedbackAction(context, _open),
          behavior: HitTestBehavior.opaque,
          child: SizedBox(
            width: widget.width,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                AnimatedScale(
                  scale: raised ? 1.018 : 1,
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 180),
                  curve: const AppleSpringCurve(),
                  child: Stack(
                    children: <Widget>[
                      CoverTransitionSource(
                        key: _coverKey,
                        identity: 'playlist:${widget.playlist.id}',
                        child: AppCover(
                          url: widget.playlist.coverUrl,
                          size: widget.width,
                          radius: 12,
                        ),
                      ),
                      // The badge fades with the raise. It used to be mounted
                      // only `if (raised)` and already at opacity 1, so its
                      // AnimatedOpacity could never interpolate anything: the
                      // badge appeared on the first hovered frame instead of
                      // fading in.
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: IgnorePointer(
                          child: AnimatedOpacity(
                            opacity: raised ? 1 : 0,
                            duration: MediaQuery.disableAnimationsOf(context)
                                ? Duration.zero
                                : const Duration(milliseconds: 140),
                            child: Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: .72),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: .18),
                                ),
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                size: 21,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                CoverTransitionText.source(
                  coverKey: _coverKey,
                  role: CoverTextRole.title,
                  child: Text(
                    widget.playlist.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: apple.label,
                      fontWeight: context.fonts.weightFor(
                        FontCategory.title,
                        FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                if (detail.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 1),
                  CoverTransitionText.source(
                    coverKey: _coverKey,
                    role: CoverTextRole.detail,
                    child: Text(
                      detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: apple.secondaryLabel,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A track line in the Apple Music list rhythm: artwork, title/translation,
/// artist, optional album and duration. Rows respond to hover without a
/// Material ripple, preserving the calm Apple list feel.
class AppTrackRow extends StatefulWidget {
  const AppTrackRow({
    super.key,
    required this.track,
    required this.index,
    required this.onTap,
    this.currentIndicator,
    this.onMenuRequested,
    this.onLongPress,
    this.selectionMode = false,
    this.selected = false,
    this.trailing,
  });

  final Track track;
  final int index;
  final VoidCallback onTap;
  final CurrentTrackIndicator? currentIndicator;
  bool get current => currentIndicator != null;
  final VoidCallback? onLongPress;
  final bool selectionMode;
  final bool selected;
  final Widget? trailing;

  /// Right-click or long-press position, in global coordinates.
  final ValueChanged<Offset>? onMenuRequested;

  @override
  State<AppTrackRow> createState() => _AppTrackRowState();
}

class _AppTrackRowState extends State<AppTrackRow>
    with BuildSafeState<AppTrackRow> {
  bool _hovering = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final LazerThemeTokens ui = LazerThemeTokens.of(context);
    final bool compact = compactBrowsePresentation(context);
    final bool wide = !compact && MediaQuery.sizeOf(context).width >= 940;
    // 行的悬浮高亮框跟卡片同一个圆角来源：主题的 groupedCardRadius，或
    // 用户在「圆角大小」上拖的那个 px。以前这里乘的是组件系数，主题给 0 时
    // 卡片是直角、悬浮框却还是圆的。
    final radius = BorderRadius.circular(AppleShape.cardRadiusOf(context, ui));
    final bool highlighted = _hovering || _focused;
    final String? translated = widget.track.translatedTitle?.trim();
    final Color titleColor = widget.current ? apple.accent : apple.label;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: Semantics(
        button: !widget.selectionMode,
        selected: widget.selectionMode ? widget.selected : null,
        child: TvFocusHighlight(
          borderRadius: radius,
          child: InkWell(
            onTap: feedbackAction(context, widget.onTap),
            onFocusChange: (value) => setState(() => _focused = value),
            // The row container owns hover/current backgrounds. The default
            // InkWell overlay spans the full hit target and is wider than
            // the inset current-track surface.
            overlayColor: const WidgetStatePropertyAll<Color?>(
              Colors.transparent,
            ),
            borderRadius: radius,
            onSecondaryTapDown: widget.onMenuRequested == null
                ? null
                : (TapDownDetails details) =>
                      widget.onMenuRequested!(details.globalPosition),
            onLongPress:
                widget.onLongPress ??
                (widget.onMenuRequested == null
                    ? null
                    : () {
                        final RenderBox? box =
                            context.findRenderObject() as RenderBox?;
                        widget.onMenuRequested!(
                          box?.localToGlobal(box.size.center(Offset.zero)) ??
                              Offset.zero,
                        );
                      }),
            child: AnimatedContainer(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : MotionTiming.scale(
                      Duration(milliseconds: ui.trackHoverDurationMs.round()),
                    ),
              margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
              foregroundDecoration: ui.trackDividers
                  ? BoxDecoration(
                      border: BorderDirectional(
                        bottom: BorderSide(color: apple.separator),
                        start: widget.current
                            ? BorderSide(color: apple.accent, width: 3)
                            : BorderSide.none,
                      ),
                    )
                  : null,
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 8 : 10,
                vertical: wide ? 9 : 7,
              ),
              decoration: BoxDecoration(
                color: widget.selected
                    ? apple.accentSoft
                    : widget.current
                    ? apple.accentSoft
                    : highlighted
                    ? apple.fill
                    : Colors.transparent,
                borderRadius: radius,
                border: compact && !_focused
                    ? null
                    : Border.all(
                        color: _focused
                            ? apple.accent.withValues(alpha: .65)
                            : Colors.transparent,
                        width: 1,
                      ),
              ),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 28,
                    child: widget.selectionMode
                        ? Icon(
                            widget.selected
                                ? Icons.check_circle_rounded
                                : Icons.radio_button_unchecked_rounded,
                            size: 21,
                            color: widget.selected
                                ? apple.accent
                                : apple.tertiaryLabel,
                            semanticLabel: context.tr(
                              widget.selected ? '已选择' : '未选择',
                            ),
                          )
                        : widget.currentIndicator ??
                              Text(
                                '${widget.index + 1}',
                                textAlign: TextAlign.center,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: highlighted
                                      ? apple.secondaryLabel
                                      : apple.tertiaryLabel,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                  ),
                  const SizedBox(width: 8),
                  AppCover(
                    url: widget.track.coverUrl,
                    size: wide ? 52 : 44,
                    radius: compact ? 6 : 8,
                    iconSize: 16,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 12,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        _trackTitle(
                          Text(
                            widget.track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: titleColor,
                              fontWeight: context.fonts.weightFor(
                                FontCategory.title,
                                widget.current
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                        if (translated != null && translated.isNotEmpty)
                          Text(
                            translated,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: apple.secondaryLabel,
                            ),
                          ),
                        Text(
                          widget.track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: apple.secondaryLabel,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (wide)
                    Expanded(
                      flex: 7,
                      child: Text(
                        widget.track.album,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: apple.secondaryLabel,
                        ),
                      ),
                    ),
                  if (widget.trailing != null)
                    widget.trailing!
                  else if (wide || highlighted)
                    SizedBox(
                      width: 46,
                      child: Text(
                        // A remote file has no duration until a decoder opens it;
                        // showing 0:00 there would claim the song is empty.
                        widget.track.duration > Duration.zero
                            ? formatDuration(widget.track.duration)
                            : '--:--',
                        textAlign: TextAlign.end,
                        style: theme.textTheme.bodySmall?.copyWith(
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
          ),
        ),
      ),
    );
  }

  Widget _trackTitle(Widget child) =>
      widget.onLongPress != null || widget.selectionMode
      ? child
      : CopyableSongTitle(title: widget.track.title, child: child);
}

class AppSectionHeader extends StatelessWidget {
  const AppSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Expanded(
          child: withSkinHeadingLabel(
            context,
            title,
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.end,
              spacing: 10,
              children: <Widget>[
                Text(
                  context.tr(title),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleLarge?.copyWith(
                    color: apple.label,
                    fontWeight: context.fonts.weightFor(
                      FontCategory.title,
                      FontWeight.w700,
                    ),
                    letterSpacing: -.35,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 1),
                    child: Text(
                      context.tr(subtitle!),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: apple.secondaryLabel,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// Sidebar entry: icon and label, with the selected row taking the accent.
class AppRailItem extends StatefulWidget {
  const AppRailItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<AppRailItem> createState() => _AppRailItemState();
}

class _AppRailItemState extends State<AppRailItem>
    with BuildSafeState<AppRailItem> {
  bool _hovering = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final bool highlighted = _hovering || _focused;
    final ui = LazerThemeTokens.of(context);
    final menuWidth = ui.motion[SkinMotionRole.menuWidth];
    final glyph = ui.outlineRailIcons ? _outlineIcon(widget.icon) : widget.icon;
    final fill = ui.actionFillFor(theme.brightness);
    final selectedInk = widget.selected && fill != null
        ? contrastingLabel(fill)
        : null;
    final cut = ui.cutShape;
    final radius = BorderRadius.circular(AppleShape.cardRadiusOf(context, ui));
    final Color labelColor =
        (menuWidth == null ? selectedInk : null) ??
        (widget.selected || highlighted ? apple.label : apple.secondaryLabel);
    final Color background = widget.selected
        ? (menuWidth == null ? fill : apple.accentSoft) ?? apple.accent.withValues(alpha: .20)
        : highlighted
        ? apple.tertiaryFill
        : Colors.transparent;
    final BorderSide outline = BorderSide(
      color: _focused
          ? (menuWidth == null ? selectedInk : null) ?? apple.accent.withValues(alpha: .65)
          : Colors.transparent,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      cursor: SystemMouseCursors.click,
      child: Semantics(
        button: true,
        selected: widget.selected,
        child: TvFocusHighlight(
          borderRadius: radius,
          child: InkWell(
            onTap: feedbackAction(context, widget.onTap),
            onFocusChange: (value) => setState(() => _focused = value),
            customBorder: cut,
            borderRadius: radius,
            child: AnimatedContainer(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 140),
              height: menuWidth != null ? 44 : (cut == null ? 38 : 48),
              padding: const EdgeInsets.symmetric(horizontal: 11),
              decoration: ShapeDecoration(
                color: background,
                shape: (cut ?? RoundedRectangleBorder(borderRadius: radius))
                    .copyWith(side: outline),
              ),
              child: Row(
                children: <Widget>[
                  if (menuWidth != null)
                    _MenuIcon(
                      icon: glyph,
                      step: menuWidth,
                      highlighted: highlighted,
                      selected: widget.selected,
                      color: widget.selected ? apple.accent : labelColor,
                    )
                  else Icon(
                    glyph,
                    size: 20,
                    color:
                        selectedInk ??
                        (widget.selected ? apple.accent : labelColor),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Text(
                      context.tr(widget.label),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: labelColor,
                        fontWeight: context.fonts.weightFor(
                          FontCategory.controls,
                          widget.selected ? FontWeight.w600 : FontWeight.w400,
                        ),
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

  static IconData _outlineIcon(IconData icon) => switch (icon) {
    Icons.home_rounded => CupertinoIcons.house,
    Icons.search_rounded => CupertinoIcons.search,
    Icons.library_music_rounded => CupertinoIcons.music_note_list,
    Icons.favorite_rounded => CupertinoIcons.heart,
    Icons.forum_outlined => CupertinoIcons.chat_bubble_2,
    Icons.settings_rounded => CupertinoIcons.gear_alt,
    _ => icon,
  };
}

/// Keep the rail labels aligned; only the glyph responds to a hover or focus.
class _MenuIcon extends StatelessWidget {
  const _MenuIcon({
    required this.icon,
    required this.step,
    required this.highlighted,
    required this.selected,
    required this.color,
  });

  final IconData icon;
  final SkinMotionStep step;
  final bool highlighted;
  final bool selected;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 32,
    height: 32,
    child: Stack(
      alignment: Alignment.centerRight,
      children: [
        if (selected)
          Align(
            alignment: Alignment.centerLeft,
            child: Container(
              width: 3,
              height: 18,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        TweenAnimationBuilder<double>(
          tween: Tween(
            end: highlighted && !MediaQuery.disableAnimationsOf(context)
                ? 7 * (step.target - 1)
                : 0.0,
          ),
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : MotionTiming.scale(step.duration),
          curve: step.easing.curve,
          builder: (context, dx, child) =>
              Transform.translate(offset: Offset(dx, 0), child: child),
          child: Icon(icon, size: 20, color: color),
        ),
      ],
    ),
  );
}

/// Empty or loading state inside the Apple pages.
class AppNotice extends StatelessWidget {
  const AppNotice({
    super.key,
    required this.message,
    this.action,
    this.icon = Icons.music_note_rounded,
    this.topInset = 0,
  });

  final String message;
  final Widget? action;
  final IconData icon;
  final double topInset;

  @override
  Widget build(BuildContext context) {
    final notice = AppleEmptyState(
      message: message,
      icon: icon,
      action: action,
    );
    if (topInset == 0) return notice;
    return CustomScrollView(
      slivers: <Widget>[
        SliverToBoxAdapter(child: SizedBox(height: topInset)),
        SliverFillRemaining(hasScrollBody: false, child: notice),
      ],
    );
  }
}

class AppArtistTrackCard extends StatefulWidget {
  const AppArtistTrackCard({
    super.key,
    required this.track,
    this.current = false,
    required this.onTap,
    this.onMenuRequested,
    this.compact,
  });
  final Track track;
  final bool current;
  final VoidCallback onTap;
  final ValueChanged<Offset>? onMenuRequested;
  final bool? compact;

  @override
  State<AppArtistTrackCard> createState() => _AppArtistTrackCardState();
}

class _AppArtistTrackCardState extends State<AppArtistTrackCard>
    with BuildSafeState<AppArtistTrackCard> {
  bool _hover = false;
  bool _focused = false;
  @override
  Widget build(BuildContext context) {
    final AppleSemanticColors apple = AppleSemanticColors.of(context);
    final bool compact = widget.compact ?? compactBrowsePresentation(context);
    // 「最近播放」这类小卡片整张都走同一个圆角设置，和封面保持一致。
    final radius = BorderRadius.circular(
      AppleShape.cardRadiusOf(context, LazerThemeTokens.of(context)),
    );
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: radius,
          onTap: feedbackAction(context, widget.onTap),
          onFocusChange: (value) => setState(() => _focused = value),
          onSecondaryTapDown: widget.onMenuRequested == null
              ? null
              : (details) => widget.onMenuRequested!(details.globalPosition),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: mediaTrackCardHeight(context, compact: compact),
            padding: EdgeInsets.all(compact ? 7 : 8),
            decoration: BoxDecoration(
              color: widget.current
                  ? apple.accentSoft
                  : _hover || _focused
                  ? apple.fill
                  : compact
                  ? apple.secondaryGroupedBackground
                  : apple.secondaryGroupedBackground.withValues(alpha: .70),
              borderRadius: radius,
              border: Border.all(
                color: _focused ? apple.accent : apple.separator,
                width: _focused ? 1 : (compact ? .5 : .7),
              ),
            ),
            child: Row(
              children: <Widget>[
                AppCover(
                  url: widget.track.coverUrl,
                  size: compact ? 52 : 56,
                  radius: compact ? 6 : 8,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        widget.track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: widget.current ? apple.accent : apple.label,
                          fontWeight: context.fonts.weightFor(
                            FontCategory.title,
                            FontWeight.w600,
                          ),
                        ),
                      ),
                      Text(
                        <String>[
                          widget.track.album,
                          if (widget.track.duration > Duration.zero)
                            formatDuration(widget.track.duration),
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: apple.secondaryLabel,
                        ),
                      ),
                    ],
                  ),
                ),
                if (widget.onMenuRequested != null)
                  Builder(
                    builder: (menuContext) => IconButton(
                      key: ValueKey('recent-track-menu-${widget.track.id}'),
                      tooltip: context.tr('更多'),
                      icon: const Icon(Icons.more_horiz_rounded, size: 20),
                      color: apple.tertiaryLabel,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 30,
                        height: 34,
                      ),
                      onPressed: () {
                        final box =
                            menuContext.findRenderObject()! as RenderBox;
                        widget.onMenuRequested!(
                          box.localToGlobal(box.size.bottomRight(Offset.zero)),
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
