import 'dart:io';

import 'package:pica_comic/tools/io_extensions.dart';

/// Older versions saved some types without an extension.
final _pageName = RegExp(
    r'^(0|[1-9]\d*)(\.(jpg|jpeg|jpe|jfif|png|apng|webp|gif|bmp|avif|heic|heif|'
    r'jxl|tif|tiff)?)?$',
    caseSensitive: false);

final _imageName = RegExp(
    r'\.(jpg|jpeg|jpe|jfif|png|apng|webp|gif|bmp|avif|heic|heif|jxl|tif|tiff)$',
    caseSensitive: false);

/// The number of the page that is saved as [fileName], or null if it is
/// something else, like a cover, an unfinished file or one of the user.
int? pageNumber(String fileName) {
  final match = _pageName.firstMatch(fileName);
  return match == null ? null : int.tryParse(match[1]!);
}

bool isImageName(String fileName) => _imageName.hasMatch(fileName);

/// The pages in [directory] by their number, the same for downloading,
/// counting and reading.
///
/// A page that was downloaded again can have another type. Until the old file
/// is removed there are two, then the newer one is used.
Map<int, File> pageFiles(Directory directory) =>
    selectPages(directory.listSync(followLinks: false).whereType<File>());

Map<int, File> selectPages(Iterable<File> files) {
  final pages = <int, File>{};
  for (final file in files) {
    final number = pageNumber(file.name);
    if (number == null) continue;
    final other = pages[number];
    if (other == null || _isNewer(file, other)) pages[number] = file;
  }
  return pages;
}

bool _isNewer(File file, File other) {
  final a = file.statSync(), b = other.statSync();
  if ((a.size == 0) != (b.size == 0)) return b.size == 0;
  final age = a.modified.compareTo(b.modified);
  return age == 0 ? file.path.compareTo(other.path) > 0 : age > 0;
}
