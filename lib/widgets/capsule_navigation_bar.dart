import 'dart:math' as math;
import 'dart:ui' show SemanticsRole, lerpDouble;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../animation/apple_spring.dart';
import '../theme/apple_design.dart';
import '../theme/adaptive_contrast.dart';
import '../theme/lazer_theme.dart';
import 'apple_ui.dart';
import 'interaction_feedback.dart';
import '../theme/shape_scale.dart';

/// Floating navigation with an inline label on the selected tab only.
class CapsuleNavigationBar extends StatefulWidget {
  const CapsuleNavigationBar({
    super.key,
    required this.selectedIndex,
    required this.onDestinationSelected,
    required this.destinations,
    this.iconOnly = false,
    this.blurEnabled = true,
    this.blurSigma = 14,
  }) : assert(destinations.length >= 2),
       assert(selectedIndex >= 0 && selectedIndex < destinations.length);

  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;
  final List<NavigationDestination> destinations;

  /// When the available width is tight, keep every tab equal and show only
  /// the selected icon with a circular highlight.
  final bool iconOnly;

  /// Filters the page behind the capsule when enabled.
  final bool blurEnabled;
  final double blurSigma;

  @override
  State<CapsuleNavigationBar> createState() => _CapsuleNavigationBarState();
}

class _CapsuleNavigationBarState extends State<CapsuleNavigationBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    value: 1,
  );
  late final CurvedAnimation _progress = CurvedAnimation(
    parent: _motion,
    curve: const AppleSpringCurve(),
  );
  late List<double> _from = List.generate(
    widget.destinations.length,
    (index) => index == widget.selectedIndex ? 1 : 0,
  );
  late double _indicatorFrom = widget.selectedIndex.toDouble();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ui = LazerThemeTokens.of(context);
    _progress.curve = ui.motion[SkinMotionRole.pageFade]?.easing.curve ?? (ui.springControls
        ? const AppleSpringCurve()
        : const Cubic(.7, 0, .2, 1));
    if (MediaQuery.disableAnimationsOf(context) && _motion.isAnimating) {
      _motion.value = 1;
    }
  }

  @override
  void didUpdateWidget(covariant CapsuleNavigationBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.destinations.length != oldWidget.destinations.length) {
      _from = List.generate(
        widget.destinations.length,
        (index) => index == widget.selectedIndex ? 1 : 0,
      );
      _indicatorFrom = widget.selectedIndex.toDouble();
      _motion.value = 1;
    } else if (widget.selectedIndex != oldWidget.selectedIndex) {
      // Retarget the positions on screen, including an interrupted selection.
      final progress = _progress.value;
      _from = [
        for (var index = 0; index < _from.length; index++)
          lerpDouble(
            _from[index],
            index == oldWidget.selectedIndex ? 1 : 0,
            progress,
          )!,
      ];
      _indicatorFrom = lerpDouble(
        _indicatorFrom,
        oldWidget.selectedIndex.toDouble(),
        progress,
      )!;
      if (MediaQuery.disableAnimationsOf(context)) {
        _motion.value = 1;
      } else {
        _motion.duration = MotionTiming.scale(
          LazerThemeTokens.of(context).motion[SkinMotionRole.pageFade]?.duration ??
              const Duration(milliseconds: 300),
        );
        _motion.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final apple = AppleSemanticColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final ui = LazerThemeTokens.of(context);
    final cut = ui.cutShape;
    final selectedColor =
        ui.colorsFor(Theme.of(context).brightness)['navigationFill'] ??
        ui.actionFillFor(Theme.of(context).brightness) ??
        Color.alphaBlend(
          apple.accent.withValues(alpha: .12),
          apple.label.withValues(alpha: dark ? .28 : .14),
        );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool iconOnly =
            widget.iconOnly ||
            (constraints.maxWidth.isFinite && constraints.maxWidth < 280);
        return RepaintBoundary(
          child: AppleGlass(
            // 药丸的圆角来自它自己的设置（跟随主题 / 跟随全局 / 手动 px），
            // 上限是药丸高度的一半，见 AppleShape.navBarRadiusOf。
            borderRadius: BorderRadius.circular(
              AppleShape.navBarRadiusOf(context),
            ),
            color: widget.blurEnabled ? apple.glass : apple.glassStrong,
            blurSigma: widget.blurSigma,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: 6,
                vertical: cut == null ? 6 : 4,
              ),
              child: SizedBox(
                height: cut == null ? 44 : 48,
                child: Semantics(
                  container: true,
                  role: SemanticsRole.tabBar,
                  explicitChildNodes: true,
                  child: CustomMultiChildLayout(
                    // One clock moves the indicator and all tabs. Ticks lay out
                    // this small bar without rebuilding text, icons or the page.
                    delegate: _CapsuleLayout(
                      progress: _progress,
                      from: _from,
                      selectedIndex: widget.selectedIndex,
                      indicatorFrom: _indicatorFrom,
                      iconOnly: iconOnly,
                    ),
                    children: [
                      LayoutId(
                        id: 'indicator',
                        child: DecoratedBox(
                          key: const ValueKey('capsule-navigation-indicator'),
                          decoration: cut != null
                              ? ShapeDecoration(
                                  color: selectedColor,
                                  shape: cut,
                                )
                              : BoxDecoration(
                                  color: selectedColor,
                                  // 选中指示条跟着药丸一起圆，但绝不会超过药丸自己：
                                  // 手动调小药丸圆角时，指示条也一起变方。
                                  borderRadius: BorderRadius.circular(
                                    AppleShape.navBarRadiusOf(context),
                                  ),
                                ),
                        ),
                      ),
                      for (
                        var index = 0;
                        index < widget.destinations.length;
                        index++
                      )
                        LayoutId(
                          id: index,
                          child: _destination(
                            context,
                            index,
                            Tween<double>(
                              begin: _from[index],
                              end: index == widget.selectedIndex ? 1 : 0,
                            ).animate(_progress),
                            iconOnly: iconOnly,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _destination(
    BuildContext context,
    int index,
    Animation<double> weight, {
    required bool iconOnly,
  }) {
    final destination = widget.destinations[index];
    final selected = index == widget.selectedIndex;
    final apple = AppleSemanticColors.of(context);
    final ui = LazerThemeTokens.of(context);
    final fill = ui.actionFillFor(Theme.of(context).brightness);
    final navigationFill = ui.colorsFor(Theme.of(context).brightness)['navigationFill'];
    final color = selected
        ? (navigationFill != null
            ? adaptiveAccent(apple.accent, navigationFill)
            : fill == null ? apple.label : contrastingLabel(fill))
        : apple.secondaryLabel;
    final onTap = destination.enabled
        ? feedbackAction(context, () => widget.onDestinationSelected(index))
        : null;
    return Semantics(
      container: true,
      role: SemanticsRole.tab,
      label: destination.label,
      selected: selected,
      enabled: destination.enabled,
      onTap: onTap,
      excludeSemantics: true,
      // The browser draws its tooltip through a separate overlay, which a
      // phone-width page can end up showing over the whole shell; the tab
      // label is already visible when it matters.
      child: _withTooltip(
        destination.tooltip ?? destination.label,
        TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: ui.cutShape ?? const StadiumBorder(),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: IconTheme(
              data: IconThemeData(size: 22, color: color),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  selected
                      ? destination.selectedIcon ?? destination.icon
                      : destination.icon,
                  if (!iconOnly)
                    Flexible(
                      child: SizeTransition(
                        axis: Axis.horizontal,
                        alignment: Alignment.centerLeft,
                        sizeFactor: weight,
                        child: FadeTransition(
                          opacity: weight,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  destination.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelLarge
                                      ?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: color,
                                      ),
                                ),
                              ),
                            ],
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

  Widget _withTooltip(String message, Widget child) => kIsWeb
      ? child
      : Tooltip(message: message, excludeFromSemantics: true, child: child);
}

class _CapsuleLayout extends MultiChildLayoutDelegate {
  _CapsuleLayout({
    required this.progress,
    required this.from,
    required this.selectedIndex,
    required this.indicatorFrom,
    required this.iconOnly,
  }) : super(relayout: progress);

  final Animation<double> progress;
  final List<double> from;
  final int selectedIndex;
  final double indicatorFrom;
  final bool iconOnly;

  @override
  void performLayout(Size size) {
    if (iconOnly) {
      final cell = size.width / from.length;
      layoutChild(
        'indicator',
        BoxConstraints.tightFor(width: size.height, height: size.height),
      );
      positionChild(
        'indicator',
        Offset(
          lerpDouble(indicatorFrom, selectedIndex.toDouble(), progress.value)! *
                  cell +
              (cell - size.height) / 2,
          0,
        ),
      );
      for (var index = 0; index < from.length; index++) {
        layoutChild(
          index,
          BoxConstraints.tightFor(width: cell, height: size.height),
        );
        positionChild(index, Offset(index * cell, 0));
      }
      return;
    }
    final minimum = math.min(44.0, size.width / from.length);
    final selectedWidth = math.min(
      108.0,
      size.width - minimum * (from.length - 1),
    );
    final iconWidth = (size.width - selectedWidth) / (from.length - 1);
    final t = progress.value;
    layoutChild(
      'indicator',
      BoxConstraints.tightFor(width: selectedWidth, height: size.height),
    );
    positionChild(
      'indicator',
      Offset(
        lerpDouble(indicatorFrom, selectedIndex.toDouble(), t)! * iconWidth,
        0,
      ),
    );
    var left = 0.0;
    for (var index = 0; index < from.length; index++) {
      final weight = lerpDouble(
        from[index],
        index == selectedIndex ? 1 : 0,
        t,
      )!;
      final width = iconWidth + (selectedWidth - iconWidth) * weight;
      layoutChild(
        index,
        BoxConstraints.tightFor(width: width, height: size.height),
      );
      positionChild(index, Offset(left, 0));
      left += width;
    }
  }

  @override
  bool shouldRelayout(_CapsuleLayout oldDelegate) =>
      progress != oldDelegate.progress ||
      from != oldDelegate.from ||
      selectedIndex != oldDelegate.selectedIndex ||
      indicatorFrom != oldDelegate.indicatorFrom ||
      iconOnly != oldDelegate.iconOnly;
}
