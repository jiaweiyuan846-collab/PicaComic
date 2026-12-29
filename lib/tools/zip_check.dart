import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:zip_flutter/zip_flutter.dart';

typedef _Entry = ({
  String name,
  int size,
  int crc,
  int packed,
  int method,
  int offset
});

/// Size and CRC-32 of every file in a zip, read from its directory.
///
/// Throws a [FormatException] when the zip is not complete.
List<(int, int)> zipEntries(String path) =>
    _sizes(_readDirectory(path));

List<(int, int)> _sizes(List<_Entry> entries) => [
      for (final entry in entries)
        if (!_isFolder(entry)) (entry.size, entry.crc)
    ];

bool _isFolder(_Entry entry) => entry.name.endsWith('/');

String _decodeName(Uint8List name) {
  try {
    return utf8.decode(name);
  } on FormatException {
    return latin1.decode(name);
  }
}

List<_Entry> _readDirectory(String path) {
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
    final entries = <_Entry>[];
    int at = 0;
    for (int i = 0; i < count; i++) {
      if (at + 46 > size || u32(directory, at) != 0x02014b50) {
        throw const FormatException('Bad zip directory');
      }
      final name = u16(directory, at + 28);
      final extra = u16(directory, at + 30);
      var bytes = u32(directory, at + 24);
      var packed = u32(directory, at + 20);
      var start = u32(directory, at + 42);
      for (int e = at + 46 + name; e + 12 <= at + 46 + name + extra;) {
        if (u16(directory, e) == 1) {
          // Only has the values that do not fit above.
          var value = e + 4;
          int next() => u64(directory, (value += 8) - 8);
          if (bytes == 0xffffffff) bytes = next();
          if (packed == 0xffffffff) packed = next();
          if (start == 0xffffffff) start = next();
        }
        e += 4 + u16(directory, e + 2);
      }
      entries.add((
        name: _decodeName(
            Uint8List.sublistView(directory, at + 46, at + 46 + name)),
        size: bytes,
        crc: u32(directory, at + 16),
        packed: packed,
        method: u16(directory, at + 10),
        offset: start,
      ));
      at += 46 + name + extra + u16(directory, at + 32);
    }
    return entries;
  } on RangeError {
    throw const FormatException('Bad zip directory');
  } finally {
    file.closeSync();
  }
}

final _separator = RegExp(Platform.isWindows ? r'[/\\]' : '/');

/// Whether [name] points out of the folder that a zip is unpacked to.
bool _isOutside(String name) =>
    name.startsWith(_separator) ||
    Platform.isWindows && name.startsWith(RegExp('[A-Za-z]:')) ||
    name.split(_separator).contains('..');

final _badWindowsName = RegExp(
    r'[<>:"|?*\x00-\x1f]|^[. ]+$|^(con|prn|aux|nul|com[1-9]|lpt[1-9]) *(\.|$)',
    caseSensitive: false);

/// Whether no file can have the [name] on this system.
bool _isBadName(String name) => Platform.isWindows
    ? name.length > 255 || _badWindowsName.hasMatch(name)
    : utf8.encode(name).length > 255 || name.contains('\x00');

/// Throws a [FormatException] if the names in a zip do not fit on this system,
/// so that it can never be unpacked here.
void _checkNames(List<_Entry> entries) {
  // Whether it is a file, by path.
  final paths = <String, bool>{};
  for (final entry in entries) {
    final parts = entry.name
        .split(_separator)
        .where((part) => part.isNotEmpty && part != '.')
        .toList();
    if (_isOutside(entry.name) ||
        parts.isEmpty && !_isFolder(entry) ||
        parts.any(_isBadName)) {
      throw const FormatException('Bad name in the zip');
    }
    var path = '';
    for (int i = 0; i < parts.length; i++) {
      var part = parts[i];
      if (Platform.isWindows) part = part.replaceFirst(RegExp(r'[. ]+$'), '');
      if (Platform.isWindows || Platform.isMacOS) part = part.toLowerCase();
      path += '/$part';
      final isFile = i == parts.length - 1 && !_isFolder(entry);
      final other = paths[path];
      if (other != null && (other || isFile)) {
        throw const FormatException('Several files with one name in the zip');
      }
      paths[path] = isFile;
    }
  }
}

