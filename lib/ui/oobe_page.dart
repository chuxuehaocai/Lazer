import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../storage/oobe_preferences.dart';
import '../theme/apple_design.dart';
import '../widgets/apple_ui.dart';
import '../widgets/spring_buttons.dart';
import '../widgets/window_chrome.dart';

/// Shared by first launch and the welcome page opened from Lua.
class OobePage extends StatefulWidget {
  const OobePage({
    super.key,
    required this.initialThemeMode,
    required this.onThemeModeChanged,
    required this.onFinished,
  });

  final ThemeMode initialThemeMode;
  final Future<void> Function(ThemeMode) onThemeModeChanged;
  final VoidCallback onFinished;

  @override
  State<OobePage> createState() => _OobePageState();
}

class _OobePageState extends State<OobePage> {
  late ThemeMode _savedMode = widget.initialThemeMode;
  late ThemeMode _selection = _savedMode;
  bool _saving = false;
  bool _saveFailed = false;
  bool _skipping = false;

  Future<void> _finish({bool skip = false}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
      _skipping = skip;
    });
    try {
      if (!skip && _selection != _savedMode) {
        final mode = _selection;
        await widget.onThemeModeChanged(mode);
        if (!mounted) return;
        // If only the completion write fails, retry it without reapplying the theme.
        _savedMode = mode;
      }
      await OobePreferences.markCompleted();
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _saveFailed = true;
        });
      }
      return;
    }
    if (mounted) widget.onFinished();
  }

  ThemeData _previewTheme(BuildContext context) {
    final current = Theme.of(context);
    final brightness = switch (_selection) {
      ThemeMode.system => MediaQuery.platformBrightnessOf(context),
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
    };
    if (current.brightness == brightness) return current;
    // Borrow the configured sibling palette, including the listener's skin
    // and fonts. The navigator and the saved preference keep their own theme.
    final app = context.findAncestorWidgetOfExactType<MaterialApp>();
    final highContrast = MediaQuery.highContrastOf(context);
    if (brightness == Brightness.dark) {
      return (highContrast ? app?.highContrastDarkTheme : null) ??
          app?.darkTheme ??
          current;
    }
    return (highContrast ? app?.highContrastTheme : null) ??
        app?.theme ??
        current;
  }

  @override
  Widget build(BuildContext context) {
    final compact =
        Theme.of(context).extension<AppThemePresentation>()?.compact ?? false;
    return Theme(
      data: _previewTheme(context),
      child: Builder(
        builder: (context) => _buildPage(context, compact: compact),
      ),
    );
  }

  Widget _buildPage(BuildContext context, {required bool compact}) {
    final colors = AppleSemanticColors.of(context);
    final canGoBack = ModalRoute.of(context)?.impliesAppBarDismissal == true;
    return Scaffold(
      backgroundColor: colors.background,
      body: SafeArea(
        child: WindowChromeHeader(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide =
                  !compact &&
                  constraints.maxWidth >= 740 &&
                  MediaQuery.textScalerOf(context).scale(16) <= 22;
              final welcome = _WelcomePanel(wide: wide);
              final appearance = _appearance(context, canGoBack: canGoBack);
              return Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    horizontal: wide ? 32 : 16,
                    vertical: wide ? 32 : 16,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: wide ? 980 : 480),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (canGoBack)
                          const Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: BackButton(),
                          ),
                        if (wide)
                          Row(
                            children: [
                              Expanded(flex: 11, child: welcome),
                              const SizedBox(width: 40),
                              Expanded(flex: 10, child: appearance),
                            ],
                          )
                        else ...[
                          welcome,
                          const SizedBox(height: 24),
                          appearance,
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _appearance(BuildContext context, {required bool canGoBack}) {
    final theme = Theme.of(context);
    final colors = AppleSemanticColors.of(context);
    final text = theme.textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          header: true,
          child: TrText('选择外观', style: text.headlineSmall),
        ),
        const SizedBox(height: 6),
        TrText(
          '点选即可预览，之后也可在设置中更改。',
          style: text.bodyMedium?.copyWith(color: colors.secondaryLabel),
        ),
        const SizedBox(height: 16),
        AppleGroupedCard(
          margin: EdgeInsets.zero,
          child: Material(
            type: MaterialType.transparency,
            child: RadioGroup<ThemeMode>(
              groupValue: _selection,
              onChanged: (mode) {
                if (mode == null || _saving) return;
                setState(() => _selection = mode);
              },
              child: Column(
                children: [
                  for (final mode in ThemeMode.values) ...[
                    if (mode != ThemeMode.values.first)
                      const Divider(height: 1, thickness: .5),
                    RadioListTile<ThemeMode>(
                      key: ValueKey('oobe-theme-${mode.name}'),
                      value: mode,
                      enabled: !_saving,
                      minTileHeight: 52,
                      contentPadding: const EdgeInsetsDirectional.only(
                        start: 16,
                        end: 8,
                      ),
                      controlAffinity: ListTileControlAffinity.trailing,
                      selected: mode == _selection,
                      selectedTileColor: colors.accentSoft,
                      secondary: Icon(
                        switch (mode) {
                          ThemeMode.system => Icons.brightness_6_outlined,
                          ThemeMode.light => Icons.light_mode_outlined,
                          ThemeMode.dark => Icons.dark_mode_outlined,
                        },
                        size: 22,
                        color: mode == _selection
                            ? colors.accent
                            : colors.secondaryLabel,
                      ),
                      title: TrText(switch (mode) {
                        ThemeMode.system => '跟随系统',
                        ThemeMode.light => '浅色',
                        ThemeMode.dark => '深色',
                      }, style: text.bodyLarge),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (_saveFailed) ...[
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: TrText('设置未能保存，请重试。', style: text.bodyMedium),
          ),
        ],
        const SizedBox(height: 20),
        SpringFilledButton(
          key: const ValueKey('oobe-finish'),
          style: FilledButton.styleFrom(minimumSize: const Size(64, 48)),
          onPressed: _saving ? null : _finish,
          child: _saving && !_skipping
              ? const TrText('正在保存…')
              : _saveFailed && !_skipping
              ? const TrText('重试')
              : canGoBack
              ? const TrText('完成')
              : const TrText('保存并继续'),
        ),
        const SizedBox(height: 4),
        SpringTextButton(
          key: const ValueKey('oobe-skip'),
          style: TextButton.styleFrom(
            foregroundColor: colors.label,
            minimumSize: const Size(64, 48),
          ),
          onPressed: _saving ? null : () => _finish(skip: true),
          child: _saving && _skipping
              ? const TrText('正在保存…')
              : _saveFailed && _skipping
              ? const TrText('重试跳过')
              : const TrText('跳过外观设置'),
        ),
      ],
    );
  }
}

class _WelcomePanel extends StatelessWidget {
  const _WelcomePanel({required this.wide});

  final bool wide;

  @override
  Widget build(BuildContext context) {
    final colors = AppleSemanticColors.of(context);
    final text = Theme.of(context).textTheme;
    return AppleGroupedCard(
      margin: EdgeInsets.zero,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color.alphaBlend(
                colors.accentSoft,
                colors.secondaryGroupedBackground,
              ),
              colors.secondaryGroupedBackground,
            ],
          ),
        ),
        child: Padding(
          padding: EdgeInsets.all(wide ? 32 : 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _RecordSleeve(size: wide ? 128 : 68),
              SizedBox(height: wide ? 28 : 16),
              Semantics(
                header: true,
                child: TrText('欢迎使用 Lazer', style: text.displayLarge),
              ),
              const SizedBox(height: 16),
              _MusicSourceHint(
                icon: Icons.library_music_outlined,
                text: context.tr('在音乐库的「本地音乐」导入歌曲。'),
              ),
              const SizedBox(height: 10),
              _MusicSourceHint(
                icon: Icons.extension_outlined,
                text: context.tr('在设置的「插件管理」添加音乐平台。'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MusicSourceHint extends StatelessWidget {
  const _MusicSourceHint({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Icon(
          icon,
          size: 18,
          color: AppleSemanticColors.of(context).accent,
        ),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Text(text, style: Theme.of(context).textTheme.bodyMedium),
      ),
    ],
  );
}

/// The app icon doubles as a record sleeve. All of the art is decorative;
/// the adjacent heading carries the name for assistive technology.
class _RecordSleeve extends StatelessWidget {
  const _RecordSleeve({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = AppleSemanticColors.of(context);
    return ExcludeSemantics(
      child: SizedBox(
        width: size * 1.6,
        height: size,
        child: Stack(
          children: [
            Align(
              alignment: Alignment.centerRight,
              child: CustomPaint(
                size: Size.square(size * .97),
                painter: _RecordPainter(colors.accent),
              ),
            ),
            Image.asset(
              'assets/app_icon.png',
              width: size,
              height: size,
              excludeFromSemantics: true,
            ),
          ],
        ),
      ),
    );
  }
}

class _RecordPainter extends CustomPainter {
  const _RecordPainter(this.accent);

  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final center = bounds.center;
    final radius = size.shortestSide / 2;
    final paint = Paint()
      ..shader = const SweepGradient(
        colors: [
          Color(0xff191b21),
          Color(0xff53606f),
          Color(0xff20232a),
          Color(0xff191b21),
          Color(0xff56616e),
          Color(0xff191b21),
        ],
      ).createShader(bounds);
    canvas.drawCircle(center, radius, paint);
    paint
      ..shader = null
      ..style = PaintingStyle.stroke
      ..strokeWidth = .65
      ..color = const Color(0x408d9aa8);
    for (var groove = 0; groove < 8; groove++) {
      canvas.drawCircle(center, radius * (.49 + groove * .065), paint);
    }
    paint
      ..style = PaintingStyle.fill
      ..color = accent;
    canvas.drawCircle(center, radius * .33, paint);
    canvas.drawCircle(
      center,
      radius * .055,
      paint..color = const Color(0xff1e2026),
    );
  }

  @override
  bool shouldRepaint(_RecordPainter oldDelegate) =>
      oldDelegate.accent != accent;
}
