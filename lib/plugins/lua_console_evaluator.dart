import 'dart:convert';
import 'dart:typed_data';
import 'lua_vm_debugger.dart';

import 'package:lua_dardo_plus/lua.dart';
// The interpreter exposes instruction dispatch on its implementation.
// ignore: implementation_imports
import 'package:lua_dardo_plus/src/state/lua_state_impl.dart';

/// Thrown when a chunk spends its instruction budget.
///
/// Typed so the worker can turn "this VM cannot continue" into the timeout code
/// the runtime already recovers from, instead of matching on message text.
class LuaInstructionBudgetException implements Exception {
  const LuaInstructionBudgetException(this.budget);

  /// The limit that was exhausted; negative means "unlimited" was never set.
  final int budget;

  @override
  String toString() => 'Lua instruction limit exceeded ($budget)';
}

/// Plugin calls and interactive chunks share a configurable budget across nested
/// calls, including protected calls, so loops cannot freeze the UI.
class ConsoleCapableLuaState extends LuaStateImpl {
  ConsoleCapableLuaState({this.consoleInstructionBudget = 20000}) {
    inspectionFailure = debugger.captureFailure;
  }

  /// Budget for interactive snippets. A negative value means unlimited.
  int consoleInstructionBudget;
  late final debugger = LuaVmDebugger(this);

  ThreadStatus _loadConsole(String source) =>
      load(Uint8List.fromList(utf8.encode(source)), '@console.lua', 't');
  int? _remaining;
  int _budget = 0;

  /// Bounds normal plugin calls as well as interactive console snippets. A
  /// malformed provider must fail its request and release the playback lane
  /// instead of spinning the VM until the outer timeout expires.
  Future<T> withInstructionBudget<T>(
    int budget,
    Future<T> Function() action,
  ) async {
    final int? previous = _remaining;
    final int previousBudget = _budget;
    _budget = budget;
    _remaining = budget < 0 ? null : budget;
    try {
      return await action();
    } finally {
      _remaining = previous;
      _budget = previousBudget;
    }
  }

  @override
  int fetch() {
    final remaining = _remaining;
    if (remaining != null) {
      if (remaining <= 0) throw LuaInstructionBudgetException(_budget);
      _remaining = remaining - 1;
    }
    return super.fetch();
  }

  Future<List<String>> evaluate(String source) async {
    if (source.length > 16 * 1024) {
      throw ArgumentError('Lua input exceeds 16 KiB');
    }
    final output = <String>[];
    var characters = 0;
    void write(String value) {
      if (output.length >= 200 || characters >= 32 * 1024) return;
      final available = 32 * 1024 - characters;
      final bounded = value.length > available
          ? value.substring(0, available)
          : value;
      output.add(bounded);
      characters += bounded.length;
    }

    setTop(0);
    register('print', (state) {
      if (output.length >= 200 || characters >= 32 * 1024) return 0;
      final line = StringBuffer();
      for (var i = 1; i <= state.getTop(); i++) {
        if (line.length >= 32 * 1024 - characters) break;
        if (i > 1) line.write('\t');
        line.write(_display(state, i));
      }
      write(line.toString());
      return 0;
    });
    // Coroutine states do not inherit the instruction counter. Interactive
    // sessions deliberately keep their code on this one bounded state.
    setTop(0);
    _budget = consoleInstructionBudget;
    _remaining = consoleInstructionBudget < 0 ? null : consoleInstructionBudget;
    try {
      final text = source.startsWith('=') ? source.substring(1) : source;
      var expression = false;
      try {
        expression = _loadConsole('return $text') == ThreadStatus.luaOk;
      } catch (_) {
        // This interpreter throws parser exceptions instead of always returning
        // luaErrSyntax. Retry assignments/statements with a clean stack.
      }
      if (!expression) {
        setTop(0);
        if (_loadConsole(text) != ThreadStatus.luaOk) {
          throw FormatException(toStr(-1) ?? 'Invalid Lua source');
        }
      }
      await callAsync(0, luaMultret);
      for (var i = 1; i <= getTop(); i++) {
        if (output.length >= 200 || characters >= 32 * 1024) break;
        write(_display(this, i));
      }
      return output;
    } finally {
      _remaining = null;
      setTop(0);
    }
  }
}

String _display(LuaState lua, int index) => switch (lua.type(index)) {
  LuaType.luaNil => 'nil',
  LuaType.luaBoolean => '${lua.toBoolean(index)}',
  LuaType.luaNumber =>
    lua.isInteger(index) ? '${lua.toInteger(index)}' : '${lua.toNumber(index)}',
  LuaType.luaString => lua.toStr(index) ?? '',
  LuaType.luaTable => _displayTable(lua, index),
  final type => '<${type.name}>',
};

/// A shallow preview keeps public page lists and status tables readable even
/// when a value contains cycles, large strings, or user-defined metamethods.
String _displayTable(LuaState lua, int index) {
  final table = lua.absIndex(index);
  final top = lua.getTop();
  final entries = <String>[];
  String field(int index) {
    if (lua.isTable(index)) return '{…}';
    final value = _display(lua, index);
    if (lua.type(index) != LuaType.luaString) return value;
    return jsonEncode(
      value.length > 256 ? '${value.substring(0, 256)}…' : value,
    );
  }

  try {
    lua.pushNil();
    while (lua.next(table)) {
      if (entries.length == 24) {
        entries.add('…');
        break;
      }
      final value = field(-1);
      final sequential =
          lua.isInteger(-2) && lua.toInteger(-2) == entries.length + 1;
      entries.add(sequential ? value : '[${field(-2)}] = $value');
      lua.pop(1);
    }
  } finally {
    lua.setTop(top);
  }
  return '{${entries.join(', ')}}';
}
