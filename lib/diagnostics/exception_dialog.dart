// i18n:data — the dialog labels are interface keys shown through `context.tr`.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'app_log.dart';
import 'exception_policy.dart';
import '../l10n/app_localizations.dart';

/// How much of an error, its stack or a crashed plugin's report the dialog
/// paints. A Lua error message carries its whole chunk, so the raw value is
/// never shown unbounded.
const int _maximumDetailCharacters = 8000;

String _bounded(String value, [int maximum = _maximumDetailCharacters]) =>
    value.length <= maximum ? value : '${value.substring(0, maximum)}\n…';

/// The uncaught-error report, shown only when the developer option is on.
///
/// It exists so the stack the log already carries can be read and copied
/// without opening the log page; closing it leaves the app running, which is
/// the default behaviour with the option off.
class UncaughtErrorDialog extends StatelessWidget {
  const UncaughtErrorDialog({
    super.key,
    required this.error,
    required this.stack,
    this.phase,
  });

  final Object error;
  final StackTrace stack;

  /// Which handler saw the error: `flutter_error`, `platform_error`,
  /// `uncaught` or `plugin_restart`. Logged only, not translated.
  final String? phase;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // The stack is the only place the failing library appears; keep it
    // redacted exactly like the log lines built from the same values.
    final String report = AppLog.redact(
      '${phase == null ? '' : '[$phase] '}${_bounded('$error')}\n'
      '${_bounded('$stack')}',
    );
    return AlertDialog(
      title: Text(context.tr('未捕获异常')),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                context.tr('应用遇到未捕获的异常，已写入日志；关闭此提示后可以继续使用。'),
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Text(context.tr('错误'), style: theme.textTheme.labelLarge),
              const SizedBox(height: 4),
              SelectableText(
                _bounded('$error'),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Text(context.tr('调用栈'), style: theme.textTheme.labelLarge),
              const SizedBox(height: 4),
              SelectableText(
                _bounded('$stack'),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: report)),
          child: Text(context.tr('复制')),
        ),
        FilledButton(
          key: const ValueKey('uncaught-error-dismiss'),
          onPressed: () => Navigator.of(context).maybePop(),
          child: Text(context.tr('关闭')),
        ),
      ],
    );
  }
}

/// Opens [UncaughtErrorDialog] over the app's navigator.
///
/// One dialog at a time: an error loop (a failing build, a plugin that throws
/// on every frame) must not stack routes until the app is unusable, and the
/// option being off must leave the user completely undisturbed.
class UncaughtErrorPresenter {
  UncaughtErrorPresenter(this.navigatorKey);

  final GlobalKey<NavigatorState> navigatorKey;
  bool _showing = false;

  /// Whether a dialog is currently open.
  bool get showing => _showing;

  /// Shows the dialog when [ExceptionPolicy.shared] allows it.
  Future<void> show(Object error, StackTrace stack, {String? phase}) {
    if (!ExceptionPolicy.shared.dialogEnabled || _showing) {
      return Future<void>.value();
    }
    final BuildContext? context = navigatorKey.currentContext;
    if (context == null || !context.mounted) return Future<void>.value();
    _showing = true;
    // An uncaught error is often reported from inside a build, where pushing a
    // route would be a second error. Present on the frame that is ending.
    final SchedulerBinding binding = SchedulerBinding.instance;
    if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks ||
        binding.schedulerPhase == SchedulerPhase.midFrameMicrotasks) {
      binding.addPostFrameCallback((_) {
        unawaited(_present(error, stack, phase));
      });
      return Future<void>.value();
    }
    return _present(error, stack, phase);
  }

  Future<void> _present(Object error, StackTrace stack, String? phase) async {
    try {
      final BuildContext? context = navigatorKey.currentContext;
      if (context == null || !context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) =>
            UncaughtErrorDialog(error: error, stack: stack, phase: phase),
      );
    } catch (failure, trace) {
      // Reporting an error must never become an error of its own.
      AppLog.shared.record('uncaught error dialog: $failure\n$trace');
    } finally {
      _showing = false;
    }
  }
}
