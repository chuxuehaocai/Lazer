import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Decides whether an uncaught error also interrupts the user.
///
/// Logging never depends on this: every uncaught error reaches [AppLog] and the
/// crash dump regardless. This only answers "may I open a dialog?", and it is
/// off by default so a plugin or platform hiccup never steals focus. The
/// developer option in the Lua console turns it on and persists the choice
/// through the same preference store as every other setting.
class ExceptionPolicy extends ChangeNotifier {
  ExceptionPolicy({
    bool dialogEnabled = false,
    SharedPreferences? preferences,
  }) {
    _dialogEnabled = dialogEnabled;
    _preferences = preferences;
  }

  /// The instance the app uses. Tests construct their own.
  static final ExceptionPolicy shared = ExceptionPolicy();

  /// Key in the shared preference store; matches the other `lazer_` options.
  static const String preferenceKey = 'lazer_uncaught_error_dialog';

  SharedPreferences? _preferences;
  bool _dialogEnabled = false;

  /// Whether an uncaught error opens a dialog. Defaults to false.
  bool get dialogEnabled => _dialogEnabled;

  /// Reads the stored choice. A missing or unreadable store keeps the default.
  Future<void> load([SharedPreferences? preferences]) async {
    try {
      _preferences =
          preferences ?? _preferences ?? await SharedPreferences.getInstance();
    } catch (error) {
      // A platform without the preference plugin still runs the app; the
      // option then behaves as a session-only switch.
      debugPrint('ExceptionPolicy: preferences unavailable: $error');
      return;
    }
    final bool? stored = _preferences!.getBool(preferenceKey);
    if (stored == null || stored == _dialogEnabled) return;
    _dialogEnabled = stored;
    notifyListeners();
  }

  /// Stores the choice and notifies listeners at once, before the write lands.
  Future<void> setDialogEnabled(bool value) async {
    if (_dialogEnabled == value) return;
    _dialogEnabled = value;
    notifyListeners();
    try {
      await _preferences?.setBool(preferenceKey, value);
    } catch (error) {
      debugPrint('ExceptionPolicy: preference write failed: $error');
    }
  }
}
