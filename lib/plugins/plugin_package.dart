// i18n:data — validation messages are interface keys shown by the plugin UI
// through `context.tr`.
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'plugin_manifest.dart';

import 'wasm_console.dart';

const maxPluginArchiveBytes = 16 * 1024 * 1024;
const maxPluginFileBytes = 2 * 1024 * 1024;
const maxPluginUnpackedBytes = 8 * 1024 * 1024;
const maxPluginFiles = 256;

void validateWasmModuleBytes(Uint8List bytes) {
  const header = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
  if (bytes.length > maxPluginFileBytes) throw const FormatException('插件解压后体积过大。');
  for (var i = 0; i < header.length; i++) {
    if (bytes.length <= i || bytes[i] != header[i]) {
      throw const FormatException('Wasm 插件入口必须是 WebAssembly v1 二进制模块。');
    }
  }
}

/// Static frontend source is data, never evaluated by the Flutter host.
bool isPluginTextResource(String name) =>
    name != 'manifest.json' &&
    const [
      '.json',
      '.md',
      '.txt',
      '.html',
      '.css',
      '.js',
      '.svg',
    ].any(name.endsWith);

bool isAllowedPluginFile(PluginManifest manifest, String name) =>
    (name == wasmPageModuleName && manifest.supportsCanvas) ||
    name == 'manifest.json' || name == 'LICENSE' || name == manifest.consoleImage || isPluginTextResource(name) ||
    switch (manifest.runtime) {
      PluginRuntimeKind.lua => name.endsWith('.lua'),
      PluginRuntimeKind.wasm => name == manifest.entry,
    };

class PluginPackage {
  const PluginPackage(
    this.manifest,
    this.files,
    this.sources, {
    this.resources = const <String, String>{},
  });
  final PluginManifest manifest;
  final Map<String, Uint8List> files;
  final Map<String, String> sources;

  /// Text resources bundled with a plugin. Lua source files are kept in
  /// [sources] and the manifest is exposed through `host.info()`; the
  /// remaining small text files are available to the plugin as read-only
  /// resources so a provider can ship JSON tables, signatures, or examples
  /// without asking for filesystem access.
  final Map<String, String> resources;
}

/// Decode, verify and validate away from the UI isolate before any installation.
PluginPackage decodePluginPackage(Uint8List bytes) {
  if (bytes.length > maxPluginArchiveBytes) {
    throw const FormatException('插件包不能超过 16 MB。');
  }
  final archive = _openPluginZip(bytes);
  final raw = <String, Uint8List>{};
  final names = <String>{};
  var total = 0;
  for (final file in archive) {
    if (!file.isFile || file.isSymbolicLink) continue;
    final name = _pluginZipName(file.name);
    if (name == null) continue;
    if (!PluginManifest.safePath(name) || !names.add(name.toLowerCase())) {
      throw const FormatException('插件包含不安全或重复的文件路径。');
    }
    if (names.length > maxPluginFiles) {
      throw const FormatException('插件文件过多。');
    }
    // Check the ZIP's stated size before inflation, then check the actual bytes.
    final limit = name.split('/').last == wasmConsoleImageName
        ? maxConsoleImageBytes : maxPluginFileBytes;
    if (file.size > limit ||
        total + file.size > maxPluginUnpackedBytes) {
      throw const FormatException('插件解压后体积过大。');
    }
    final content = file.content;
    total += content.length;
    if (content.length != file.size || total > maxPluginUnpackedBytes) {
      throw const FormatException('插件解压后体积过大。');
    }
    raw[name] = content;
  }
  final files = _hoistPluginRoot(raw);
  final manifestBytes = files['manifest.json'];
  if (manifestBytes == null) {
    throw const FormatException('ZIP 根目录缺少 manifest.json。');
  }
  final manifest = PluginManifest.decode(utf8.decode(manifestBytes));
  final module = files[manifest.entry];
  if (module == null) throw const FormatException('缺少插件入口。');
  if (files.keys.any((name) => !isAllowedPluginFile(manifest, name))) {
    throw const FormatException('插件包含与运行时不匹配的文件。');
  }
  if (manifest.consoleImage != null) validateConsoleImage(files[manifest.consoleImage]);
  if (manifest.runtime == PluginRuntimeKind.wasm) validateWasmModuleBytes(module);
  if (manifest.supportsCanvas) {
    final module = files[wasmPageModuleName];
    if (module == null) throw const FormatException('Missing view.wasm');
    validateWasmModuleBytes(module);
  }
  return PluginPackage(
    manifest,
    files,
    {
      for (final entry in files.entries)
        if (entry.key.endsWith('.lua')) entry.key: utf8.decode(entry.value),
    },
    resources: {
      for (final entry in files.entries)
        if (isPluginTextResource(entry.key))
          entry.key: utf8.decode(entry.value),
    },
  );
}

Archive _openPluginZip(Uint8List bytes) {
  Object? first;
  try {
    return ZipDecoder().decodeBytes(bytes, verify: true);
  } catch (error) {
    first = error;
  }
  try {
    return ZipDecoder().decodeBytes(bytes);
  } catch (_) {
    throw FormatException('无法识别这个 ZIP。$first');
  }
}

/// Windows 资源管理器会把路径写成反斜杠，打包整个文件夹时入口也不在根上。
String? _pluginZipName(String raw) {
  var name = raw.replaceAll('\\', '/').trim();
  while (name.startsWith('./')) {
    name = name.substring(2);
  }
  if (name.isEmpty || name.endsWith('/')) return null;
  final lower = name.toLowerCase();
  if (lower.startsWith('__macosx/') ||
      lower == '.ds_store' ||
      lower.endsWith('/.ds_store') ||
      lower == 'thumbs.db' ||
      lower.endsWith('/thumbs.db')) {
    return null;
  }
  return name;
}

Map<String, Uint8List> _hoistPluginRoot(Map<String, Uint8List> files) {
  if (files.containsKey('manifest.json') || files.isEmpty) return files;
  final roots = <String>{};
  for (final name in files.keys) {
    final slash = name.indexOf('/');
    if (slash <= 0) return files;
    roots.add(name.substring(0, slash));
    if (roots.length > 1) return files;
  }
  final prefix = '${roots.single}/';
  return {
    for (final entry in files.entries)
      entry.key.substring(prefix.length): entry.value,
  };
}
