import 'dart:ffi';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/app.dart';

/// 仅用于手机, 电脑上没有作用
void setKeepScreenOn() async{
  if(!App.isMobile)  return;
  var channel = const MethodChannel("com.github.pacalini.pica_comic/keepScreenOn");
  await channel.invokeMethod("set");
}

void cancelKeepScreenOn() async{
  if(!App.isMobile)  return;
  var channel = const MethodChannel("com.github.pacalini.pica_comic/keepScreenOn");
  await channel.invokeMethod("cancel");
}

const _esContinuous = 0x80000000;
const _esSystemRequired = 0x1;
const _esDisplayRequired = 0x2;

/// Windows的SetThreadExecutionState, 返回之前的状态, 失败时为0
@visibleForTesting
int Function(int) setThreadExecutionState = DynamicLibrary.open("kernel32.dll")
    .lookupFunction<Uint32 Function(Uint32), int Function(int)>(
        "SetThreadExecutionState");

/// 仅用于Windows, 为true时不息屏也不睡眠, 直到传入false. 状态属于调用它的线程
void setWindowsDisplayRequired(bool value) {
  if (!App.isWindows) return;
  setThreadExecutionState(value
      ? _esContinuous | _esSystemRequired | _esDisplayRequired
      : _esContinuous);
}
