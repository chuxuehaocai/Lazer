import 'dart:async';
import 'dart:collection';

// The VM bridge exposes the current frame only to its Dart host.
// ignore: implementation_imports
import 'package:lua_dardo_plus/src/state/lua_stack.dart';
// ignore: implementation_imports
import 'package:lua_dardo_plus/src/state/lua_state_impl.dart';

import '../diagnostics/app_log.dart';

typedef DebugMap = Map<String, dynamic>;

class LuaVmDebugger {
  LuaVmDebugger(this.vm);
  final LuaStateImpl vm;
  void Function(DebugMap? pause)? onPause;
  final _breakpoints = <String>{};
  final _events = ListQueue<DebugMap>();
  final clock = Stopwatch()..start();
  bool attached = false;
  String _trace = 'off', _step = '';
  int _stepDepth = 0, _sequence = 0, _slice = 0;
  final _positions = Expando<(int, int)>();
  Completer<void>? _gate;
  DebugMap? _pause;
  static final _sensitive = RegExp(
    'token|secret|cookie|password|authorization|api.?key',
    caseSensitive: false,
  );

  Object? _error;
  List<DebugMap> _failureFrames = const [];
  void captureFailure(Object error, LuaStack frame) {
    if (identical(error, _error)) return;
    _error = error;
    _failureFrames = frames(frame, locals: false);
  }

  List<DebugMap> failureFrames(Object error) =>
      identical(_error, error) ? _failureFrames : const [];

  void _arm() {
    vm.inspectionHook = attached || _trace != 'off' ? _instruction : null;
  }

  DebugMap command(String action, [DebugMap args = const {}]) {
    switch (action) {
      case 'attach':
        attached = true;
        _arm();
      case 'detach':
        attached = false;
        _trace = 'off';
        _breakpoints.clear();
        _resume('');
        _arm();
      case 'break':
      case 'remove':
        final path = args['file'], line = args['line'];
        if (path is! String || path.isEmpty || line is! int || line < 1) {
          throw ArgumentError(
            'Expected a source filename and positive line number',
          );
        }
        final key = '$path:$line';
        if (action == 'remove') {
          _breakpoints.remove(key);
        } else {
          if (_breakpoints.length >= 128 && !_breakpoints.contains(key)) {
            throw StateError('128 breakpoints maximum');
          }
          _breakpoints.add(key);
        }
      case 'pause':
        if (attached && _gate == null) _step = 'pause';
      case 'continue':
      case 'into':
      case 'over':
      case 'out':
        if (_gate == null) throw StateError('VM is not paused');
        _resume(action == 'continue' ? '' : action);
      case 'trace':
        final mode = args['mode'];
        if (!const {'off', 'calls', 'lines'}.contains(mode)) {
          throw ArgumentError('Expected off, calls or lines');
        }
        _trace = mode as String;
        _arm();
      case 'events':
        final after = args['after'] as int? ?? 0;
        final limit = (args['limit'] as int? ?? 256).clamp(1, 256);
        return {
          'events': _events
              .where((e) => (e['seq'] as int) > after)
              .take(limit)
              .toList(),
          'sequence': _sequence,
        };
      case 'stack':
        return {'frames': _pause?['frames'] ?? frames(vm.inspectionStack)};
      case 'status':
        break;
      default:
        throw ArgumentError('Unknown debugger command: $action');
    }
    return {
      'attached': attached,
      'trace': _trace,
      'breakpoints': _breakpoints.toList(),
      'pause': _pause,
    };
  }

  void close() {
    attached = false;
    vm.inspectionHook = null;
    final gate = _gate;
    _gate = null;
    _pause = null;
    if (gate != null) gate.completeError(StateError('Lua VM closed'));
  }

  void _resume(String step) {
    _step = step;
    _stepDepth = _pause?['depth'] ?? 0;
    _pause = null;
    final gate = _gate;
    _gate = null;
    if (gate != null) {
      onPause?.call(null);
      gate.complete();
    }
  }

  static String? _path(LuaStack frame) {
    final name = frame.closure?.proto?.source;
    return name != null && name.startsWith('@') ? name.substring(1) : null;
  }

