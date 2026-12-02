import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

abstract final class OobePreferences {
  static const String completedKey = 'lazer_oobe_completed';

  /// Call with the startup snapshot, before bootstrap can create usage records.
  static Future<bool> shouldShowOnLaunch(SharedPreferences prefs) async {
    final Object? completed = prefs.get(completedKey);
    if (completed is bool) return !completed;

    // Earlier releases already saved local scans, update checks, themes and
    // playback under lazer_, audio settings under hifi_, and web plugins here.
    final bool upgrading = prefs.getKeys().any(
      (key) =>
          key != completedKey &&
          (key.startsWith('lazer_') ||
              key.startsWith('hifi_') ||
              key.startsWith('lazer.web.plugin.')),
    );
    try {
      // Remember a fresh install even if the listener exits before finishing
      // and the background library scan has since written its own marker.
      await _write(prefs, upgrading);
    } catch (error) {
      debugPrint('OOBE: could not initialize the welcome preference: $error');
    }
    return !upgrading;
  }

  static Future<void> markCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    // SharedPreferences updates its cache even when a platform write fails.
    // Always send the value on retry so success means the store accepted it.
    await _write(prefs, true);
  }

  static Future<void> _write(SharedPreferences prefs, bool completed) async {
    if (!await prefs.setBool(completedKey, completed)) {
      throw StateError('Could not save the welcome preference');
    }
  }
}
