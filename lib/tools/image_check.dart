import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// Whether [data] is an image that was not cut off, or null if its structure
/// does not tell, then only [canDecode] can.
///
/// Reads the whole image, so rather call it in an isolate.
bool? isWholeImage(Uint8List data) {
  final view = ByteData.sublistView(data);
  bool at(int offset, List<int> bytes) {
    if (offset < 0 || offset + bytes.length > data.length) return false;
    for (int i = 0; i < bytes.length; i++) {
      if (data[offset + i] != bytes[i]) return false;
    }
    return true;
  }

  if (at(0, [0xff, 0xd8, 0xff])) return _isWholeJpeg(data, view);
  if (at(0, [0x89, 0x50, 0x4e, 0x47])) {
    int offset = 8;
    var hasData = false;
    while (offset + 12 <= data.length) {
      final end = at(offset + 4, 'IEND'.codeUnits);
      final length = view.getUint32(offset);
      if (length > 0 && at(offset + 4, 'IDAT'.codeUnits)) hasData = true;
      offset += 12 + length;
      if (end) return hasData && offset <= data.length;
    }
    return false;
  }
  if (at(0, 'GIF8'.codeUnits)) return _isWholeGif(data);
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) {
    final size = view.getUint32(4, Endian.little);
    return size >= 12 && data.length >= 8 + size;
  }
  if (at(4, 'ftyp'.codeUnits)) {
    // avif and heic, a list of boxes that start with their size
    int offset = 0;
    while (offset + 8 <= data.length) {
      var size = view.getUint32(offset);
      if (size == 0) return null; // up to the end, wherever that is
      if (size == 1 && offset + 16 <= data.length) {
        size = view.getUint64(offset + 8);
      }
      if (size < 8) return false;
      offset += size;
    }
    return offset == data.length;
  }
  if (at(0, 'BM'.codeUnits) && data.length > 14) {
    final size = view.getUint32(2, Endian.little);
    return size <= 14 ? null : data.length >= size;
  }
  if (at(0, [0x49, 0x49, 0x2a, 0]) || at(0, [0x4d, 0x4d, 0, 0x2a])) {
    return _isWholeTiff(view);
  }
  return null;
}

bool _isWholeJpeg(Uint8List data, ByteData view) {
  // Segments are skipped, a thumbnail in one has an end marker too.
  int offset = 2;
  int? components;
  var oneScan = false;
  var hasData = false;
  while (offset + 2 <= data.length) {
    final marker = data[offset + 1];
    if (data[offset] != 0xff ||
        marker < 0xc0 || // image data
        marker >= 0xd0 && marker <= 0xd8 || // has no content
        marker == 0xff) {
      if (data[offset] != 0xff) hasData = true;
      offset++;
      continue;
    }
    if (marker == 0xd9) return hasData;
    if (offset + 4 > data.length) return false;
    if ((marker == 0xc0 || marker == 0xc1) && offset + 9 < data.length) {
      components = data[offset + 9];
    }
    if (marker == 0xda && offset + 4 < data.length) {
      oneScan = data[offset + 4] == components;
    }
    offset += 2 + view.getUint16(offset + 2);
  }
  // Some encoders leave out the end marker. That is only fine when nothing
  // else is missing, which can be told if there is a single scan.
  if (!oneScan) return false;
  final ended = Uint8List(data.length + 2)
    ..setAll(0, data)
    ..setAll(data.length, [0xff, 0xd9]);
  try {
    img.JpegData().read(ended); // throws if there are not enough blocks
    return true;
  } catch (_) {
    return false;
  }
}

bool? _isWholeGif(Uint8List data) {
  if (data.length < 13) return false;
  int colors(int flags) => flags & 0x80 == 0 ? 0 : 3 << ((flags & 7) + 1);
  int offset = 13 + colors(data[10]);
  var frames = 0;
  while (offset < data.length) {
    switch (data[offset]) {
      case 0x3b:
        return frames > 0;
      case 0: // padding
        offset++;
        continue;
      case 0x21:
        offset += 2;
      case 0x2c:
        if (offset + 10 > data.length) return false;
        offset += 11 + colors(data[offset + 9]);
        frames++;
      default:
        return false;
    }
    while (offset < data.length && data[offset] != 0) {
      offset += data[offset] + 1;
    }
    offset++;
  }
  // Ends after a complete frame, only the end marker may be missing.
  return offset == data.length && frames > 0 ? null : false;
}