/// Unpack every file of a zip directly into [destination] while verifying its
/// names, headers, size and CRC-32. Large files are streamed directly to disk.
///
/// Throws a [FormatException] if the zip or its names are invalid, even if
/// writing to [destination] also fails. Throws a [FileSystemException] if the
/// zip is valid but could not be saved here.
void _checkContent(String path, String destination, List<_Entry> entries) {
  _checkNames(entries);
  final file = File(path).openSync();
  FileSystemException? writeError;
  try {
    final length = file.lengthSync();
    for (final entry in entries) {
      final parts = entry.name
          .split(_separator)
          .where((part) => part.isNotEmpty && part != '.')
          .toList();
      if (_isFolder(entry)) {
        if (parts.isNotEmpty && writeError == null) {
          try {
            Directory('$destination/${parts.join(Platform.pathSeparator)}')
                .createSync(recursive: true);
          } on FileSystemException catch (e) {
            writeError = e;
          }
        }
        continue;
      }
      RandomAccessFile? out;
      File? outFile;
      if (writeError == null) {
        final target =
            File('$destination/${parts.join(Platform.pathSeparator)}');
        try {
          target.parent.createSync(recursive: true);
          out = target.openSync(mode: FileMode.write);
          outFile = target;
        } on FileSystemException catch (e) {
          writeError = e;
        }
      }

      final content = _Content(out, (e) => writeError ??= e);
      var valid = false;
      try {
        _readEntry(file, length, entry, content);
        valid = true;
      } finally {
        content.close(ignoreError: !valid);
        if (!valid && outFile != null) {
          try {
            if (outFile.existsSync()) outFile.deleteSync();
          } catch (_) {}
        }
      }
    }
  } finally {
    file.closeSync();
  }
  if (writeError case final error?) throw error;
}

void _readEntry(RandomAccessFile file, int length, _Entry entry, _Content content) {
  if (entry.offset < 0 || entry.packed < 0 || entry.size < 0) {
    throw const FormatException('Damaged zip');
  }
  file.setPositionSync(entry.offset);
  final header = ByteData.sublistView(file.readSync(30));
  if (header.lengthInBytes < 30 ||
      header.getUint32(0, Endian.little) != 0x04034b50) {
    throw const FormatException('Damaged zip');
  }
  final dataOffset = entry.offset +
      30 +
      header.getUint16(26, Endian.little) +
      header.getUint16(28, Endian.little);
  if (dataOffset < 0 ||
      dataOffset > length ||
      dataOffset + entry.packed > length) {
    throw const FormatException('Incomplete zip');
  }
  file.setPositionSync(dataOffset);
  final Sink<List<int>> input = switch (entry.method) {
    0 => content,
    8 => ZLibDecoder(raw: true).startChunkedConversion(content),
    _ => throw const FormatException('Damaged zip'),
  };
  for (int left = entry.packed; left > 0;) {
    final data = file.readSync(min(left, 1 << 18));
    if (data.isEmpty) throw const FormatException('Incomplete zip');
    left -= data.length;
    input.add(data);
  }
  input.close();
  if (content.size != entry.size || content.crc != entry.crc) {
    throw const FormatException('Damaged zip');
  }
}

class _Content implements Sink<List<int>> {
  _Content(this._output, this._onWriteError, [this.bytes]);

  final BytesBuilder? bytes;

  RandomAccessFile? _output;
  final void Function(FileSystemException) _onWriteError;
  int size = 0;
  int _crc = 0xffffffff;

  int get crc => _crc ^ 0xffffffff;

  @override
  void add(List<int> data) {
    size += data.length;
    bytes?.add(data);
    _crc = _updateCrc(_crc, data, data.length);
    final out = _output;
    if (out != null && data.isNotEmpty) {
      try {
        out.writeFromSync(data);
      } on FileSystemException catch (e) {
        _onWriteError(e);
        try {
          out.closeSync();
        } catch (_) {}
        _output = null;
      }
    }
  }

