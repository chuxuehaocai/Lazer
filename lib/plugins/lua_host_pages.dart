import 'package:lua_dardo_plus/lua.dart';

import 'plugin_page_navigation.dart';

/// Adds public navigation to the existing host table in each Lua VM.
void installLuaHostPages(
  LuaState lua, {
  required bool navigationAllowed,
  required Future<Object?> Function(String kind, Map<String, dynamic> spec)?
  uiExtensions,
}) {
  Future<int> navigate(LuaState state, {required bool push}) async {
    if (!navigationAllowed) {
      throw const FormatException('Navigation permission required');
    }
    final page = push ? PluginBuiltinPage.fromId(state.toStr(1)) : null;
    final accepted = await uiExtensions?.call('pageNavigation', {
      'operation': push ? 'push' : 'pop',
      if (page != null) 'page': page.id,
    });
    state.pushBoolean(accepted == true);
    return 1;
  }

  final top = lua.getTop();
  try {
    lua.getGlobal('host');
    final host = lua.absIndex(-1);
    lua.newTable();
    final pages = lua.absIndex(-1);
    for (final page in PluginBuiltinPage.values) {
      lua.pushString(page.id);
      lua.setField(pages, page.id);
    }
    lua.pushDartFunction((state) {
      state.createTable(PluginBuiltinPage.values.length, 0);
      for (final page in PluginBuiltinPage.values) {
        state.pushString(page.id);
        state.rawSetI(-2, page.index + 1);
      }
      return 1;
    });
    lua.setField(pages, 'list');
    lua.pushDartFunctionAsync((state) => navigate(state, push: true));
    lua.setField(pages, 'page_push');
    lua.pushDartFunctionAsync((state) => navigate(state, push: false));
    lua.setField(pages, 'page_pop');

    // Older plugins call host.pages() to enumerate their own custom pages.
    lua.newTable();
    lua.getField(host, 'pages');
    lua.setField(-2, '__call');
    lua.setMetatable(pages);
    lua.setField(host, 'pages');
  } finally {
    lua.setTop(top);
  }
}

/// The receiving isolate resolves the current shell and validates the wire id.
Future<bool> dispatchLuaPageNavigation(
  PluginPageNavigation? navigation,
  Map<String, dynamic> spec,
) async => switch (spec['operation']) {
  'push' =>
    await navigation?.push(PluginBuiltinPage.fromId(spec['page'])) ?? false,
  'pop' => await navigation?.pop() ?? false,
  _ => throw const FormatException('Unknown page navigation operation'),
};
