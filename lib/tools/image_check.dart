import 'dart:io' show zlib;
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// Whether [data] is an image that was not cut off, or null if its structure
/// does not tell, then only [canDecode] can.
///
/// Reads the whole image, so rather call it in an isolate.
bool? isWholeImage(Uint8List data) => _inspect(data).whole;

// Only a complete container with identifiable image data can be preserved
// when its decoder is platform-dependent.
typedef _Layout = ({bool? whole, bool platformCodec});

_Layout _layout(bool? whole, {bool platformCodec = false}) =>
    (whole: whole, platformCodec: platformCodec);

_Layout _inspect(Uint8List data) {
  final view = ByteData.sublistView(data);
  bool at(int offset, List<int> bytes) {
    if (offset < 0 || offset + bytes.length > data.length) return false;
    for (int i = 0; i < bytes.length; i++) {
      if (data[offset + i] != bytes[i]) return false;
    }
    return true;
  }

  if (at(0, [0xff, 0xd8, 0xff])) return _layout(_isWholeJpeg(data, view));
  if (at(0, [0x89, 0x50, 0x4e, 0x47])) {
    if (!at(4, [13, 10, 26, 10])) return _layout(false);
    int offset = 8;
    var hasData = false;
    while (offset + 12 <= data.length) {
      final end = at(offset + 4, 'IEND'.codeUnits);
      final length = view.getUint32(offset);
      if (length > 0 && at(offset + 4, 'IDAT'.codeUnits)) hasData = true;
      offset += 12 + length;
      if (end) return _layout(hasData && offset <= data.length);
    }
    return _layout(false);
  }
  if (at(0, 'GIF8'.codeUnits)) return _layout(_isWholeGif(data));
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) {
    final size = view.getUint32(4, Endian.little);
    return _layout(size >= 12 && data.length >= 8 + size);
  }
  if (at(4, 'ftyp'.codeUnits)) {
    // AVIF and HEIC are ISO base media files. An ftyp box by itself
    // identifies neither an image nor a complete payload.
    var imageBrand = false, metadata = false, pixels = false;
    int offset = 0;
    while (offset + 8 <= data.length) {
      var size = view.getUint32(offset);
      if (size == 0) return _layout(null); // extends to an unknown end
      final header = size == 1 ? 16 : 8;
      if (offset + header > data.length) return _layout(false);
      if (size == 1) size = view.getUint64(offset + 8);
      if (size < header || size > data.length - offset) return _layout(false);
      final body = offset + header;
      if (offset == 0 && size >= header + 8 && size % 4 == 0) {
        for (var i = body; i < size; i += 4) {
          if (i == body + 4) continue; // minor version
          if (const {'avif', 'avis', 'heic', 'heix', 'hevc', 'hevx'}
              .contains(String.fromCharCodes(data, i, i + 4))) {
            imageBrand = true;
            break;
          }
        }
      } else if (at(offset + 4, 'meta'.codeUnits)) {
        // A full meta box identifies the primary image and its storage.
        final end = offset + size;
        var child = body + 4;
        final required = {'pitm', 'iinf', 'iloc', 'iprp'};
        while (child + 8 <= end) {
          final length = view.getUint32(child);
          if (length < 8 || length > end - child) break;
          if (length > 12) {
            required.remove(String.fromCharCodes(data, child + 4, child + 8));
          }
          child += length;
        }
        metadata = child == end && required.isEmpty;
      } else if (at(offset + 4, 'mdat'.codeUnits)) {
        pixels = size > header + 4;
      }
      offset += size;
    }
    return _layout(offset == data.length,
        platformCodec: imageBrand && metadata && pixels);
  }
  if (at(0, 'BM'.codeUnits) && data.length > 14) {
    final size = view.getUint32(2, Endian.little);
    return _layout(size <= 14 ? null : data.length >= size);
  }
  if (at(0, [0x49, 0x49, 0x2a, 0]) || at(0, [0x4d, 0x4d, 0, 0x2a])) {
    return _isWholeTiff(view);
  }
  return _layout(null);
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

