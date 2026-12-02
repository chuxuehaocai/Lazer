import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../diagnostics/app_log.dart';
import '../diagnostics/console_session.dart';
import '../diagnostics/developer_console.dart';
import '../diagnostics/exception_policy.dart';
import '../widgets/spring_buttons.dart';
import '../widgets/accessible_controls.dart';
import '../theme/apple_design.dart';
import '../diagnostics/export_logs.dart';
import '../l10n/app_localizations.dart';
import '../state/app_state.dart';
import '../widgets/apple_ui.dart';
import '../widgets/build_safe_state.dart';
import '../widgets/settings_detail.dart';
import '../theme/shape_scale.dart';

class DeveloperConsolePage extends StatelessWidget {
  const DeveloperConsolePage({super.key, required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) => DeveloperConsoleView(state: state);
}

/// What the transcript paints: the console itself, every log line, or only the
/// Lua VM events the runtime and the plugin manager write.
enum _ConsolePane { console, logs, lua }

class DeveloperConsoleView extends StatefulWidget {
  const DeveloperConsoleView({super.key, required this.state}) : session = null;
  const DeveloperConsoleView.remote({super.key, required this.session})
    : state = null;
  final AppState? state;
  final ConsoleSession? session;
  @override
  State<DeveloperConsoleView> createState() => _DeveloperConsoleViewState();
}

class _DeveloperConsoleViewState extends State<DeveloperConsoleView>
    with BuildSafeState<DeveloperConsoleView> {
  final _input = TextEditingController();
  final _filter = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  late ConsoleSession _console =
      widget.session ?? LocalConsoleSession(widget.state!);
  late bool _ownsConsole;
  int _historyIndex = 0;
  String _draft = '';
  _ConsolePane _pane = _ConsolePane.console;

  @override
  void initState() {
    super.initState();
    _ownsConsole = widget.session == null;
    _console.addListener(_changed);
    _filter.addListener(_changed);
    _historyIndex = _console.history.length;
  }

  @override
  void didUpdateWidget(covariant DeveloperConsoleView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session == widget.session &&
        (widget.session != null || oldWidget.state == widget.state)) {
      return;
    }
    _console.removeListener(_changed);
    if (_ownsConsole) _console.dispose();
    _console = widget.session ?? LocalConsoleSession(widget.state!);
    _ownsConsole = widget.session == null;
    _console.addListener(_changed);
    _historyIndex = _console.history.length;
    _input.clear();
    _draft = '';
  }