/// Whether the image data that a TIFF refers to is there.
bool? _isWholeTiff(ByteData view) {
  final order = view.getUint8(0) == 0x49 ? Endian.little : Endian.big;
  int short(int offset) => view.getUint16(offset, order);
  int long(int offset) => view.getUint32(offset, order);
  List<int>? read(int entry) {
    final type = short(entry + 2);
    if (type != 3 && type != 4) return null;
    final size = type == 3 ? 2 : 4;
    final count = long(entry + 4);
    final start = count * size > 4 ? long(entry + 8) : entry + 8;
    if (start + count * size > view.lengthInBytes) throw RangeError('Cut off');
    return [
      for (int i = 0; i < count; i++)
        type == 3 ? short(start + i * size) : long(start + i * size)
    ];
  }

  try {
    int directory = long(4);
    if (directory == 0) return null;
    for (int n = 0; directory != 0 && n < 1000; n++) {
      List<int>? offsets, lengths;
      final count = short(directory);
      for (int i = 0; i < count; i++) {
        final entry = directory + 2 + i * 12;
        switch (short(entry)) {
          case 273 || 324:
            offsets = read(entry);
          case 279 || 325:
            lengths = read(entry);
        }
      }
      if (offsets == null || lengths?.length != offsets.length) return null;
      for (int i = 0; i < offsets.length; i++) {
        if (offsets[i] + lengths![i] > view.lengthInBytes) return false;
      }
      directory = long(directory + 2 + count * 12);
    }
    return true;
  } on RangeError {
    return false;
  }
}

/// Whether the reader can show [data]. It also shows a part of an image that
/// was cut off, so this is no replacement for [isWholeImage].
///
/// Does not work in another isolate.
Future<bool> canDecode(Uint8List data) async {
  if (data.isEmpty) return false;
  try {
    // Check one decoded frame without retaining a full-resolution raster.
    final codec = await ui.instantiateImageCodec(data,
        targetWidth: 1, targetHeight: 1, allowUpscaling: false);
    try {
      (await codec.getNextFrame()).image.dispose();
      return true;
    } finally {
      codec.dispose();
    }
  } catch (_) {
    return false;
  }
}

/// New downloads require a usable local decoder. A backup may have been
/// created on a different platform with a different set of codecs.
Future<bool> isUsableImage(Uint8List data) async =>
    await _structure(data) != false && await canDecode(data);

Future<bool?> _structure(Uint8List data) => data.length < 128 * 1024
    ? Future.value(isWholeImage(data))
    : Isolate.run<bool?>(() => isWholeImage(data));

enum BackupImage { valid, damaged, unsupported }

Future<BackupImage> inspectBackupImage(Uint8List data) async {
  if (data.isEmpty || await _structure(data) == false) return BackupImage.damaged;
  if (await canDecode(data)) return BackupImage.valid;

  // These are the formats the reader can always decode. A valid container
  // with a broken pixel stream must not pass as an unsupported codec.
  bool starts(List<int> bytes, [int offset = 0]) {
    if (offset + bytes.length > data.length) return false;
    for (int i = 0; i < bytes.length; i++) {
      if (data[offset + i] != bytes[i]) return false;
    }
    return true;
  }
  if (starts([0xff, 0xd8, 0xff]) ||
      starts([0x89, 0x50, 0x4e, 0x47]) ||
      starts('GIF8'.codeUnits) ||
      starts('RIFF'.codeUnits) && starts('WEBP'.codeUnits, 8) ||
      data.every((b) => b == 0)) {
    return BackupImage.damaged;
  }
  return BackupImage.unsupported;
}
