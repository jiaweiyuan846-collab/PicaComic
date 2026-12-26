import 'dart:typed_data';

/// Whether [data] is an image that was not cut off, or null if it is not a
/// known image format. Only looks at the structure, does not decode anything.
bool? isWholeImage(Uint8List data) {
  final view = ByteData.sublistView(data);
  bool at(int offset, List<int> bytes) {
    if (offset < 0 || offset + bytes.length > data.length) return false;
    for (int i = 0; i < bytes.length; i++) {
      if (data[offset + i] != bytes[i]) return false;
    }
    return true;
  }

  // Some files have padding or metadata after the end of the image.
  bool endsWith(List<int> bytes) {
    for (int i = data.length - bytes.length;
        i >= 0 && i >= data.length - 4096;
        i--) {
      if (at(i, bytes)) return true;
    }
    return false;
  }

  if (at(0, [0xff, 0xd8, 0xff])) return endsWith([0xff, 0xd9]);
  if (at(0, [0x89, 0x50, 0x4e, 0x47])) {
    return endsWith([0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]);
  }
  if (at(0, 'GIF8'.codeUnits)) {
    int last = data.length - 1;
    while (data[last] == 0) {
      last--;
    }
    return last > 13 && data[last] == 0x3b;
  }
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) {
    return data.length >= 8 + view.getUint32(4, Endian.little);
  }
  if (at(4, 'ftyp'.codeUnits)) {
    // avif and heic, a list of boxes that start with their size
    int offset = 0;
    while (offset + 8 <= data.length) {
      final size = view.getUint32(offset);
      if (size == 0) return true;
      if (size < 8) return false;
      offset += size;
    }
    return offset == data.length;
  }
  if (at(0, 'BM'.codeUnits) && data.length > 14) {
    return data.length >= view.getUint32(2, Endian.little);
  }
  if (at(0, [0x49, 0x49, 0x2a, 0]) || at(0, [0x4d, 0x4d, 0, 0x2a])) {
    return data.length > 8;
  }
  return null;
}