  void _changed() {
    if (!mounted) return;
    final follow =
        !_scroll.hasClients ||
        _scroll.position.maxScrollExtent - _scroll.offset < 60;
    setState(() {});
    if (follow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  Future<void> _run([String? command]) async {
    final text = command ?? _input.text;
    if (!_console.enabled || (_console.busy && !(_console.debugging && text.trim().startsWith('/debug ')))) return;
    if (text.trim().isEmpty) return;
    _input.clear();
    _draft = '';
    final owner = _console;
    await owner.execute(text);
    if (!mounted || owner != _console) return;
    _historyIndex = _console.history.length;
    if (ModalRoute.isCurrentOf(context) != false) _focus.requestFocus();
  }

  Future<void> _export() async {
    final report = await _console.report();
    if (mounted) await exportLogText(context, report);
  }

  void _history(int direction) {
    final history = _console.history;
    if (history.isEmpty) return;
    if (_historyIndex == history.length) _draft = _input.text;
    _historyIndex = (_historyIndex + direction).clamp(0, history.length);
    _input.text = _historyIndex == history.length
        ? _draft
        : history[_historyIndex];
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
  }

  @override
  void dispose() {
    _console.removeListener(_changed);
    if (_ownsConsole) _console.dispose();
    _input.dispose();
    _filter.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // A single block is re-laid out whenever its text changes, so the live tail
  // stays bounded; copy and export still carry every filtered line.
  static const _maximumRenderedLogLines = 1200;
  static const _maximumRenderedLogCharacters = 160 * 1024;

  /// The newest filtered lines the transcript paints, plus how many it dropped.
  (List<String>, int) _renderedLogs(List<String> lines) {
    var start = lines.length;
    var characters = 0;
    while (start > 0 && lines.length - start < _maximumRenderedLogLines) {
      final next = characters + lines[start - 1].length + 1;
      if (next > _maximumRenderedLogCharacters) break;
      characters = next;
      start--;
    }
    return (lines.sublist(start), start);
  }

  /// Paints the whole transcript as one text, not one box per line: a drag,
  /// Shift+click, Ctrl+A and Ctrl+C then act on the log as a single block.
  Widget _transcript(
    BuildContext context,
    TextStyle? mono,
    List<ConsoleEntry> entries,
    List<String> logLines,
  ) {
    final colors = Theme.of(context).colorScheme;
    final spans = <InlineSpan>[];
    if (_pane != _ConsolePane.console) {
      if (logLines.isNotEmpty) spans.add(TextSpan(text: logLines.join('\n')));
    } else {
      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        spans.add(
          TextSpan(
            text: entry.input
                ? '> ${context.tr(entry.text)}'
                : context.tr(entry.text),
            style: entry.error
                ? TextStyle(color: colors.error)
                : entry.input
                ? TextStyle(color: colors.primary)
                : null,
          ),
        );
        if (i != entries.length - 1) spans.add(const TextSpan(text: '\n'));
      }
    }
    return SelectionArea(
      key: const ValueKey('developer-console-transcript'),
      child: SingleChildScrollView(
        controller: _scroll,
        padding: const EdgeInsets.all(12),
        child: Text.rich(TextSpan(children: spans), style: mono),
      ),
    );
  }

  /// Log lines the Lua VM and the plugin manager write: `[lua]`, `[lua.vm]`
  /// and `[lua.plugin]`.
  static final RegExp _luaLogScope = RegExp(r'\[lua(\.|\])');

  /// The developer option that decides whether an uncaught error interrupts.
  ///
  /// Off by default: an error is always logged and dumped, and turning this on
  /// only adds a dialog with the message and its stack.
  Widget _exceptionSwitch(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: ExceptionPolicy.shared,
      builder: (context, _) => Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(context.tr('异常时弹窗提示'), style: theme.textTheme.bodyMedium),
                Text(
                  context.tr('未捕获的异常除写入日志外，再弹窗显示错误与调用栈；默认只写入日志。'),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          Switch(
            key: const ValueKey('developer-console-error-dialog'),
            value: ExceptionPolicy.shared.dialogEnabled,
            onChanged: (bool value) =>
                unawaited(ExceptionPolicy.shared.setDialogEnabled(value)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _console.enabled;
    final mono = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace');
    final filter = _filter.text.toLowerCase();
    // The Lua pane keeps only the VM lifecycle, crash and restart events the
    // runtime and the plugin manager write; the log pane keeps everything.
    final List<String> filteredLogs = _pane == _ConsolePane.console
        ? const <String>[]
        : _console.logs
              .split('\n')
              .where((line) => line.toLowerCase().contains(filter))
              .where(
                (line) =>
                    _pane != _ConsolePane.lua || _luaLogScope.hasMatch(line),
              )
              .toList();
    final (logLines, hiddenLogLines) = _renderedLogs(filteredLogs);
    final entries = _console.entries;
    final double inset = SettingsDetailHost.isEmbedded(context) ? 32 : 20;
    // The page owns its heading, like every other page: the shared chrome keeps
    // navigation and actions only, without a title of its own.
    const Widget heading = ApplePageTitle(
      title: 'Lua 开发者控制台',
      subtitle: '输入 Lua 或 /help；Enter 执行，Shift+Enter 换行，↑↓ 浏览历史。',
      padding: EdgeInsets.fromLTRB(0, 0, 0, 16),
    );
    return SettingsDetailScaffold(
      title: 'Lua 开发者控制台',
      child: !enabled
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    inset,
                    inset + SettingsDetailScaffold.topInsetOf(context),
                    inset,
                    inset,
                  ),
                  child: heading,
                ),
                Expanded(
                  child: Center(child: Text(context.tr('开发者控制台已关闭。请在设置中启用。'))),
                ),
              ],
            )
          : SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  inset,
                  inset + SettingsDetailScaffold.topInsetOf(context),
                  inset,
                  inset,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    heading,
                    _exceptionSwitch(context),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ChoiceChip(
                          label: Text(context.tr('控制台')),
                          selected: _pane == _ConsolePane.console,
                          onSelected: (_) =>
                              setState(() => _pane = _ConsolePane.console),
                        ),
                        ChoiceChip(
                          label: Text(context.tr('实时日志')),
                          selected: _pane == _ConsolePane.logs,
                          onSelected: (_) =>
                              setState(() => _pane = _ConsolePane.logs),
                        ),
                        ChoiceChip(
                          label: Text(context.tr('Lua 日志')),
                          selected: _pane == _ConsolePane.lua,
                          onSelected: (_) =>
                              setState(() => _pane = _ConsolePane.lua),
                        ),
                        SpringTextButton(
                          onPressed: _console.busy
                              ? null
                              : () => unawaited(_run('/help')),
                          child: Text(context.tr('指令帮助')),
                        ),
                        AccessibleIconButton(
                          tooltip: context.tr('复制'),
                          icon: const Icon(Icons.copy_rounded),
                          onPressed: () => Clipboard.setData(
                            ClipboardData(
                              text: AppLog.redact(
                                _pane != _ConsolePane.console
                                    ? filteredLogs.join('\n')
                                    : entries
                                          .map(
                                            (entry) =>
                                                '${entry.input ? "> " : ""}${context.tr(entry.text)}',
                                          )
                                          .join('\n'),
                              ),
                            ),
                          ),
                        ),
                        SpringTextButton(
                          onPressed: () => unawaited(_export()),
                          child: Text(context.tr('导出日志')),
                        ),
                        AccessibleIconButton(
                          tooltip: context.tr('清空'),
                          icon: const Icon(Icons.delete_sweep_outlined),
                          onPressed: _console.busy
                              ? null
                              : () {
                                  if (_pane != _ConsolePane.console) {
                                    unawaited(_console.clearLogs());
                                  } else {
                                    unawaited(_run('/clear'));
                                  }
                                },
                        ),
                      ],
                    ),
                    if (_pane != _ConsolePane.console)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: TextField(
                          controller: _filter,
                          decoration: InputDecoration(
                            labelText: context.tr('筛选日志'),
                            prefixIcon: const Icon(Icons.search_rounded),
                          ),
                        ),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          context.tr(
                            '输入 Lua 或 /help；Enter 执行，Shift+Enter 换行，↑↓ 浏览历史。',
                          ),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    if (_pane != _ConsolePane.console && hiddenLogLines > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          context.tr(
                            '仅显示最近的 $hiddenLogLines 行日志；复制与导出包含全部筛选结果。',
                          ),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    Expanded(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: AppleSemanticColors.of(
                            context,
                          ).secondaryGroupedBackground,
                          borderRadius: BorderRadius.circular(
                            12 * AppleShape.scaleOf(context),
                          ),
                          border: Border.all(
                            color: Theme.of(context).dividerColor,
                          ),
                        ),
                        child: _pane == _ConsolePane.console && entries.isEmpty
                            ? Center(
                                child: Text(
                                  context.tr('输入 /help 查看指令，或试试 pages.list()。'),
                                ),
                              )
                            : _transcript(context, mono, entries, logLines),
                      ),
                    ),
                    if (_pane == _ConsolePane.console) ...[
                      const SizedBox(height: 12),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Expanded(
                            child: CallbackShortcuts(
                              bindings: {
                                const SingleActivator(
                                  LogicalKeyboardKey.enter,
                                ): () =>
                                    unawaited(_run()),
                                const SingleActivator(
                                  LogicalKeyboardKey.arrowUp,
                                ): () =>
                                    _history(-1),
                                const SingleActivator(
                                  LogicalKeyboardKey.arrowDown,
                                ): () =>
                                    _history(1),
                              },
                              child: TextField(
                                key: const ValueKey('developer-console-input'),
                                controller: _input,
                                focusNode: _focus,
                                enabled: !_console.busy || _console.debugging,
                                minLines: 1,
                                maxLines: 4,
                                style: mono,
                                decoration: InputDecoration(
                                  hintText: context.tr('输入 Lua 或指令'),
                                  border: const OutlineInputBorder(),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton.filled(
                            key: const ValueKey('developer-console-run'),
                            tooltip: context.tr('执行'),
                            onPressed: _console.busy && !_console.debugging
                                ? null
                                : () => unawaited(_run()),
                            icon: _console.busy
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.play_arrow_rounded),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
    );
  }
}
