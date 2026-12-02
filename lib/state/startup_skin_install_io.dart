import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/plugin_manager_io.dart';
import '../plugins/plugin_manifest.dart';
import '../plugins/plugin_package.dart' show maxPluginFileBytes;

/// Checks only the installation that produced the selected cached skin.
Future<String?> installedStartupSkinVersion(
  PluginManager manager,
  SharedPreferences prefs,
  String id,
) async {
  final directory = p.join((await manager.root).path, id);
  final manifest = File(p.join(directory, 'manifest.json'));
  if (await FileSystemEntity.type(directory, followLinks: false) !=
          FileSystemEntityType.directory ||
      await File(p.join(directory, '.disabled')).exists() ||
      await FileSystemEntity.type(manifest.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await manifest.length() > maxPluginFileBytes) {
    return null;
  }
  final installed = PluginManifest.decode(await manifest.readAsString());
  return installed.id == id ? installed.version : null;
}
