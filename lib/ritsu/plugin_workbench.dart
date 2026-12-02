import 'dart:convert';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../diagnostics/app_log.dart';
import '../l10n/app_localizations.dart';
import '../plugins/plugin_manifest.dart';
import '../plugins/lua_plugin_runtime.dart';
import '../plugins/lua_debug_commands.dart';
import 'controller.dart';
import 'model.dart';
import 'plugin_draft.dart';

class RitsuWorkbench extends StatefulWidget {
  const RitsuWorkbench({super.key, required this.agent});
  final RitsuController agent;
  @override
  State<RitsuWorkbench> createState() => _WorkbenchState();
}

class _WorkbenchState extends State<RitsuWorkbench> {
  RitsuController get agent => widget.agent;
  final name = TextEditingController();
  final operation = TextEditingController(text: 'describe');
  final arguments = TextEditingController(text: '{}');
  final snippet = TextEditingController(text: 'host.dev.modules()');
  bool luaMode = false;
  PluginType type = PluginType.gateway;
  String file = 'main.lua', output = '';
  bool working = false;
  bool get available =>
      agent.state.ritsuEnabled &&
      agent.state.activeContentKey == agent.scope &&
      identical(agent.config, agent.state.ritsuConfig);
  @override
  void dispose() {
    name.dispose();
    operation.dispose();
    arguments.dispose();
    snippet.dispose();
    super.dispose();
  }

  Future<void> perform(Future<Object?> Function() action) async {
    if (working || agent.busy || !available) return;
    setState(() => working = true);
    try {
      final result = await action();
      if (mounted && result != null) {
        setState(
          () => output = result is String
              ? result
              : const JsonEncoder.withIndent('  ').convert(result),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => output = e is RitsuFailure
              ? context.tr(e.message)
              : excerpt(AppLog.redact(e.toString()), 1600),
        );
      }
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> edit(RitsuPluginDraft draft, String path) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _SourceEditor(path: path, source: draft.files[path]!),
    );
    if (result != null && mounted) {
      await perform(
        () => agent.workbench({
          'action': 'write',
          'files': {path: result},
        }),
      );
    }
  }

  Future<String?> export(RitsuPluginDraft draft) async {
    final filename = '${draft.id}-${draft.manifest.version}.zip';
    final data = XFile.fromData(
      draft.zip(),
      mimeType: 'application/zip',
      name: filename,
    );
    var path = filename;
    if (!kIsWeb) {
      try {
        final where = await getSaveLocation(suggestedName: filename);
        if (where == null) return null;
        path = where.path;
      } on UnimplementedError {
        path = '${(await getApplicationDocumentsDirectory()).path}/$filename';
      } on UnsupportedError {
        path = '${(await getApplicationDocumentsDirectory()).path}/$filename';
      }
    }
    await data.saveTo(path);
    return path;
  }

