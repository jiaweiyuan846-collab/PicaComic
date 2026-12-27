import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Primary result codes of SQLite that are about this device: PERM, BUSY,
/// LOCKED, NOMEM, READONLY, INTERRUPT, IOERR, FULL, CANTOPEN, PROTOCOL, NOLFS.
const _sqliteDeviceErrors = {3, 5, 6, 7, 8, 9, 10, 13, 14, 15, 22};

/// Whether reading or writing failed on this device. That tells nothing about
/// the content of a file, trying again may work.
bool isDeviceError(Object error) =>
    error is FileSystemException ||
    (error is SqliteException &&
        _sqliteDeviceErrors.contains(error.resultCode));

/// Everything that goes wrong in [read] means that the content is damaged, and
/// becomes a [FormatException], except for an [isDeviceError].
T readContent<T>(T Function() read) {
  try {
    return read();
  } on FormatException {
    rethrow;
  } catch (e) {
    if (isDeviceError(e)) rethrow;
    throw FormatException('Damaged content: $e');
  }
}
