import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';

import '../plugins/plugin_manifest.dart';
import '../plugins/plugin_package.dart';

/// One project per chat. Its installation identity stays fixed across edits.
class RitsuPluginDraft {
  RitsuPluginDraft._(this.id, this.revision, Map<String, String> source)
    : files = Map.unmodifiable(source) {
    if (files.length > 32 ||
        files.keys.any((p) => !PluginManifest.safePath(p)) ||
        files.keys.map((p) => p.toLowerCase()).toSet().length != files.length) {
      throw const FormatException(
        'Invalid or duplicate draft path (32 files maximum)',
      );
    }
    var bytes = 0;
    for (final s in files.values) {
      final n = utf8.encode(s).length;
      if (n > 96 * 1024) {
        throw const FormatException('Draft file exceeds 96 KiB');
      }
      bytes += n;
    }
    if (bytes > 384 * 1024) {
      throw const FormatException('Draft exceeds 384 KiB');
    }
    if (manifest.id != id ||
        manifest.runtime != PluginRuntimeKind.lua ||
        !files.containsKey(manifest.entry) ||
        files.keys.any((p) => !isAllowedPluginFile(manifest, p))) {
      throw const FormatException(
        'Keep the draft ID, a valid Lua entry and supported text files',
      );
    }
  }
  final String id;
  final int revision;
  final Map<String, String> files;
  late final PluginManifest manifest = PluginManifest.decode(
    files['manifest.json'] ?? '',
  );
  Map<String, dynamic> get summary => {
    'id': id,
    'type': manifest.type.id,
    'name': manifest.name,
    'revision': revision,
    'files': files.keys.toList(),
  };
  Map<String, dynamic> toJson() => {
    'id': id,
    'revision': revision,
    'files': files,
  };
  factory RitsuPluginDraft.restore(String chatId, Map raw) {
    if (raw['id'] != 'ritsu.$chatId') {
      throw const FormatException('Invalid draft identity');
    }
    return RitsuPluginDraft._(
      'ritsu.$chatId',
      raw['revision'] as int,
      Map<String, String>.from(raw['files']),
    );
  }
  RitsuPluginDraft edit(Map<String, dynamic> changes) {
    if (changes.isEmpty) return this;
    final next = Map.of(files);
    for (final e in changes.entries) {
      if (e.value == null) {
        next.remove(e.key);
      } else {
        next[e.key] = e.value as String;
      }
    }
    return RitsuPluginDraft._(id, revision + 1, next);
  }

  Uint8List zip() {
    final archive = Archive();
    for (final e in files.entries) {
      archive.addFile(ArchiveFile.bytes(e.key, utf8.encode(e.value)));
    }
    return ZipEncoder().encodeBytes(archive);
  }

  factory RitsuPluginDraft.create(String chatId, PluginType type, String name) {
    final id = 'ritsu.$chatId';
    final manifest = {
      'apiVersion': 1,
      'id': id,
      'name': name,
      'version': '1.0.0',
      'runtime': 'lua',
      'type': type.id,
      'entry': 'main.lua',
      if (type == PluginType.gateway) ...{
        'provider': 'rs$chatId',
        'capabilities': ['search'],
      },
    };
    return RitsuPluginDraft._(id, 1, {
      'manifest.json': const JsonEncoder.withIndent('  ').convert(manifest),
      'main.lua': switch (type) {
        PluginType.gateway => _gateway,
        PluginType.theme => _theme,
        PluginType.other => _page,
      },
    });
  }
}

const _gateway =
    r'''-- Configure your station URL in the installed plugin's settings.
local url = host.add_setting({id="stream_url", type="text", title="Stream URL", default=""})
local song = {id="station", title="My radio", artists={{id="radio", name="Radio"}}}
return {call=function(op, a)
  if op == "describe" then
    local info = host.info()
    return {providers={{id=info.provider, name=info.name, capabilities={"search"}}}}
  elseif op == "setting_changed" and a.id == "stream_url" then
    url = a.value
    return true
  elseif op == "search" then
    local hit = string.find(string.lower(song.title), string.lower(a.query or ""), 1, true)
    return {songs=hit and (a.offset or 0)==0 and {song} or {}}
  elseif op == "song" and a.id == song.id then
    return song
  elseif op == "stream" and a.id == song.id then
    if url == "" then return {error={code=400, message="Set the stream URL first"}} end
    return {url=url}
  end
end}
''';

const _theme = r'''return {call=function(op, a)
  if op == "describe" then return {providers={}, theme=true} end
  if op == "theme" then
    return {theme={id=host.info().plugin, name=host.info().name, version=1,
      elements={groupedCardRadius=22, controlRadius=16, lyricFontScale=1.12}}}
  end
end}
''';

const _page = r'''local count = 0
host.add_page({id="counter", title=host.info().name, elements={
  {type="text", id="score", text="0"},
  {type="button", id="tap", title="+1"}
}})
return {call=function(op, a)
  if op == "describe" then return {providers={}} end
  if op == "page_event" and a.page == "counter" and a.id == "tap" then
    count = count + 1
    host.update_page_element({page="counter", id="score", text=tostring(count)})
    host.log("info", "count", {value=count})
    return count
  end
end}
''';
