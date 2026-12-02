import 'dart:async';
import '../diagnostics/app_log.dart';
import '../plugins/lua_plugin_runtime.dart';
import 'model.dart';
import 'plugin_preview.dart';

/// Holds only the current chat's preview. A suspended invocation stays alive
/// across model turns while control messages bypass the VM's invocation queue.
class RitsuPluginDebugger {
  LuaPluginRuntime? _target;
  Future<Json>? _invocation;

  Future<Json> perform(PluginPreview preview, Json action) async {
    final runtime = preview.runtime;
    if (runtime == null) throw StateError('Run the draft first');
    final cmd = action['cmd'];
    if (cmd == 'detach') {
      await finish();
      return {'state': 'detached'};
    }
    if (!identical(_target, runtime)) {
      await finish();
      if ((await runtime.debugControl('status'))['attached'] == true) {
        throw StateError('The manual debugger is attached');
      }
      await runtime.debugControl('attach');
      _target = runtime;
    }
    final stop = runtime.debugPause.value;
    switch (cmd) {
      case 'break':
      case 'remove':
        final file = action['file'];
        if (!runtime.sources.containsKey(file)) {
          throw ArgumentError('Use a bundled Lua filename');
        }
        await runtime.debugControl(cmd, {'file': file, 'line': action['line']});
        return {
          'file': file,
          'line': action['line'],
          'enabled': cmd == 'break',
        };
      case 'call':
        if (_invocation != null) {
          throw StateError('Step, continue or detach the current call first');
        }
        if (stop != null) {
          throw StateError(
            'Detach from the paused callback before starting a call',
          );
        }
        return _observe(runtime, () async {
          _invocation = preview
              .probe(
                action['operation'] as String,
                Map<String, dynamic>.from(action['args'] ?? {}),
              )
              .then<Json>(
                (v) => {'state': 'done', ...v},
                onError: (Object e) => <String, dynamic>{
                  'state': 'failed',
                  'error': excerpt(AppLog.redact(e.toString()), 600),
                },
              );
        });
      case 'into':
      case 'over':
      case 'out':
      case 'continue':
        if (stop == null || _invocation == null) {
          throw StateError('No suspended call');
        }
        return _observe(runtime, () async {
          await runtime.debugControl(cmd);
        });
      case 'stack':
      case 'locals':
        if (stop == null) throw StateError('No suspended call');
        final frames = stop['frames'] as List;
        if (cmd == 'stack') {
          return {
            'frames': [
              for (final f in frames.take(
                (action['limit'] as int? ?? 6).clamp(1, 24),
              ))
                [f['file'], f['line'], f['functionLine']],
            ],
            'depth': stop['depth'],
          };
        }
        final depth = action['frame'] as int? ?? 1;
        if (depth < 1 || depth > frames.length) {
          throw RangeError('Unknown frame');
        }
        final locals = frames[depth - 1]['locals'] as Map;
        final names = action['names'] as List? ?? locals.keys.toList();
        return {
          'frame': depth,
          'locals': {
            for (final k in names.take(12))
              if (locals.containsKey(k)) k: locals[k],
          },
        };
      case 'trace':
        await runtime.debugControl('trace', {'mode': action['mode']});
        return {'trace': action['mode']};
      case 'events':
        final after = action['after'] as int? ?? 0;
        final page = await runtime.debugControl('events', {
          'after': after,
          'limit': (action['limit'] as int? ?? 5).clamp(1, 16),
        });
        final events = page['events'] as List;
        return {
          'items': [
            for (final e in events)
              [e['seq'], e['event'], e['file'], e['line'], e['depth']],
          ],
          'next': events.isEmpty ? after : events.last['seq'],
          'latest': page['sequence'],
        };
      default:
        throw ArgumentError('Unknown debug command');
    }
  }

  Future<Json> _observe(
    LuaPluginRuntime runtime,
    Future<void> Function() dispatch,
  ) async {
    final hit = Completer<Json>();
    final previous = runtime.debugPause.value;
    void listen() {
      final stop = runtime.debugPause.value;
      if (stop != null && !identical(stop, previous) && !hit.isCompleted) {
        hit.complete({
          'state': 'paused',
          'file': stop['file'],
          'line': stop['line'],
          'reason': stop['reason'],
          'depth': stop['depth'],
        });
      }
    }

    runtime.debugPause.addListener(listen);
    try {
      await dispatch();
      final call = _invocation;
      if (call == null) throw StateError('Preview closed');
      final result = await Future.any([hit.future, call]);
      if (result['state'] != 'paused' && identical(call, _invocation)) {
        _invocation = null;
      }
      return result;
    } finally {
      runtime.debugPause.removeListener(listen);
    }
  }

  /// Release a paused VM before edits are run, a reply finishes, or a chat closes.
  Future<void> finish() async {
    final runtime = _target, call = _invocation;
    forget();
    if (runtime != null && runtime.acceptsCalls) {
      try {
        await runtime.debugControl('detach');
        await call;
      } catch (_) {
        // A dead preview cannot be left attached or reused.
        runtime.close();
      }
    }
  }

  void forget() {
    _target = null;
    _invocation = null;
  }
}
