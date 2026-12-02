import 'dart:async';
import 'package:flutter/foundation.dart';

/// Only time spent executing counts against a request's wall-clock budget.
class LuaDebugClock {
  LuaDebugClock(this.pause, this.budget, this.expire) {
    pause.addListener(_update);
    _update();
  }
  final ValueListenable<Map<String, dynamic>?> pause;
  final Duration budget;
  final void Function() expire;
  final _clock = Stopwatch();
  Timer? _timer;
  void _update() {
    _timer?.cancel();
    if (pause.value != null) {
      _clock.stop();
    } else {
      _clock.start();
      _timer = Timer(budget - _clock.elapsed, () {
        cancel();
        expire();
      });
    }
  }

  void cancel() {
    _timer?.cancel();
    pause.removeListener(_update);
    _clock.stop();
  }

  static Future<T> watch<T>(
    Future<T> task,
    ValueListenable<Map<String, dynamic>?> pause,
    Duration budget,
  ) {
    final done = Completer<T>();
    final clock = LuaDebugClock(
      pause,
      budget,
      () => done.completeError(
        TimeoutException('Lua operation timed out', budget),
      ),
    );
    task.then(
      (v) {
        clock.cancel();
        if (!done.isCompleted) done.complete(v);
      },
      onError: (Object error, StackTrace stack) {
        clock.cancel();
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future;
  }
}
