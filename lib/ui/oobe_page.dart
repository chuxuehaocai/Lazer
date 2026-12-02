import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../storage/oobe_preferences.dart';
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

  Future<void> _finish({bool skip = false}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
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

  Widget _appearancePicker(TextStyle? labelStyle) {
    return AppleGroupedCard(
      margin: EdgeInsets.zero,
      child: Material(
        type: MaterialType.transparency,
        child: RadioGroup<ThemeMode>(
          groupValue: _selection,
          onChanged: (mode) {
            if (mode != null && !_saving) setState(() => _selection = mode);
          },
          child: Column(
            children: [
              for (final mode in ThemeMode.values)
                RadioListTile<ThemeMode>(
                  key: ValueKey('oobe-theme-${mode.name}'),
                  value: mode,
                  enabled: !_saving,
                  minTileHeight: 48,
                  title: TrText(switch (mode) {
                    ThemeMode.system => '跟随系统',
                    ThemeMode.light => '浅色',
                    ThemeMode.dark => '深色',
                  }, style: labelStyle),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme;
    return Scaffold(
      body: SafeArea(
        child: WindowChromeHeader(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (ModalRoute.of(context)?.impliesAppBarDismissal == true)
                      const Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: BackButton(),
                      ),
                    Semantics(
                      header: true,
                      child: TrText('欢迎使用 Lazer', style: text.displayLarge),
                    ),
                    const SizedBox(height: 8),
                    TrText(
                      '从「本地音乐」导入设备上的歌曲，或在「插件管理」添加音乐平台。',
                      style: text.bodyLarge,
                    ),
                    const SizedBox(height: 24),
                    Semantics(
                      header: true,
                      child: TrText('外观', style: text.titleMedium),
                    ),
                    const SizedBox(height: 8),
                    _appearancePicker(text.bodyLarge),
                    if (_saveFailed) ...[
                      const SizedBox(height: 12),
                      Semantics(
                        liveRegion: true,
                        child: TrText('设置未能保存，请重试。', style: text.bodyMedium),
                      ),
                    ],
                    const SizedBox(height: 20),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        SpringTextButton(
                          key: const ValueKey('oobe-skip'),
                          style: TextButton.styleFrom(
                            foregroundColor: theme.colorScheme.onSurface,
                            minimumSize: const Size(64, 48),
                          ),
                          onPressed: _saving ? null : () => _finish(skip: true),
                          child: const TrText('跳过'),
                        ),
                        SpringFilledButton(
                          key: const ValueKey('oobe-finish'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(64, 48),
                          ),
                          onPressed: _saving ? null : _finish,
                          child: const TrText('完成'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
