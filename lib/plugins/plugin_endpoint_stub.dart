import 'dart:typed_data';

import 'plugin_manifest.dart';

class PluginEndpoint {
  PluginEndpoint(Future<bool> Function(String) requestPermission);

  Future<Map<String, dynamic>> send(Map<String, dynamic> spec) async =>
      throw const PluginException('此服务需要原生客户端，请在桌面或移动版 Lazer 中打开。');

  Future<Uint8List?> thumbnail(PluginManifest manifest, Uri uri) async => null;

  void close() {}
}
