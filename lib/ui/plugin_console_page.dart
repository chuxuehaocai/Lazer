import 'dart:async';

import 'package:flutter/material.dart';
import '../l10n/app_localizations.dart';
import '../plugins/plugin_manager.dart';
import '../plugins/plugin_runtime.dart';
import '../plugins/wasm_console.dart';
import '../widgets/settings_detail.dart';
import 'wasm_console_view_io.dart'
    if (dart.library.js_interop) 'wasm_console_view_web.dart';

class PluginConsolePage extends StatelessWidget {
  const PluginConsolePage({
    super.key,
    required this.plugin,
    required this.manager,
    required this.runtime,
    required this.language,
  });

  final InstalledPlugin plugin;
  final PluginManager manager;
  final PluginRuntime runtime;
  final String language;

  @override
  Widget build(BuildContext context) => SettingsDetailScaffold(
    title: plugin.manifest.name,
    child: Padding(
      padding: EdgeInsets.only(top: SettingsDetailScaffold.topInsetOf(context)),
      child: ListenableBuilder(
        listenable: manager,
        builder: (context, _) {
          if (!plugin.enabled ||
              !identical(plugin.runtime, runtime) ||
              !manager.plugins.contains(plugin)) {
            return Center(child: Text(context.tr('插件会话已结束')));
          }
          return _Console(manager: manager, plugin: plugin, language: language);
        },
      ),
    ),
  );
}

class _Console extends StatefulWidget {
  const _Console({
    required this.manager,
    required this.plugin,
    required this.language,
  });

  final PluginManager manager;
  final InstalledPlugin plugin;
  final String language;

  @override
  State<_Console> createState() => _ConsoleState();
}

class _ConsoleState extends State<_Console> {
  WasmConsoleSession? session;
  late final Future<WasmConsoleSession> ready = _open();

  Future<WasmConsoleSession> _open() async {
    final result = await widget.manager.openConsole(
      widget.plugin,
      widget.language,
    );
    if (mounted) {
      session = result;
    } else {
      await result.close?.call();
    }
    return result;
  }

  @override
  void dispose() {
    unawaited(session?.close?.call());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<WasmConsoleSession>(
    future: ready,
    builder: (context, snapshot) {
      if (snapshot.hasError) return Center(child: Text('${snapshot.error}'));
      final session = snapshot.data;
      return session == null
          ? const Center(child: CircularProgressIndicator())
          : WasmConsoleView(uri: session.uri);
    },
  );
}