  @override
  void close({bool ignoreError = false}) {
    final out = _output;
    if (out != null) {
      _output = null;
      try {
        out.closeSync();
      } on FileSystemException catch (e) {
        if (!ignoreError) _onWriteError(e);
      }
    }
  }
}

/// Verifies an export without duplicating the library on disk. Only the
/// database and queue are extracted. Each page is read and CRC-checked once,
/// and all remaining entries (attachments, pending downloads) are streamed
/// through the same verifier with no output file.
class LibraryZip {
  LibraryZip._(this._path, this._remaining);

  final String _path;
  final Map<String, _Entry> _remaining;

  static LibraryZip open(String path, String destination) {
    final entries = _readDirectory(path);
    _checkNames(entries);
    final files = {
      for (final entry in entries)
        if (!_isFolder(entry)) entry.name: entry
    };
    _checkContent(path, destination, [
      for (final name in ['download/download.db', 'download/newDownload.json'])
        if (files.remove(name) case final entry?) entry,
    ]);
    return LibraryZip._(path, files);
  }

  Iterable<(String, int)> get files => _remaining.values.map((e) => (e.name, e.size));

  Future<Uint8List> read(String name) {
    final path = _path;
    final entry = _remaining.remove(name);
    if (entry == null) throw const FormatException('Missing ZIP entry');
    return Isolate.run(() {
      final bytes = BytesBuilder(copy: false);
      _verify(path, [entry], bytes);
      return bytes.takeBytes();
    });
  }

  void verifyRemaining() => _verify(_path, _remaining.values, null);

  static void _verify(String path, Iterable<_Entry> entries, BytesBuilder? bytes) {
    final file = File(path).openSync();
    try {
      final length = file.lengthSync();
      for (final entry in entries) {
        _readEntry(file, length, entry, _Content(null, (e) => throw e, bytes));
      }
    } finally {
      file.closeSync();
    }
  }
}

/// Extract a zip and check every file of it. zip_flutter ignores all errors
/// while extracting, so compare what arrived with the directory of the zip.
/// This does not depend on how the names were encoded. If zip_flutter fails or
/// leaves files missing, fall back to streaming extraction in Dart.
///
/// Throws a [FormatException] if the zip is damaged, and a
/// [FileSystemException] if it is fine but could not be saved here.
///
/// Only call this in an isolate that exits right after it. zip_flutter frees
/// some memory twice, the second time in a later event of the isolate.
void extractZip(String zip, String destination) {
  final entries = _readDirectory(zip);
  if (entries.any((entry) => _isOutside(entry.name))) {
    throw const FormatException('Path outside of the folder in the zip');
  }
  final missing = <(int, int), int>{};
  for (final entry in _sizes(entries)) {
    missing[entry] = (missing[entry] ?? 0) + 1;
  }
  final sizes = {for (final (size, _) in missing.keys) size};
  Directory(destination).createSync(recursive: true);
  try {
    ZipFile.openAndExtract(zip, destination);
  } on ZipException {
    _checkContent(zip, destination, entries);
    return;
  }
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
  if (missing.isNotEmpty) {
    _checkContent(zip, destination, entries);
  }
}

final _table = Uint32List.fromList([
  for (int i = 0; i < 256; i++)
    [for (int k = 0; k < 8; k++) k]
        .fold(i, (c, _) => c.isOdd ? 0xedb88320 ^ (c >> 1) : c >> 1)
]);

int _updateCrc(int crc, List<int> data, int length) {
  for (int i = 0; i < length; i++) {
    crc = _table[(crc ^ data[i]) & 0xff] ^ (crc >> 8);
  }
  return crc;
}

int _crc32(File file) {
  final input = file.openSync();
  final buffer = Uint8List(1 << 18);
  int crc = 0xffffffff;
  try {
    for (int n; (n = input.readIntoSync(buffer)) > 0;) {
      crc = _updateCrc(crc, buffer, n);
    }
  } finally {
    input.closeSync();
  }
  return crc ^ 0xffffffff;
}