  static int _line(LuaStack frame, int pc) {
    final lines = frame.closure!.proto!.lineInfo;
    return lines.isEmpty ? 0 : lines[pc.clamp(0, lines.length - 1)];
  }

  static int _depth(LuaStack frame) {
    var depth = 0;
    for (LuaStack? f = frame; f != null; f = f.prev) {
      if (_path(f) != null) depth++;
    }
    return depth;
  }

  static List<DebugMap> frames(
    LuaStack? frame, {
    bool locals = true,
    bool before = false,
  }) {
    final result = <DebugMap>[];
    for (var f = frame; f != null && result.length < 24; f = f.prev) {
      final path = _path(f);
      if (path == null) continue;
      final proto = f.closure!.proto!;
      final pc = before && identical(f, frame)
          ? f.pc
          : (f.pc > 0 ? f.pc - 1 : 0);
      final values = <String, Object?>{};
      if (locals) {
        var register = 0;
        for (final variable in proto.locVars) {
          if (variable == null ||
              variable.startPC! > pc ||
              pc >= variable.endPC!) {
            continue;
          }
          if (register >= f.slots.length || values.length == 24) break;
          final v = f.slots[register++];
          final key = variable.varName ?? '?';
          if (key.startsWith('(')) continue;
          values[key] = _sensitive.hasMatch(key)
              ? '[redacted]'
              : switch (v) {
                  null || bool() || num() => v,
                  String() => AppLog.redact(
                    v.substring(0, v.length.clamp(0, 128)),
                  ),
                  _ => '<${v.runtimeType}>',
                };
        }
      }
      result.add({
        'file': path,
        'line': _line(f, pc),
        'functionLine': proto.lineDefined,
        'pc': pc,
        if (locals) 'locals': values,
      });
    }
    return result;
  }

  Future<void>? _instruction(String phase, LuaStack frame) {
    final path = _path(frame);
    if (path == null) return null;
    final pc = frame.pc;
    final line = _line(frame, phase == 'instruction' ? pc : pc - 1);
    if (phase != 'instruction') {
      if (_trace != 'off') _record(phase, path, line, frame);
      if (_step.isNotEmpty && _depth(frame) == 1) _step = '';
      _positions[frame] = null;
      return null;
    }
    final previous = _positions[frame];
    if (_trace != 'off' && previous == null && pc == 0) {
      _record('call', path, line, frame);
    }
    final changed =
        previous == null || previous.$1 != line || pc <= previous.$2;
    _positions[frame] = (line, pc);
    if (changed && _trace == 'lines') _record('line', path, line, frame);
    if (!attached) return null;
    // Yield to debugger commands in a CPU-bound loop, including in a browser
    // where the inspector and VM share an event loop.
    if (++_slice >= 1024) {
      _slice = 0;
      if (_step.isEmpty && !_breakpoints.contains('$path:$line')) {
        return Future<void>.delayed(Duration.zero);
      }
    }
    if (!changed && _step != 'pause') return null;
    final breakpoint = _breakpoints.contains('$path:$line');
    if (!breakpoint && _step.isEmpty) return null;
    final depth = _depth(frame);
    if (!breakpoint &&
        ((_step == 'over' && depth > _stepDepth) ||
            (_step == 'out' && depth >= _stepDepth))) {
      return null;
    }
    final reason = breakpoint ? 'breakpoint' : _step;
    _step = '';
    final gate = _gate = Completer<void>();
    _pause = {
      'reason': reason,
      'file': path,
      'line': line,
      'depth': depth,
      'frames': frames(frame, before: true),
    };
    onPause?.call(_pause);
    return gate.future;
  }

  void _record(String event, String file, int line, LuaStack frame) {
    if (_events.length == 256) _events.removeFirst();
    _events.add({
      'seq': ++_sequence,
      'us': clock.elapsedMicroseconds,
      'functionLine': frame.closure?.proto?.lineDefined,
      'event': event,
      'file': file,
      'line': line,
      'depth': _depth(frame),
    });
  }
}
