import 'dart:async';

/// Built-in routes Lua can request in the main application window.
enum PluginBuiltinPage {
  oobe('oobe'),
  settings('settings'),
  plugins('plugins'),
  nowPlaying('now_playing');

  const PluginBuiltinPage(this.id);
  final String id;

  static PluginBuiltinPage fromId(Object? id) => values.firstWhere(
    (page) => page.id == id,
    orElse: () => throw const FormatException('Unknown built-in page'),
  );
}

/// Owned by the mounted shell. A request completes when navigation is accepted.
abstract interface class PluginPageNavigation {
  FutureOr<bool> push(PluginBuiltinPage page);

  /// Returns false if the current route is outside the public page stack.
  FutureOr<bool> pop();
}
