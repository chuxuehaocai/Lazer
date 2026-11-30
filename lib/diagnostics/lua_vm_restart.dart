import 'dart:async';

/// Bounds automatic Lua VM restarts so a plugin that cannot start again stops
/// instead of looping forever.
///
/// One instance belongs to one crash recovery: [recover] runs the attempts, a
/// failure is counted, a success clears the count, and once
/// [maximumAttempts] consecutive failures are reached the budget reports one
/// give-up and refuses to try again until [reset] — which a user action such as
/// re-enabling the plugin performs.
///
/// An attempt returns `null` to mean "do not try: the plugin changed under me".
/// That is not a failure: the user disabled or replaced the plugin while the
/// recovery was running, so nothing is counted and no dialog is requested.
class LuaVmRestartBudget {
  LuaVmRestartBudget({
    required Future<bool?> Function() attempt,
    void Function()? onGiveUp,
    this.maximumAttempts = defaultMaximumAttempts,
    this.retryDelay = const Duration(milliseconds: 400),
  }) {
    _attempt = attempt;
    _onGiveUp = onGiveUp;
  }

  /// Consecutive restarts a crashed plugin gets before the user is told to
  /// reopen the app.
  static const int defaultMaximumAttempts = 2;

  final int maximumAttempts;

  /// Pause before the second attempt, so a plugin that fails while the disk is
  /// still settling is not hammered in a tight loop.
  final Duration retryDelay;
  late final Future<bool?> Function() _attempt;
  void Function()? _onGiveUp;

  int _failures = 0;
  bool _running = false;
  bool _reported = false;

  /// Consecutive failed attempts in this streak.
  int get failures => _failures;

  /// Whether [recover] is running; a second crash cannot overlap it.
  bool get running => _running;

  /// Whether the streak already spent its budget.
  bool get exhausted => _failures >= maximumAttempts;

  /// Tries to bring the VM back, at most [maximumAttempts] times in a row.
  ///
  /// Returns true when an attempt succeeded, in which case the count is zero
  /// again and the next crash gets a full budget. Returns false when the budget
  /// is spent or an attempt was abandoned; [onGiveUp] fires once per streak.
  Future<bool> recover() async {
    if (_running || exhausted) return false;
    _running = true;
    try {
      var attempts = _failures;
      while (_failures < maximumAttempts) {
        if (attempts > 0) await Future<void>.delayed(retryDelay);
        attempts++;
        final bool? restored = await _attempt();
        if (restored == null) return false;
        if (restored) {
          _failures = 0;
          _reported = false;
          return true;
        }
        _failures++;
      }
      if (!_reported) {
        _reported = true;
        _onGiveUp?.call();
      }
      return false;
    } finally {
      _running = false;
    }
  }

  /// Forgets the streak: a successful start or an explicit user action.
  void reset() {
    _failures = 0;
    _reported = false;
  }
}
