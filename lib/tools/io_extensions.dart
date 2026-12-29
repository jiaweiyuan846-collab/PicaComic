import 'dart:convert';
import 'dart:io';

import 'package:pica_comic/tools/extensions.dart';

extension FileSystemEntityExt on FileSystemEntity{
  String get name {
    var path = this.path;
    if(path.endsWith('/') || path.endsWith('\\')){
      path = path.substring(0, path.length-1);
    }

    int i = path.length - 1;

    while(i >= 0 && path[i] != '\\' && path[i] != '/'){
      i--;
    }

    return path.substring(i+1);
  }

  Future<void> deleteIgnoreError({bool recursive = false}) async{
    try{
      await delete(recursive: recursive);
    }catch(e){
      // ignore
    }
  }
}

extension FileExtension on File{
  /// Get file size information in MB
  double getMBSizeSync(){
    var bytes = lengthSync();
    return bytes/1024/1024;
  }

  String get extension => path.split('.').last;

  /// Replace the content at once. If the app ends, the previous content is left,
  /// and nobody ever sees a half-written file: not a backup that is made
  /// meanwhile, and not somebody who deletes the file right afterwards.
  ///
  /// Only for small files.
  void replaceSync(List<int> bytes) {
    final temp = File("$path.tmp");
    try {
      temp.writeAsBytesSync(bytes);
      temp.renameSync(path);
    } catch (_) {
      if (temp.existsSync()) temp.deleteSync();
      rethrow;
    }
  }

  void replaceWithStringSync(String data) => replaceSync(utf8.encode(data));

  /// A file that is removed while its folder is measured has no size.
  int get _sizeSync {
    try {
      return lengthSync();
    } on PathNotFoundException {
      return 0;
    }
  }
}

extension DirectoryExtension on Directory{
  /// Get directory size information in MB
  ///
  /// if directory is not exist, return 0;
  double getMBSizeSync(){
    if(!existsSync()) return 0;
    double total = 0;
    for(var f in listSync(recursive: true)){
      if(FileSystemEntity.typeSync(f.path)==FileSystemEntityType.file){
        total += File(f.path)._sizeSync/1024/1024;
      }
    }
    return total;
  }

  Future<int> get size async{
    if(!existsSync()) return 0;
    int total = 0;
    for(var f in listSync(recursive: true)){
      if(FileSystemEntity.typeSync(f.path)==FileSystemEntityType.file){
        total += File(f.path)._sizeSync;
      }
    }
    return total;
  }

  Directory renameX(String newName){
    newName = sanitizeFileName(newName);
    return renameSync(path.replaceLast(name, newName));
  }
}

bool isLibraryFolderName(String name) =>
    name.trim().replaceAll('.', '').isNotEmpty &&
    !RegExp(r'[/\\:\x00-\x1f]').hasMatch(name);

String sanitizeFileName(String fileName) {
  const maxLength = 255;
  final invalidChars = RegExp(r'[<>:"/\\|?*]');
  final sanitizedFileName = fileName.replaceAll(invalidChars, ' ');
  var trimmedFileName = sanitizedFileName.trim();
  if (trimmedFileName.replaceAll('.', '').isEmpty) {
    throw Exception('Invalid File Name: Empty length.');
  }
  while(true){
    final bytes = utf8.encode(trimmedFileName);
    if (bytes.length > maxLength) {
      trimmedFileName = trimmedFileName.substring(0, trimmedFileName.length-1);
    }else{
      break;
    }
  }
  return trimmedFileName;
}

String _cleanDirectoryName(String raw, {int maxBytes = 255}) {
  final invalidChars = RegExp(r'[<>:"/\\|?*\x00-\x1f]');
  var name = raw.replaceAll(invalidChars, ' ').trim();
  while (utf8.encode(name).length > maxBytes) {
    name = name.substring(0, name.length - 1);
  }
  name = name.replaceFirst(RegExp(r'[.\s]+$'), '').trim();
  return name.isEmpty ? 'comic' : name;
}

/// [name], or one like it that does not exist in any of [directories] and is
/// not in [used] (compared case-insensitively).
String findFreeName(List<String> directories, String name,
    {Set<String> used = const {}}) {
  final taken = {for (final item in used) item.toLowerCase()};
  bool isTaken(String candidate) =>
      taken.contains(candidate.toLowerCase()) ||
      directories.any((directory) =>
          FileSystemEntity.typeSync("$directory/$candidate") !=
          FileSystemEntityType.notFound);
  final base = _cleanDirectoryName(name);
  var result = base;
  for (int i = 1; isTaken(result); i++) {
    // In front, the end of a long name gets cut off.
    result = _cleanDirectoryName("($i)$base");
  }
  return result;
}

String findValidDirectoryName(String path, String directory) {
  final base = _cleanDirectoryName(directory);
  var name = base;
  var i = 1;
  while (FileSystemEntity.typeSync("$path/$name") !=
      FileSystemEntityType.notFound) {
    final suffix = "($i)";
    final prefix =
        _cleanDirectoryName(base, maxBytes: 255 - utf8.encode(suffix).length);
    name = "$prefix$suffix";
    i++;
  }
  return name;
}