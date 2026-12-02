import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/plugin_manager.dart';
import '../plugins/plugin_manifest.dart';

Future<String?> installedStartupSkinVersion(
  PluginManager manager,
  SharedPreferences prefs,
  String id,
) async {
  final raw = prefs.get('lazer.web.plugin.$id');
  if (raw is! String) return null;
  final record = jsonDecode(raw);
  if (record is! Map || record['enabled'] == false) return null;
  final manifest = record['manifest'];
  if (manifest is! Map<String, dynamic>) return null;
  final installed = PluginManifest.fromJson(manifest);
  return installed.id == id ? installed.version : null;
}
