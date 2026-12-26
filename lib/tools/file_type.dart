import 'dart:typed_data';

import 'package:mime/mime.dart';

class FileType {
  final String ext;
  final String mime;

  const FileType(this.ext, this.mime);
}

FileType detectFileType(List<int> data) {
  var mime = lookupMimeType('no-file', headerBytes: data);
  if (mime == null && data.length > 12) {
    // not known to the package
    if (data[0] == 0x42 &&
        data[1] == 0x4d &&
        data.getRange(6, 10).every((e) => e == 0)) {
      return const FileType('.bmp', 'image/bmp');
    }
    var brand = String.fromCharCodes(data, 4, 12);
    if (brand == 'ftypavif' || brand == 'ftypavis') {
      return const FileType('.avif', 'image/avif');
    }
  }
  var ext = mime == null ? '' : extensionFromMime(mime);
  if(ext == 'jpe') {
    ext = 'jpg';
  }
  return FileType(".$ext", mime ?? 'application/octet-stream');
}