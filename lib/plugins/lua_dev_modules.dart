import 'dart:convert';
import 'dart:typed_data';

import 'package:lua_dardo_plus/lua.dart';
import 'lua_console_evaluator.dart';

/// Give each text chunk its own filename and source line numbers.
void loadPluginChunk(LuaState lua, String path, String source) {
  try {
    if (source.startsWith('\x1bLua') ||
        lua.load(Uint8List.fromList(utf8.encode(source)), '@$path', 't') !=
            ThreadStatus.luaOk) {
      throw const FormatException('Invalid Lua source');
    }
  } catch (error) {
    throw FormatException('$path: $error');
  }
}

void preparePluginModules(
  LuaState lua,
  Map<String, String> sources,
  String entry,
) {
  lua.newTable();
  final table = lua.absIndex(-1);
  for (final file in sources.entries) {
    if (file.key == entry) continue;
    final name = file.key
        .substring(0, file.key.length - 4)
        .replaceAll('/', '.');
    loadPluginChunk(lua, file.key, file.value);
    lua.setField(table, name);
  }
  lua.setGlobal('_bundled_loaders');
  lua.register('_plugin_trace', (state) {
    final frames = <String>[];
    for (final line in state.traceStack().split('\n')) {
      final match = RegExp(r'^\s*\[\d+\] @(.+):(\d+)$').firstMatch(line);
      if (match != null && sources.containsKey(match[1])) {
        frames.add('${match[1]}:${match[2]}');
      }
      if (frames.length == 24) break;
    }
    state.pushString(frames.join('\n'));
    return 1;
  });
}

Future<List<String>> replacePluginModule(
  ConsoleCapableLuaState lua,
  Map<String, String> sources,
  String entry,
  String path,
  String source,
  int budget,
) async {
  if (path == entry || !sources.containsKey(path) || !path.endsWith('.lua')) {
    throw ArgumentError('Expected a bundled non-entry Lua module');
  }
  final name = path.substring(0, path.length - 4).replaceAll('/', '.');
  lua.setTop(0);
  try {
    lua.getGlobal('host');
    lua.getField(-1, 'dev');
    lua.getField(-1, 'reload');
    lua.pushString(name);
    loadPluginChunk(lua, path, source);
    await lua.withInstructionBudget(budget, () => lua.callAsync(2, 0));
    sources[path] = source;
    return [name];
  } finally {
    lua.setTop(0);
  }
}

const luaDevModules = r'''
local loaders, cache, loading, revisions = _bundled_loaders, {}, {}, {}
_bundled_loaders = nil
local function initialize(name, loader)
  if type(loader) ~= "function" then error("unknown module: " .. tostring(name)) end
  if loading[name] then error("circular module: " .. name) end
  loading[name] = true
  local ok, result = pcall(loader)
  loading[name] = nil
  if not ok then error(result) end
  if result == nil then result = true end
  return result
end
function require(name)
  if cache[name] == nil then
    cache[name] = initialize(name, loaders[name])
    revisions[name] = 1
  end
  return cache[name]
end
host.debug = {
  status = function() return _debug("status") end,
  stack = function() return _debug("stack").frames end,
  trace = function(mode) return _debug("trace", {mode=mode}) end,
  events = function(after,limit) return _debug("events", {after=after or 0,limit=limit or 256}).events end,
  locals = function(depth)
    local frame = _debug("stack").frames[depth or 1]
    return frame and frame.locals
  end,
  capabilities = function() return {version=1, stack=true, locals=true, events=true,
    breakpoints=true, step={"into","over","out"}} end,
  breakpoint = function(file,line) return _debug("break", {file=file,line=line}) end,
  clear_breakpoint = function(file,line) return _debug("remove", {file=file,line=line}) end,
  pause = function() return _debug("pause") end
}
host.dev = {
  trace = _plugin_trace,
  modules = function()
    local names, result = {}, {}
    for name in pairs(loaders) do names[#names + 1] = name end
    table.sort(names)
    for i, name in ipairs(names) do
      result[i] = {name=name, loaded=cache[name] ~= nil, revision=revisions[name] or 0}
    end
    return result
  end,
  reload = function(name, replacement)
    if not loaders[name] then error("unknown module: " .. tostring(name)) end
    local loader = replacement or loaders[name]
    local result = initialize(name, loader)
    local old = cache[name]
    if type(old) == "table" and type(result) == "table" and old ~= result
        and getmetatable(old) == nil and getmetatable(result) == nil then
      for key in next, old do rawset(old, key, nil) end
      for key, value in next, result do rawset(old, key, value) end
      result = old
    end
    loaders[name], cache[name] = loader, result
    revisions[name] = (revisions[name] or 0) + 1
    return result
  end
}
''';
