import 'dart:async';

import 'package:flutter/foundation.dart';

/// Coordinates exclusive backup restores with account/session mutations.
class SessionGate {
  static final _inRestoreZone = Object();

  static const restoringMessage = "正在恢复数据，请稍后再试";
  static const restoredRetryMessage = "数据刚恢复，请重新登录";

  // Only publish completed batches. A view built midway through a swap must
  // not treat a partially loaded registry as the next usable session.
  static final _restored = ValueNotifier<int>(0);
  static ValueListenable<int> get restored => _restored;

  static int _epoch = 0;
  static int get epoch => _epoch;

  static Completer<void>? _swapping;

  static bool get isSwapping => _swapping != null;
  static bool get inRestoreZone => Zone.current[_inRestoreZone] == true;
  static bool get isBlocked => isSwapping && !inRestoreZone;

  static bool canWrite([int? expectedEpoch]) =>
      (!isSwapping || inRestoreZone) &&
      (expectedEpoch == null || expectedEpoch == _epoch);

  static bool sameSession({
    required Object? currentSource,
    required Object? initialSource,
    required Object? currentAccount,
    required Object? initialAccount,
    required int epoch,
  }) =>
      !isSwapping &&
      _epoch == epoch &&
      identical(currentSource, initialSource) &&
      identical(currentAccount, initialAccount);

  static bool tryRunSync(void Function() action) {
    if (isBlocked) return false;
    action();
    return true;
  }

  static Future<T> runRestore<T>(Future<T> Function() action) async {
    while (_swapping != null) {
      await _swapping!.future;
    }
    final gate = Completer<void>();
    _swapping = gate;
    _epoch++;
    try {
      return await runZoned(action, zoneValues: {_inRestoreZone: true});
    } finally {
      if (identical(_swapping, gate)) _swapping = null;
      if (!gate.isCompleted) gate.complete();
      _restored.value = _epoch;
    }
  }
}
