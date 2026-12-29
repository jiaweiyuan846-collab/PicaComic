import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';

/// Some document providers expose a writable file but no volume information.
Future<int?> availableExportBytes(String directory) async {
  try {
    if (Platform.isIOS) {
      return await const MethodChannel('pica/hd').invokeMethod<int>('available');
    }
    if (Platform.isWindows) return _windowsSpace(directory);
    final result = await Process.run('df', ['-Pk', directory],
        environment: {'LC_ALL': 'C'});
    if (result.exitCode != 0) return null;
    final match = RegExp(r'\s(\d+)\s+\d+%\s').firstMatch(result.stdout as String);
    if (match != null) return int.parse(match[1]!) * 1024;
  } on Exception {
    return null;
  }
  return null;
}

int? _windowsSpace(String directory) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final allocate = kernel.lookupFunction<
      Pointer<Void> Function(Uint32, IntPtr),
      Pointer<Void> Function(int, int)>('LocalAlloc');
  final free = kernel.lookupFunction<Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)>('LocalFree');
  final query = kernel.lookupFunction<
      Int32 Function(Pointer<Uint16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Uint16>, Pointer<Uint64>, Pointer<Uint64>,
          Pointer<Uint64>)>('GetDiskFreeSpaceExW');
  final units = Directory(directory).absolute.path.codeUnits;
  final buffer = allocate(0, 8 + (units.length + 1) * 2);
  if (buffer == nullptr) return null;
  try {
    final available = buffer.cast<Uint64>();
    final path = (available + 1).cast<Uint16>();
    path.asTypedList(units.length).setAll(0, units);
    path[units.length] = 0;
    if (query(path, available, nullptr, nullptr) == 0) return null;
    return available.value;
  } finally {
    free(buffer);
  }
}
