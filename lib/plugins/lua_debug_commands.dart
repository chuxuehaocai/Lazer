import 'dart:convert';
import 'lua_plugin_runtime.dart';

const luaDebugHelp = '''/debug attach [plugin-id]
/debug break <file>:<line>    /debug remove <file>:<line>
/debug pause                  /debug continue
/debug into                   /debug over                  /debug out
/debug stack                  /debug status
/debug trace calls|lines|off  /debug events
/debug call <operation> [JSON]
/debug detach''';

Future<Object?> luaDebugCommand(LuaPluginRuntime runtime, String input) async {
  final space = input.indexOf(' ');
  final verb = space < 0 ? input : input.substring(0, space);
  final arg = space < 0 ? '' : input.substring(space + 1).trim();
  if (verb == 'call') {
    final end = arg.indexOf(' ');
    final operation = end < 0 ? arg : arg.substring(0, end);
    if (operation.isEmpty) {
      throw ArgumentError('Expected a plugin operation name');
    }
    final args = end < 0
        ? <String, dynamic>{}
        : jsonDecode(arg.substring(end + 1)) as Map<String, dynamic>;
    return runtime.invoke(operation, args);
  }
  if (verb == 'break' || verb == 'remove') {
    final match = RegExp(r'^(.+):([1-9]\d*)$').firstMatch(arg);
    if (match == null) throw ArgumentError('Expected file:line');
    return runtime.debugControl(verb, {
      'file': match[1],
      'line': int.parse(match[2]!),
    });
  }
  if (verb == 'trace') return runtime.debugControl(verb, {'mode': arg});
  if (arg.isNotEmpty) throw ArgumentError(luaDebugHelp);
  return runtime.debugControl(verb);
}