// Consume inflated strips without retaining a full raster in memory.
class _TiffStrip implements Sink<List<int>> {
  bool hasPixels = false;

  @override
  void add(List<int> bytes) {
    if (bytes.isNotEmpty) hasPixels = true;
  }

  @override
  void close() {}
}

/// Whether the image data that a TIFF refers to is there.
_Layout _isWholeTiff(ByteData view) {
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
    if (directory == 0) return _layout(null);
    var dimensions = true;
    final visited = <int>{};
    while (directory != 0) {
      if (directory < 8 || !visited.add(directory)) return _layout(false);
      List<int>? offsets, lengths;
      int width = 0, height = 0, compression = 1;
      final count = short(directory);
      for (int i = 0; i < count; i++) {
        final entry = directory + 2 + i * 12;
        switch (short(entry)) {
          case 256:
            if (long(entry + 4) == 1) width = read(entry)?.single ?? 0;
          case 257:
            if (long(entry + 4) == 1) height = read(entry)?.single ?? 0;
          case 259:
            if (long(entry + 4) == 1) compression = read(entry)?.single ?? 1;
          case 273 || 324:
            offsets = read(entry);
          case 279 || 325:
            lengths = read(entry);
        }
      }
      dimensions = dimensions && width > 0 && height > 0;
      if (offsets == null || lengths == null || offsets.length != lengths.length) {
        return _layout(null);
      }
      if (offsets.isEmpty) return _layout(false);
      for (int i = 0; i < offsets.length; i++) {
        if (offsets[i] < 8 || lengths[i] == 0 ||
            offsets[i] + lengths[i] > view.lengthInBytes) {
          return _layout(false);
        }
        // Both TIFF Deflate tags use a separate zlib stream per strip/tile.
        if (compression == 8 || compression == 32946) {
          final strip = _TiffStrip();
          zlib.decoder.startChunkedConversion(strip)
            ..add(Uint8List.sublistView(view, offsets[i], offsets[i] + lengths[i]))
            ..close();
          if (!strip.hasPixels) return _layout(false);
        }
      }
      directory = long(directory + 2 + count * 12);
    }
    return _layout(true, platformCodec: dimensions);
  } on FormatException {
    return _layout(false);
  } on RangeError {
    return _layout(false);
  }
}

/// Whether the reader can show [data]. It also shows a part of an image that
/// was cut off, so this is no replacement for [isWholeImage].
///
/// Does not work in another isolate.
Future<bool> canDecode(Uint8List data) async =>
    await _decode(data) == BackupImage.valid;

Future<BackupImage> _decode(Uint8List data, {bool platformCodec = false}) async {
  if (data.isEmpty) return BackupImage.damaged;
  final ui.Codec codec;
  try {
    // Check one decoded frame without retaining a full-resolution raster.
    codec = await ui.instantiateImageCodec(data,
        targetWidth: 1, targetHeight: 1, allowUpscaling: false);
  } catch (_) {
    return platformCodec ? BackupImage.unsupported : BackupImage.damaged;
  }
  try {
    (await codec.getNextFrame()).image.dispose();
    return BackupImage.valid;
  } catch (_) {
    // There is a local codec for this container, but the pixels are bad.
    return BackupImage.damaged;
  } finally {
    codec.dispose();
  }
}

/// New downloads require a usable local decoder. A backup may have been
/// created on a different platform with a different set of codecs.
Future<bool> isUsableImage(Uint8List data) async =>
    (await _structure(data)).whole != false && await canDecode(data);

Future<_Layout> _structure(Uint8List data) => data.length < 128 * 1024
    ? Future.value(_inspect(data))
    : Isolate.run(() => _inspect(data));

enum BackupImage { valid, damaged, unsupported }

Future<BackupImage> inspectBackupImage(Uint8List data) async {
  final layout = await _structure(data);
  if (layout.whole == false) return BackupImage.damaged;
  return _decode(data,
      platformCodec: layout.whole == true && layout.platformCodec);
}
