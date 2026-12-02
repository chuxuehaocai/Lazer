import 'dart:convert';

import '../diagnostics/app_log.dart';
import '../plugins/lua_plugin_runtime.dart';
import '../plugins/lua_theme_engine.dart';
import '../plugins/plugin_extensions.dart';
import '../plugins/plugin_manifest.dart';
import '../plugins/plugin_package.dart';
import 'model.dart';
import 'plugin_draft.dart';

/// A draft never inherits an installed plugin's session, grants or UI callbacks.
class PluginPreview {
  _PreviewRevision? _active, _starting;
  String? lastError;
  List<(int, String)> failedLogs = const [];
  int _sequence = 0;
  int? get revision => _active?.draft.revision;
  LuaPluginRuntime? get runtime => _active?.runtime;

  Future<Json> reload(RitsuPluginDraft draft) async {
    final active = _active;
    if (active != null && active.draft.id == draft.id) {
      final paths = {...active.draft.files.keys, ...draft.files.keys};
      final changed = paths
          .where((p) => active.draft.files[p] != draft.files[p])
          .toList();
      if (changed.length == 1) {
        final path = changed.single;
        if (path.endsWith('.lua') &&
            path != draft.manifest.entry &&
            active.draft.files.containsKey(path) &&
            draft.files.containsKey(path)) {
          try {
            await active.runtime.reloadModule(path, draft.files[path]!);
            active.draft = draft;
            active.description = null;
            active.record('Reloaded $path');
            lastError = null;
            failedLogs = const [];
            return inspect();
          } catch (e) {
            lastError = _message(e);
            rethrow;
          }
        }
      }
    }
    final next = _PreviewRevision(draft, () => ++_sequence);
    _starting = next;
    try {
      await next.runtime.start().timeout(next.runtime.timeout);
      final description = await next.runtime.invoke('describe');
      if (description is! Map || description.containsKey('error')) {
        throw const FormatException('describe must return a descriptor table');
      }
      if (draft.manifest.type == PluginType.theme &&
          await LuaThemeEngine.load(next.runtime, description) == null) {
        throw const FormatException('Expected a theme or layout bundle');
      }
      next.description = excerpt(jsonEncode(description), 1000);
      if (!identical(_starting, next)) throw StateError('Preview closed');
      final previous = _active;
      _active = next;
      _starting = null;
      lastError = null;
      failedLogs = const [];
      await previous?.runtime.shutdown();
      return inspect();
    } catch (e) {
      if (identical(_starting, next)) {
        _starting = null;
        lastError = _message(e);
        failedLogs = List.of(next.logs);
      }
      await next.runtime.shutdown();
      rethrow;
    }
  }

  static String _message(Object error) =>
      excerpt(AppLog.redact(error.toString()), 1200);

  Future<Json> probe(String operation, Json args) async {
    final active = _active;
    if (active == null) throw StateError('Run the draft first');
    final clock = Stopwatch()..start();
    try {
      final result = await active.runtime.invoke(operation, args);
      final output = excerpt(AppLog.redact(jsonEncode(result)), 1800);
      if (operation == 'describe') active.description = output;
      active.record('$operation · ${clock.elapsedMilliseconds} ms · $output');
      return {
        'revision': active.draft.revision,
        'result': output,
        'elapsedMs': clock.elapsedMilliseconds,
      };
    } catch (e) {
      active.record('$operation · ${_message(e)}');
      rethrow;
    }
  }

  Future<List<String>> evaluate(String source) async {
    final active = _active;
    if (active == null) throw StateError('Run the draft first');
    try {
      final lines = await active.runtime.evaluate(source);
      final result = lines
          .take(12)
          .map((s) => excerpt(AppLog.redact(s), 240))
          .toList();
      active.record('Lua · ${result.join('\n')}');
      return result;
    } catch (e) {
      active.record('Lua · ${_message(e)}');
      rethrow;
    }
  }

  Json readLogs({int after = 0, int limit = 4}) {
    final entries = [...?_active?.logs, ...failedLogs]
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final page = entries
        .where((e) => e.$1 > after)
        .take(limit.clamp(1, 12))
        .toList();
    return {
      'items': [
        for (final e in page) [e.$1, e.$2],
      ],
      'next': page.lastOrNull?.$1 ?? after,
      'latest': _sequence,
    };
  }

  Json inspect({bool includeLogs = true}) => {
    'runningRevision': revision,
    if (_active case final active?) ...{
      if (active.description != null) 'describe': active.description,
      'pages': active.pages.map((p) => p.id).toList(),
      'settings': active.settings.toList(),
      'menu': active.menu.toList(),
      if (includeLogs)
        'logs': active.logs.reversed
            .take(8)
            .toList()
            .reversed
            .map((e) => e.$2)
            .toList(),
    },
    if (lastError != null) 'lastReloadError': lastError,
    if (includeLogs && failedLogs.isNotEmpty)
      'failedLogs': failedLogs.reversed.take(4).map((e) => e.$2).toList(),
  };
  void close() {
    _starting?.runtime.close();
    _starting = null;
    _active?.runtime.close();
    _active = null;
    failedLogs = const [];
    lastError = null;
  }
}

class _PreviewRevision {
  _PreviewRevision(this.draft, this.nextSequence);
  final int Function() nextSequence;
  RitsuPluginDraft draft;
  String? description;
  final pages = <LuaPluginPage>[];
  final settings = <String>{}, menu = <String>{};
  final logs = <(int, String)>[];
  void record(String s) {
    if (logs.length >= 24) logs.removeAt(0);
    logs.add((nextSequence(), excerpt(AppLog.redact(s), 400)));
  }

  late final runtime = LuaPluginRuntime(
    manifest: draft.manifest,
    sources: {
      for (final e in draft.files.entries)
        if (e.key.endsWith('.lua')) e.key: e.value,
    },
    resources: {
      for (final e in draft.files.entries)
        if (isPluginTextResource(e.key)) e.key: e.value,
    },
    dataDirectory: 'ritsu-preview-${draft.id}',
    developmentPreview: true,
    timeout: const Duration(seconds: 5),
    instructionLimit: 250000,
    onLog: (e) => record(
      '${DateTime.now().toIso8601String()} ${e['level']} ${e['message']} ${jsonEncode(e['data'] ?? {})} ${jsonEncode(e['stack'] ?? [])}',
    ),
    onPageAdded: (spec) async {
      LuaPluginPageEditor.register(
        pages,
        LuaPluginPage.fromSpec(
          pluginId: draft.id,
          pluginName: draft.manifest.name,
          spec: spec,
        ),
      );
      return true;
    },
    onPageEdited: (spec) async => LuaPluginPageEditor.apply(
      pages: pages,
      pluginId: draft.id,
      pluginName: draft.manifest.name,
      spec: spec,
    ),
    onSettingAdded: (spec) async {
      final setting = LuaPluginSetting.fromSpec(
        pluginId: draft.id,
        pluginName: draft.manifest.name,
        spec: spec,
      );
      settings.add(setting.id);
      return setting.value;
    },
    onPlayerMenuItemAdded: (spec) async {
      final item = LuaPlayerMenuItem.fromSpec(
        pluginId: draft.id,
        pluginName: draft.manifest.name,
        spec: spec,
      );
      menu.add(item.id);
      return true;
    },
  );
}
