import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lazer_nextgen/plugins/plugin_manifest.dart';
import 'package:lazer_nextgen/ritsu/conversation.dart';
import 'package:lazer_nextgen/ritsu/plugin_draft.dart';
import 'package:lazer_nextgen/ritsu/plugin_preview.dart';

const _entry = '''
local mod = require("lib.counter")
local calls = 0
return {call=function(op)
  if op=="describe" then return {providers={}} end
  calls = calls + 1
  return {calls=calls, value=mod.value, stack=mod.trace(), modules=host.dev.modules(),
    preview=host.info().developmentPreview}
end}
''';

String module(int value) =>
    '''
return {value=$value, trace=function()
  local stack=host.dev.trace()
  return stack
end}
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'reloads a held export in place and keeps the last working revision',
    () async {
      final preview = PluginPreview();
      addTearDown(preview.close);
      final draft = RitsuPluginDraft.create(
        '101',
        PluginType.other,
        'Counter',
      ).edit({'main.lua': _entry, 'lib/counter.lua': module(7)});
      Future<Map> probe() async =>
          jsonDecode((await preview.probe('get', {}))['result']);
      await preview.reload(draft);
      final first = await probe();
      expect(first['preview'], true);
      expect(first['stack'], matches(RegExp(r'lib/counter\.lua:[1-9]\d*')));
      expect(first['value'], 7);
      expect(first['calls'], 1);
      final edited = draft.edit({'lib/counter.lua': module(13)});
      await preview.reload(edited);
      final second = await probe();
      expect(second['value'], 13);
      expect(second['calls'], 2);
      expect(second['modules'].single, {
        'name': 'lib.counter',
        'loaded': true,
        'revision': 2,
      });
      for (final broken in [
        edited.edit({'lib/counter.lua': 'return ('}),
        edited.edit({'lib/counter.lua': 'error("bad candidate")'}),
        edited.edit({'main.lua': 'return ('}),
      ]) {
        await expectLater(preview.reload(broken), throwsA(anything));
        expect(preview.revision, edited.revision);
        expect(preview.lastError, isNotEmpty);
        expect((await probe())['value'], 13);
      }
      expect(
        await preview.evaluate(
          'host.dev.reload("lib.counter", function() return {value=21,trace=host.dev.trace} end).value',
        ),
        ['21'],
      );
      expect((await probe())['value'], 21);
    },
  );

  test(
    'preview storage is private to a VM and protected host calls stay unavailable',
    () async {
      final preview = PluginPreview();
      addTearDown(preview.close);
      final seed = RitsuPluginDraft.create('102', PluginType.other, 'Storage');
      final draft = seed.edit({
        'manifest.json': jsonEncode({
          ...seed.manifest.toJson(),
          'permissions': {
            'storage': true,
            'network': ['example.com'],
          },
        }),
        'main.lua': '''return {call=function(op)
  if op=="describe" then return {providers={}} end
  if op=="get" then return host.storage_get("x") end
  if op=="save" then host.storage_set("x","draft-value"); return true end
  if op=="net" then return host.http({url="https://example.com"}) end
end}''',
      });
      await preview.reload(draft);
      await preview.probe('save', {});
      expect((await preview.probe('get', {}))['result'], '"draft-value"');
      await expectLater(preview.probe('net', {}), throwsA(anything));
      final next = draft.edit({
        'main.lua': '${draft.files["main.lua"]}\n-- restart',
      });
      await preview.reload(next);
      expect((await preview.probe('get', {}))['result'], 'null');
    },
  );

  test(
    'invalid edits leave the project intact and damaged drafts leave history readable',
    () {
      final draft = RitsuPluginDraft.create('103', PluginType.theme, 'Skin');
      expect(
        () => draft.edit({'../escape.lua': 'return {}'}),
        throwsFormatException,
      );
      expect(
        () => draft.edit({
          'manifest.json': draft.files['manifest.json']!.replaceAll(
            'ritsu.103',
            'other.plugin',
          ),
        }),
        throwsFormatException,
      );
      final stored = RitsuChat(
        '103',
        'Plugin',
        draft: draft,
        lines: [ChatLine('user', 'Keep this chat')],
      ).encode();
      expect(RitsuChat.restore('103', stored).draft!.files, draft.files);
      final other = RitsuChat.restore('104', stored);
      expect(other.draft, isNull);
      expect(other.lines.single.text, 'Keep this chat');
    },
  );
}
