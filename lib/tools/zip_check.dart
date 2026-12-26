import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:zip_flutter/zip_flutter.dart';

/// Size and CRC-32 of every file in a zip, read from its directory.
///
/// Throws a [FormatException] when the zip is not complete.
List<(int, int)> zipEntries(String path) {
  final file = File(path).openSync();
  try {
    final length = file.lengthSync();
    ByteData read(int offset, int count) {
      if (offset < 0 || count < 0 || offset + count > length) {
        throw const FormatException('Incomplete zip');
      }
      file.setPositionSync(offset);
      return ByteData.sublistView(file.readSync(count));
    }

    int u16(ByteData data, int at) => data.getUint16(at, Endian.little);
    int u32(ByteData data, int at) => data.getUint32(at, Endian.little);
    int u64(ByteData data, int at) => data.getUint64(at, Endian.little);

    // The end record is written last, a file without it was cut off.
    final start = max(0, length - 65557);
    final tail = read(start, length - start);
    var end = tail.lengthInBytes - 22;
    while (end >= 0 &&
        (u32(tail, end) != 0x06054b50 ||
            end + 22 + u16(tail, end + 20) != tail.lengthInBytes)) {
      end--;
    }
    if (end < 0) throw const FormatException('Incomplete zip');
    var count = u16(tail, end + 10);
    var size = u32(tail, end + 12);
    var offset = u32(tail, end + 16);
    if (count == 0xffff || size == 0xffffffff || offset == 0xffffffff) {
      final locator = read(start + end - 20, 20);
      if (u32(locator, 0) == 0x07064b50) {
        final record = read(u64(locator, 8), 56);
        count = u64(record, 32);
        size = u64(record, 40);
        offset = u64(record, 48);
      }
    }

    final directory = read(offset, size);
    final entries = <(int, int)>[];
    int at = 0;
    for (int i = 0; i < count; i++) {
      if (at + 46 > size || u32(directory, at) != 0x02014b50) {
        throw const FormatException('Bad zip directory');
      }
      final name = u16(directory, at + 28);
      final extra = u16(directory, at + 30);
      var bytes = u32(directory, at + 24);
      if (bytes == 0xffffffff) {
        for (int e = at + 46 + name; e + 12 <= at + 46 + name + extra;) {
          if (u16(directory, e) == 1) bytes = u64(directory, e + 4);
          e += 4 + u16(directory, e + 2);
        }
      }
      final isDirectory =
          name > 0 && directory.getUint8(at + 46 + name - 1) == 0x2f;
      if (!isDirectory) entries.add((bytes, u32(directory, at + 16)));
      at += 46 + name + extra + u16(directory, at + 32);
    }
    return entries;
  } on RangeError {
    throw const FormatException('Bad zip directory');
  } finally {
    file.closeSync();
  }
}

/// Extract a zip and check every file of it. zip_flutter ignores all errors
/// while extracting, so compare what arrived with the directory of the zip.
/// This does not depend on how the names were encoded.
///
/// Only call this in an isolate that exits right after it. zip_flutter frees
/// some memory twice, the second time in a later event of the isolate.
void extractZip(String zip, String destination) {
  final missing = <(int, int), int>{};
  for (final entry in zipEntries(zip)) {
    missing[entry] = (missing[entry] ?? 0) + 1;
  }
  final sizes = {for (final (size, _) in missing.keys) size};
  Directory(destination).createSync(recursive: true);
  ZipFile.openAndExtract(zip, destination);
  for (final file
      in Directory(destination).listSync(recursive: true, followLinks: false)) {
    if (file is! File) continue;
    final size = file.lengthSync();
    if (!sizes.contains(size)) continue;
    final entry = (size, _crc32(file));
    final left = missing[entry];
    if (left != null) {
      left == 1 ? missing.remove(entry) : missing[entry] = left - 1;
    }
  }
  if (missing.isNotEmpty) throw const FormatException('Damaged zip');
}

final _table = Uint32List.fromList([
  for (int i = 0; i < 256; i++)
    [for (int k = 0; k < 8; k++) k]
        .fold(i, (c, _) => c.isOdd ? 0xedb88320 ^ (c >> 1) : c >> 1)
]);

int _crc32(File file) {
  final input = file.openSync();
  final buffer = Uint8List(1 << 18);
  int crc = 0xffffffff;
  try {
    for (int n; (n = input.readIntoSync(buffer)) > 0;) {
      for (int i = 0; i < n; i++) {
        crc = _table[(crc ^ buffer[i]) & 0xff] ^ (crc >> 8);
      }
    }
  } finally {
    input.closeSync();
  }
  return crc ^ 0xffffffff;
}
