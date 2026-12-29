import 'dart:async';

/// Thrown when a backup restore cannot start because an in-flight account or
/// source operation did not finish within [SessionGate.restoreWaitTimeout].
class SessionBusyException implements Exception {
  SessionBusyException(this.sourceName);

  final String sourceName;

  String get message => "$sourceName 正在登录，请稍后再试";

  @override
  String toString() => message;
}

/// Unified gate coordinating exclusive backup restores with all shared
/// account/session-modifying operations across built-in and custom sources.
///
/// Rules:
/// 1. One gate: restores are exclusive; account/source mutations are shared.
///    When a restore starts, it waits for already-running shared operations up
///    to [restoreWaitTimeout] (throwing [SessionBusyException] without touching
///    disk on timeout). Any new shared operation arriving while a restore is
///    waiting or swapping fails immediately with [restoringMessage] instead of
///    queueing or replaying after restore. When idle, [run] registers
///    synchronously with zero extra async yield.
/// 2. Stale writes are dropped: each restore swap bumps [epoch]; late callbacks
///    from before a restore check [canWrite] and quietly discard writes while
///    still returning fetched content.
/// 3. Account changes stop retries: [sameSession] verifies restore state,
///    [epoch], registered source instance, and account identity together.
class SessionGate {
  static final _inSharedZone = Object();
  static final _inRestoreZone = Object();

  static const defaultTimeout = Duration(seconds: 30);
  static const restoringMessage = "正在恢复数据，请稍后再试";

  static Duration restoreWaitTimeout = defaultTimeout;

  static int _epoch = 0;
  static int get epoch => _epoch;

  static final _active = <(String, Completer<void>)>[];
  static Completer<void>? _restoring;
  static bool _swapping = false;

  static bool get isRestoring => _restoring != null;
  static bool get isSwapping => _swapping;
  static bool get inSharedZone => Zone.current[_inSharedZone] == true;
  static bool get inRestoreZone => Zone.current[_inRestoreZone] == true;

  /// Whether the caller may mutate live account/session state right now.
  static bool get canMutate =>
      !_swapping && (!isRestoring || inSharedZone || inRestoreZone);

  /// Whether a write originating from [expectedEpoch] is still allowed.
  static bool canWrite([int? expectedEpoch]) =>
      !_swapping && (expectedEpoch == null || expectedEpoch == _epoch);

  /// Unified Rule 3 check before/after automatic re-login retries.
  static bool sameSession({
    required Object? currentSource,
    required Object? initialSource,
    required Object? currentAccount,
    required Object? initialAccount,
    required int epoch,
  }) =>
      !isRestoring &&
      _epoch == epoch &&
      identical(currentSource, initialSource) &&
      identical(currentAccount, initialAccount);

  /// Run a shared account/session-modifying operation under the unified gate.
  ///
  /// Synchronous on the idle path so callers such as concurrent `reLogin`
  /// observe `beginLogin()` before yielding.
  static Future<T> run<T>(
    String label,
    Future<T> Function() action, {
    required T Function() onRestoring,
  }) {
    if (inSharedZone || inRestoreZone) {
      return action();
    }
    if (_restoring != null) {
      return Future.value(onRestoring());
    }
    final entry = (label, Completer<void>());
    _active.add(entry);
    void finish() {
      _active.remove(entry);
      if (!entry.$2.isCompleted) entry.$2.complete();
    }

    try {
      final future = runZoned(action, zoneValues: {_inSharedZone: true});
      return future.whenComplete(finish);
    } catch (_) {
      finish();
      rethrow;
    }
  }

  /// Run a synchronous session mutation only if no restore is active.
  static bool tryRunSync(void Function() action) {
    if (!canMutate) return false;
    action();
    return true;
  }

  /// Run an exclusive backup restore (including any rollback) under the gate.
  static Future<T> runRestore<T>(Future<T> Function() action) async {
    final release = await beginRestore();
    try {
      return await runZoned(action, zoneValues: {_inRestoreZone: true});
    } finally {
      release();
    }
  }

  /// Acquire the exclusive restore gate. Callers should prefer [runRestore].
  static Future<void Function()> beginRestore() async {
    while (_restoring != null) {
      await _restoring!.future;
    }
    final gate = Completer<void>();
    _restoring = gate;
    var released = false;
    void release() {
      if (released) return;
      released = true;
      _swapping = false;
      if (identical(_restoring, gate)) _restoring = null;
      if (!gate.isCompleted) gate.complete();
    }

    final deadline = DateTime.now().add(restoreWaitTimeout);
    while (_active.isNotEmpty) {
      final pending = _active.map((e) => e.$2.future).toList();
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        final name = _active.first.$1;
        release();
        throw SessionBusyException(name);
      }
      try {
        await Future.wait(pending).timeout(remaining);
      } on TimeoutException {
        if (_active.isNotEmpty) {
          final name = _active.first.$1;
          release();
          throw SessionBusyException(name);
        }
      }
    }

    _swapping = true;
    _epoch++;
    return release;
  }
}