  @override
  Widget build(BuildContext context) {
    final draft = agent.chat?.draft;
    final draftLabel = context.tr('草稿版本');
    final runningLabel = context.tr('运行版本');
    final enabled = !working && available && !agent.busy;
    final path = draft != null && !draft.files.containsKey(file)
        ? draft.manifest.entry
        : file;
    return Scaffold(
      appBar: AppBar(title: const TrText('插件工作台')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 840),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                if (!available)
                  const TrText('Ritsu 会话已结束。')
                else if (draft == null) ...[
                  const TrText('让 Ritsu 在聊天中编写插件，或从模板创建草稿。'),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<PluginType>(
                    initialValue: type,
                    items: [
                      for (final t in PluginType.values)
                        DropdownMenuItem(value: t, child: TrText(t.label)),
                    ],
                    onChanged: enabled
                        ? (t) => setState(() => type = t ?? type)
                        : null,
                  ),
                  TextField(
                    controller: name,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(labelText: context.tr('插件名称')),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: enabled && name.text.trim().isNotEmpty
                        ? () => perform(
                            () => agent.workbench({
                              'action': 'create',
                              'type': type.id,
                              'name': name.text.trim(),
                            }),
                          )
                        : null,
                    child: const TrText('创建插件草稿'),
                  ),
                ] else ...[
                  Text(
                    draft.manifest.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  SelectableText(
                    '${draft.id} · ${context.tr(draft.manifest.type.label)} · v${draft.manifest.version}',
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: path,
                          items: [
                            for (final f in draft.files.keys)
                              DropdownMenuItem(
                                value: f,
                                child: Text(f, overflow: TextOverflow.ellipsis),
                              ),
                          ],
                          onChanged: enabled
                              ? (f) => setState(() => file = f ?? path)
                              : null,
                        ),
                      ),
                      TextButton(
                        onPressed: enabled ? () => edit(draft, path) : null,
                        child: const TrText('编辑'),
                      ),
                    ],
                  ),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 230),
                    padding: const EdgeInsets.all(10),
                    color: Theme.of(context).colorScheme.surfaceContainer,
                    child: SingleChildScrollView(
                      child: SelectableText(
                        draft.files[path]!,
                        style: const TextStyle(fontFamily: 'monospace'),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '$draftLabel ${draft.revision}   ·   $runningLabel ${agent.pluginTools.preview.revision ?? '—'}',
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: enabled
                            ? () => perform(
                                () => agent.workbench({'action': 'run'}),
                              )
                            : null,
                        icon: const Icon(Icons.refresh),
                        label: const TrText('试运行 / 热重载'),
                      ),
                      OutlinedButton(
                        onPressed: enabled
                            ? () => perform(() => export(draft))
                            : null,
                        child: const TrText('导出 ZIP'),
                      ),
                      OutlinedButton(
                        onPressed: enabled
                            ? () => perform(() async {
                                final installed = await agent
                                    .state
                                    .pluginManager
                                    .importZip(
                                      draft.zip(),
                                      expectedId: draft.id,
                                      expectedVersion: draft.manifest.version,
                                    );
                                if (installed.error case final error?) {
                                  throw StateError(error);
                                }
                                return context.mounted
                                    ? context.tr('插件已安装')
                                    : '';
                              })
                            : null,
                        child: const TrText('安装到播放器'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (agent.pluginTools.preview.runtime case final runtime?)
                    _PreviewDebugger(
                      key: ObjectKey(runtime),
                      runtime: runtime,
                      file: path,
                    ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const TrText('Lua 调试控制台'),
                    value: luaMode,
                    onChanged: enabled
                        ? (value) => setState(() => luaMode = value)
                        : null,
                  ),
                  if (luaMode)
                    TextField(
                      controller: snippet,
                      minLines: 2,
                      maxLines: 8,
                      decoration: const InputDecoration(
                        hintText: 'host.dev.modules()',
                      ),
                    )
                  else ...[
                    TextField(
                      controller: operation,
                      decoration: InputDecoration(
                        labelText: context.tr('测试操作'),
                        hintText: 'search',
                      ),
                    ),
                    TextField(
                      controller: arguments,
                      minLines: 1,
                      maxLines: 4,
                      decoration: InputDecoration(
                        labelText: context.tr('参数（JSON 对象）'),
                      ),
                    ),
                  ],
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton(
                        onPressed:
                            enabled &&
                                agent.pluginTools.preview.revision != null
                            ? () => perform(
                                () => agent.workbench(
                                  luaMode
                                      ? {
                                          'action': 'eval',
                                          'source': snippet.text,
                                        }
                                      : {
                                          'action': 'call',
                                          'operation': operation.text.trim(),
                                          'args': jsonDecode(arguments.text),
                                        },
                                ),
                              )
                            : null,
                        child: const TrText('测试调用'),
                      ),
                      TextButton(
                        onPressed: enabled
                            ? () => perform(
                                () async => agent.pluginTools.preview.inspect(),
                              )
                            : null,
                        child: const TrText('查看诊断'),
                      ),
                    ],
                  ),
                ],
                if (working) const LinearProgressIndicator(),
                if (output.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(output),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PreviewDebugger extends StatefulWidget {
  const _PreviewDebugger({
    super.key,
    required this.runtime,
    required this.file,
  });
  final LuaPluginRuntime runtime;
  final String file;
  @override
  State<_PreviewDebugger> createState() => _PreviewDebuggerState();
}

class _PreviewDebuggerState extends State<_PreviewDebugger> {
  final line = TextEditingController(text: '1');
  bool attached = false;
  String result = '';
  Future<void> control(String input) async {
    try {
      final data = await luaDebugCommand(widget.runtime, input);
      if (mounted) {
        setState(
          () => result = const JsonEncoder.withIndent('  ').convert(data),
        );
      }
    } catch (e) {
      if (mounted) setState(() => result = AppLog.redact(e.toString()));
    }
  }

  @override
  void dispose() {
    if (attached && widget.runtime.acceptsCalls) {
      widget.runtime.debugControl('detach').ignore();
    }
    line.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: const TrText('断点与调用栈'),
      onExpansionChanged: (open) {
        attached = open;
        control(open ? 'attach' : 'detach');
      },
      children: [
        TextField(
          controller: line,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: context.tr('断点行号'),
            prefixText: '${widget.file}:',
          ),
        ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: () =>
                  control('break ${widget.file}:${line.text.trim()}'),
              child: const TrText('添加断点'),
            ),
            TextButton(
              onPressed: () =>
                  control('remove ${widget.file}:${line.text.trim()}'),
              child: const TrText('移除断点'),
            ),
            TextButton(
              onPressed: () => control('trace calls'),
              child: const TrText('追踪调用'),
            ),
            TextButton(
              onPressed: () => control('events'),
              child: const TrText('查看追踪'),
            ),
          ],
        ),
        ValueListenableBuilder<Map<String, dynamic>?>(
          valueListenable: widget.runtime.debugPause,
          builder: (context, stop, _) => stop == null
              ? const SizedBox.shrink()
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      '${stop['reason']} · ${stop['file']}:${stop['line']}',
                    ),
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: () => control('into'),
                          child: const TrText('步入'),
                        ),
                        TextButton(
                          onPressed: () => control('over'),
                          child: const TrText('步过'),
                        ),
                        TextButton(
                          onPressed: () => control('out'),
                          child: const TrText('步出'),
                        ),
                        TextButton(
                          onPressed: () => control('continue'),
                          child: const TrText('继续执行'),
                        ),
                      ],
                    ),
                    SelectableText(
                      const JsonEncoder.withIndent(
                        '  ',
                      ).convert(stop['frames']),
                    ),
                  ],
                ),
        ),
        if (result.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: SingleChildScrollView(child: SelectableText(result)),
          ),
      ],
    );
  }
}

class _SourceEditor extends StatefulWidget {
  const _SourceEditor({required this.path, required this.source});
  final String path, source;
  @override
  State<_SourceEditor> createState() => _SourceEditorState();
}

class _SourceEditorState extends State<_SourceEditor> {
  late final text = TextEditingController(text: widget.source);
  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.path),
    content: SizedBox(
      width: 680,
      child: TextField(
        controller: text,
        minLines: 4,
        maxLines: 18,
        autocorrect: false,
        enableSuggestions: false,
        style: const TextStyle(fontFamily: 'monospace'),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const TrText('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, text.text),
        child: const TrText('保存'),
      ),
    ],
  );
}
