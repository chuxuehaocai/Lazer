import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_core/webview_core.dart';

import '../plugins/plugin_manager.dart';
import '../plugins/wasm/wasm_module_policy.dart';

// The WebView runs only the application's bundled worker. The plugin itself is
// bounded wasm32 bytecode; no plugin HTML, JS or host-call channel is exposed.
class PluginCanvasWorker {
  PluginCanvasWorker(this.manager, this.plugin) {
    ready = _start();
    ready.ignore();
  }
  final PluginManager manager;
  final InstalledPlugin plugin;
  final controller = WebViewController();
  final loaded = Completer<void>();
  late final Future<void> ready;
  Future<void> tail = Future.value();
  Completer<Object?>? reply;
  bool closed = false;
  Widget get view => ExcludeFocus(child: WebViewWidget(controller: controller));

  Future<void> _start() async {
    final module = await manager.readPageModule(plugin);
    if (closed) throw StateError('Session closed');
    validateWasmPluginModule(module);
    final worker = await rootBundle.loadString('web/lazer_wasm_worker.js');
    if (closed) throw StateError('Session closed');
    await controller.addJavaScriptChannel(
      'CanvasReply',
      onMessageReceived: (m) {
        final pending = reply;
        if (pending == null || pending.isCompleted) return;
        try {
          if (m.message.startsWith('!')) {
            throw FormatException(m.message.substring(1));
          }
          if (m.message.length > maxWasmMessageBytes) {
            throw const FormatException('Frame too large');
          }
          pending.complete(jsonDecode(m.message));
        } catch (e, st) {
          pending.completeError(e, st);
        }
      },
    );
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageFinished: (_) {
          if (!loaded.isCompleted) loaded.complete();
        },
      ),
    );
    // Install the receiver after navigation so every platform has registered
    // its JS channel before the worker can acknowledge initialization.
    await controller.loadHtmlString(
      '<!doctype html><meta charset="utf-8"><title>Plugin</title>',
    );
    await loaded.future.timeout(const Duration(seconds: 15));
    if (closed) throw StateError('Session closed');
    await _request("""
      (() => {
        const url = URL.createObjectURL(new Blob([${jsonEncode(worker)}], {type:'text/javascript'}));
        const worker = new Worker(url);
        URL.revokeObjectURL(url);
        window.pageWorker = worker;
        worker.onmessage = ({data}) => {
          if (data === null) CanvasReply.postMessage('null');
          else if (data instanceof ArrayBuffer) CanvasReply.postMessage(new TextDecoder().decode(data));
          else CanvasReply.postMessage('!' + (typeof data === 'string' ? data : 'Host calls unavailable'));
        };
        worker.onerror = () => CanvasReply.postMessage('!Worker unavailable');
        const bytes = Uint8Array.from(atob('${base64Encode(module)}'), c => c.charCodeAt(0));
        worker.postMessage(['start',bytes.buffer],[bytes.buffer]);
        window.pageCall = encoded => {
          const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
          worker.postMessage(['call',bytes.buffer],[bytes.buffer]);
        };
      })();
    """, const Duration(seconds: 10));
  }

  Future<Object?> _request(String script, Duration budget) async {
    if (closed) throw StateError('Session closed');
    final pending = Completer<Object?>();
    pending.future.ignore();
    reply = pending;
    try {
      await controller.runJavaScript(script).timeout(budget);
      return await pending.future.timeout(budget);
    } catch (_) {
      close();
      rethrow;
    } finally {
      reply = null;
    }
  }

  Future<Object?> invoke(String op, Map<String, dynamic> args) {
    final call = tail.then((_) async {
      await ready;
      final bytes = utf8.encode(jsonEncode({'operation': op, 'args': args}));
      if (bytes.length > maxWasmMessageBytes) {
        throw const FormatException('Canvas request too large');
      }
      return _request(
        "window.pageCall('${base64Encode(bytes)}')",
        const Duration(seconds: 3),
      );
    });
    tail = call.then<void>((_) {}, onError: (Object _) {});
    return call;
  }

  void close() {
    if (closed) return;
    closed = true;
    if (!loaded.isCompleted) loaded.complete();
    final p = reply;
    if (p != null && !p.isCompleted) {
      p.completeError(StateError('Session closed'));
    }
    unawaited(controller.dispose());
  }
}
