import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_core/webview_core.dart';

class WasmConsoleView extends StatefulWidget {
  const WasmConsoleView({super.key, required this.uri});
  final Uri uri;

  @override
  State<WasmConsoleView> createState() => _WasmConsoleViewState();
}

class _WasmConsoleViewState extends State<WasmConsoleView> {
  late final WebViewController controller;
  final focus = FocusNode(canRequestFocus: false);
  bool terminalFocused = false;
  String? loadError;

  static final virtualKeys = {
    for (final entry in kWindowsToLogicalKey.entries) entry.value: entry.key,
    LogicalKeyboardKey.numpadEnter: 13,
  };

  void _send(Map<String, Object?> event) {
    if (mounted) {
      unawaited(
        controller.runJavaScript(
          'window.lazerConsoleKey?.(${jsonEncode(event)})',
        ),
      );
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (mounted && focus.hasFocus && terminalFocused && data?.text != null) {
      _send({'paste': data!.text});
    }
  }

  KeyEventResult _windowsKey(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (!focus.hasFocus ||
        !terminalFocused ||
        keyboard.isMetaPressed ||
        event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final ctrl = keyboard.isControlPressed;
    final alt = keyboard.isAltPressed;
    if ((ctrl && !alt && key == LogicalKeyboardKey.keyV) ||
        (keyboard.isShiftPressed && key == LogicalKeyboardKey.insert)) {
      unawaited(_paste());
    } else {
      final text = event.character;
      // AltGr layouts report Ctrl+Alt together for printable characters.
      final printable =
          text != null &&
          text.isNotEmpty &&
          text.runes.first >= 32 &&
          text != '\x7f' &&
          ((!ctrl && !alt) || (ctrl && alt));
      _send({
        'text': printable ? text : null,
        'key': key.keyLabel.replaceAll(' ', ''),
        'keyCode': virtualKeys[key] ?? 0,
        'ctrlKey': ctrl,
        'altKey': alt,
        'shiftKey': keyboard.isShiftPressed,
      });
    }
    return KeyEventResult.handled;
  }

  @override
  void initState() {
    super.initState();
    controller = WebViewController();
    if (Platform.isWindows) {
      controller.addJavaScriptChannel(
        'LazerConsoleFocus',
        onMessageReceived: (message) =>
            terminalFocused = message.message == 'terminal',
      );
      FocusManager.instance.addEarlyKeyEventHandler(_windowsKey);
    }
    controller
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) =>
              Uri.tryParse(request.url)?.removeFragment() ==
                  widget.uri.removeFragment()
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
          onWebResourceError: (error) {
            if (mounted && error.isForMainFrame == true) {
              setState(() => loadError = error.description);
            }
          },
        ),
      )
      ..loadRequest(widget.uri);
  }

  @override
  void dispose() {
    if (Platform.isWindows) {
      FocusManager.instance.removeEarlyKeyEventHandler(_windowsKey);
    }
    focus.dispose();
    unawaited(controller.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => loadError == null
      ? Focus(
          focusNode: focus,
          child: WebViewWidget(controller: controller),
        )
      : Center(child: Text(loadError!));
}
