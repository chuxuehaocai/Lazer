import '../plugins/plugin_manifest.dart';
import 'conversation.dart';
import 'model.dart';
import 'plugin_draft.dart';
import 'plugin_debugger.dart';
import 'plugin_preview.dart';

const _commands =
    'Use {"tool":"plugin","action":...}. create(type: gateway/theme/other,name); '
    'status; read(path,offset?,length?); write(files:{path:full text or null to delete}); '
    'replace(path,old,new) for one unique substring; run builds/reloads the current draft; '
    'call(operation,args) and eval(source) test the running preview. help(topic: gateway/theme/other/dev). '
    'Use help(topic:debug) for interactive breakpoints and stepping. lines(path,line,count) reads numbered source. '
    'Read logs(after?,limit?) only if needed. After editing, run and verify. Install/export are user actions.';

class RitsuPluginTools {
  final preview = PluginPreview();
  final debugger = RitsuPluginDebugger();
  String? _owner;

  Future<Object> perform(RitsuChat chat, Json action) async {
    if (_owner != chat.id) {
      close();
      _owner = chat.id;
    }
    final op = action['action'];
    final draft = chat.draft;
    if (op == 'help') {
      return {
        'commands': _commands,
        'contract': _contract(action['topic'] ?? draft?.manifest.type.id),
      };
    }
    if (op == 'create') {
      if (draft != null) {
        throw StateError(
          'This chat already has a draft. Edit it or start a new chat.',
        );
      }
      final type = PluginType.values.byName(action['type'] as String);
      final project = RitsuPluginDraft.create(
        chat.id,
        type,
        (action['name'] as String).trim(),
      );
      chat.draft = project;
      return {
        ...project.summary,
        'commands': _commands,
        'contract': _contract(type.id),
      };
    }
    if (op == 'status') {
      return {
        'draft': draft?.summary,
        'preview': preview.inspect(includeLogs: false),
        'commands': _commands,
      };
    }
    if (draft == null) throw StateError('Create a draft first. $_commands');
    switch (op) {
      case 'logs':
        return preview.readLogs(
          after: action['after'] as int? ?? 0,
          limit: action['limit'] as int? ?? 4,
        );
      case 'debug':
        return debugger.perform(preview, action);
      case 'lines':
        final text = draft.files[action['path']];
        if (text == null) throw ArgumentError('Unknown file');
        final lines = text.split('\n');
        final start = (action['line'] as int? ?? 1).clamp(1, lines.length + 1);
        final end = (start + (action['count'] as int? ?? 8).clamp(1, 20)).clamp(
          start,
          lines.length + 1,
        );
        return {
          'lines': [
            for (var i = start; i < end; i++) [i, excerpt(lines[i - 1], 220)],
          ],
          'next': end,
          'total': lines.length,
        };
      case 'read':
        final path = action['path'] as String;
        final source = draft.files[path];
        if (source == null) throw ArgumentError('Unknown file');
        final start = (action['offset'] as int? ?? 0).clamp(0, source.length);
        final end = (start + (action['length'] as int? ?? 2400).clamp(1, 4800))
            .clamp(start, source.length);
        return {
          'path': path,
          'text': source.substring(start, end),
          'next': end,
          'length': source.length,
        };
      case 'replace':
        final path = action['path'] as String, old = action['old'] as String;
        final source = draft.files[path];
        if (source == null ||
            old.isEmpty ||
            !source.contains(old) ||
            source.indexOf(old) != source.lastIndexOf(old)) {
          throw ArgumentError(
            'Expected one exact match. Read the file before retrying.',
          );
        }
        chat.draft = draft.edit({
          path: source.replaceFirst(old, action['new'] as String),
        });
        return chat.draft!.summary;
      case 'write':
        chat.draft = draft.edit(
          Map<String, dynamic>.from(action['files'] as Map),
        );
        return chat.draft!.summary;
      case 'run':
        await debugger.finish();
        await preview.reload(draft);
        return preview.inspect(includeLogs: false);
      case 'call':
        await debugger.finish();
        return preview.probe(
          action['operation'] as String,
          Map<String, dynamic>.from(action['args'] ?? {}),
        );
      case 'eval':
        await debugger.finish();
        return preview.evaluate(action['source'] as String);
      default:
        throw ArgumentError(_commands);
    }
  }

  String _contract(Object? type) => switch (type) {
    'debug' =>
      'Use action:debug with cmd: break/remove(file,line); call(operation,args) returns paused or done; into/over/out/continue await the next stop or result. stack(limit?) -> [file,line,functionLine]; locals(frame:1,names?:[...]) reads one frame. trace(mode:calls/lines/off); events(after?,limit?) -> [seq,event,file,line,depth]; detach. For plugin messages use action:logs(after?,limit?), next is the cursor. Edit the draft, run (releases paused call and reloads), then call again to verify. Carry important observations in a short note.',
    'gateway' =>
      'Return {call=function(op,args)...end}. describe -> {providers={{id=host.info().provider,name=...,capabilities={"search"}}}}. search(query,offset,limit) -> {songs={{id,title,artists={{id,name}},durationMs}}}. song(id) -> song. stream(id,quality) -> {url=...}. lyrics(id) -> {{lines={{text=...,startMs=...}}}}. host.http requires manifest permissions.network and a user grant in the installed plugin. Use host.info().developmentPreview for offline fixtures.',
    'theme' =>
      'describe -> {providers={},theme=true}; theme -> {theme={id,name,version=1,elements={groupedCardRadius=22,controlRadius=16,lyricFontScale=1.12}},layout={...}}. Themes are declarative tokens. host.add_setting accepts {id,type,title,default}; setting_changed receives {id,value}.',
    'other' =>
      'host.add_page({id,title,elements={{id,type,title,text}}}); handle page_event with args.page/id/value. Use host.update_page_element({page,id,text,...}); host.add_player_menu_item({id,label}); host.add_setting({id,type,title,default}). describe -> {providers={}}. Declare player_events for player_event callbacks.',
    _ =>
      'host.dev.modules() lists bundled module names, loaded state and revision. host.dev.reload(name[,factory]) replaces a module in this VM. host.dev.trace() returns Lua file:line frames. host.debug.stack() inspects frames/locals; host.debug.trace("calls"|"lines"|"off") and host.debug.events(after,limit) collect recent events. host.log(level,message,fields) includes source frames. Preview storage is temporary. Preview has no live accounts, player or network grants.',
  };

  void close() {
    debugger.forget();
    preview.close();
    _owner = null;
  }
}
