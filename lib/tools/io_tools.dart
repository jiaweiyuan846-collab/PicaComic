import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/comic_page.dart' show ComicPageLogic;
import 'package:pica_comic/pages/reader/comic_reading_page.dart'
    show ComicReadingPageLogic;
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/tools/zip_check.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zip_flutter/zip_flutter.dart';

import '../foundation/app.dart';

/// Size in MB. Runs in an isolate, a comic may have thousands of files.
Future<double> getFolderSize(Directory directory) {
  var path = directory.path;
  return Isolate.run(() => Directory(path).getMBSizeSync());
}

Future<bool> exportComic(String id, String name,
    [List<String>? epNames]) async {
  try {
    name = sanitizeFileName(name);
    var data = ExportComicData(
      id,
      downloadManager.path!,
      name,
      epNames,
      downloadManager.getDirectory(id),
    );
    var res = await compute(runningExportComic, data);
    if (!res) {
      return false;
    }

    if (App.isMobile) {
      var params =
          SaveFileDialogParams(sourceFilePath: '${data.path}$pathSep$name.zip');
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: '$name.zip');

      if (result != null) {
        const String mimeType = 'application/zip';
        final XFile textFile =
            XFile('${data.path}$pathSep$name.zip', mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }

    await File('${data.path}$pathSep$name.zip').delete();
    return true;
  } catch (e) {
    return false;
  }
}

Future<bool> exportComics(List<DownloadedItem> comics) async {
  try {
    var exportDatas = <ExportComicData>[];
    for (var comic in comics) {
      var id = comic.id;
      var name = sanitizeFileName(comic.name);
      var path = downloadManager.path;
      var epNames = comic.eps;
      exportDatas.add(ExportComicData(
        id,
        path!,
        name,
        epNames,
        downloadManager.getDirectory(id),
      ));
    }
    if (!await Isolate.run(() => runningExportComics(exportDatas))) {
      return false;
    }
    if (App.isMobile) {
      var params = SaveFileDialogParams(
          sourceFilePath: '${downloadManager.path}/comics.zip');
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: 'comics.zip');

      if (result != null) {
        const String mimeType = 'application/zip';
        final XFile textFile =
            XFile('${downloadManager.path}/comics.zip', mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }
    var file = File('${downloadManager.path}/comics.zip');
    if (file.existsSync()) {
      await file.delete();
    }
    return true;
  } catch (e) {
    return false;
  }
}

Future<bool> exportPdf(String pdfPath) async {
  try {
    if (App.isMobile) {
      var params = SaveFileDialogParams(sourceFilePath: pdfPath);
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result = await getSaveLocation(
        suggestedName: File(pdfPath).name,
        acceptedTypeGroups: [const XTypeGroup(label: 'pdf', extensions: ['pdf'])],
      );

      if (result != null) {
        const String mimeType = 'application/pdf';
        final XFile textFile = XFile(pdfPath, mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }
    if (File(pdfPath).existsSync()) {
      await File(pdfPath).delete();
    }
    return true;
  } catch (e) {
    return false;
  }
}

class ExportComicData {
  String id;
  String path;
  String name;
  String directory;
  List<String>? epNames;

  ExportComicData(this.id, this.path, this.name, this.epNames, this.directory);
}

Future<bool> runningExportComic(ExportComicData data) async =>
    _zipComics([data], '${data.path}/${data.name}.zip');

Future<bool> runningExportComics(List<ExportComicData> datas) async =>
    _zipComics(datas, "${datas.first.path}/comics.zip");

/// What a download writes before it has a complete file, see [DownloadingItem],
/// [EhDownloadingItem] and [DownloadManager].
bool _isUnfinished(FileSystemEntity entry) => entry is Directory
    ? entry.name == '.archive' ||
        entry.name == '.pica-hd-work' ||
        entry.name.startsWith('.pica-del-')
    : RegExp(r'^(\.\d+-\d+\.part|cover\.jpg\.tmp|newDownload\.json\.tmp|'
            r'temp\.zip(\.part|\.download|\.download\.tmp)?)$')
        .hasMatch(entry.name);

bool _zipComics(List<ExportComicData> comics, String fileName) {
  try {
    final zipFile = ZipFile.open(fileName);
    try {
      for (final comic in comics) {
        final folder = sanitizeFileName(comic.name);
        void add(Directory directory, String name) {
          for (final entry in directory.listSync()) {
            // More chapters of it may be downloading right now.
            if (_isUnfinished(entry)) continue;
            if (entry is Directory) {
              final index = int.parse(entry.name) - 1;
              final title = comic.epNames?.elementAtOrNull(index) ??
                  "Chapter ${index + 1}";
              add(entry, "$folder/${sanitizeFileName(title)}");
            } else {
              zipFile.addFile("$name/${entry.name}", entry.path);
            }
          }
        }

        add(Directory("${comic.path}/${comic.directory}"), folder);
      }
    } finally {
      zipFile.close();
    }
    return true;
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    final file = File(fileName);
    if (file.existsSync()) file.deleteSync();
    return false;
  }
}

Future<void> eraseCache() async {
  return CacheManager().clear();
}

/// Removing the originals failed and they could not be restored either.
/// The verified copy is complete.
class OriginalsLostException implements Exception {}

/// Copying failed, and some of the new [files] may be used by something else.
class CopyLeftovers implements Exception {
  final String reason;
  final List<String> files;

  const CopyLeftovers(this.reason, this.files);

  @override
  String toString() => reason;
}

/// Returns false if [from] does not exist. Never replaces anything.
bool moveItem(String from, String to) {
  final type = FileSystemEntity.typeSync(from, followLinks: false);
  if (type == FileSystemEntityType.notFound) return false;
  if (_exists(File(to))) throw FileSystemException('目标已有同名文件或目录', to);
  type == FileSystemEntityType.directory
      ? Directory(from).renameSync(to)
      : File(from).renameSync(to);
  return true;
}

bool _exists(FileSystemEntity entity) =>
    FileSystemEntity.typeSync(entity.path, followLinks: false) !=
    FileSystemEntityType.notFound;

bool _sameContent(File a, File b) {
  if (!_exists(a) || !_exists(b) || a.lengthSync() != b.lengthSync()) {
    return false;
  }
  final first = a.openSync();
  try {
    final second = b.openSync();
    try {
      final x = Uint8List(1 << 20), y = Uint8List(1 << 20);
      while (true) {
        final n = first.readIntoSync(x);
        if (second.readIntoSync(y) != n) return false;
        if (n == 0) return true;
        for (int i = 0; i < n; i++) {
          if (x[i] != y[i]) return false;
        }
      }
    } finally {
      second.closeSync();
    }
  } finally {
    first.closeSync();
  }
}

Digest _digest(File file) {
  late final Digest result;
  final sink = sha256.startChunkedConversion(
      ChunkedConversionSink.withCallback((digests) => result = digests.single));
  final input = file.openSync();
  try {
    while (true) {
      final data = input.readSync(1 << 20);
      if (data.isEmpty) break;
      sink.add(data);
    }
  } finally {
    input.closeSync();
  }
  sink.close();
  return result;
}

Future<bool> sameContent(File a, File b) =>
    Isolate.run(() => _sameContent(a, b));

/// Keeps a list of what was copied. Neither cleanup nor rollback touches
/// anything else, or a file that is no longer the same on both sides.
class DirectoryCopy {
  final _entries = <(FileSystemEntity, FileSystemEntity)>[];

  /// What was written for originals that the app may change at any time, by
  /// their path.
  final _written = <String, Digest>{};

  /// Undo the copy. Files that are neither like their originals nor like what
  /// was written may have been changed by something else. They are kept and
  /// returned.
  Future<List<String>> discard() => Isolate.run(() => _discard());

  List<String> _discard() {
    final kept = <String>[];
    for (final (original, copy) in _entries.reversed) {
      if (!_exists(copy)) continue;
      try {
        if (copy is! File ||
            _sameContent(original as File, copy) ||
            _written[original.path] == _digest(copy)) {
          copy.deleteSync(); // Fails for directories that are not empty.
        } else {
          kept.add(copy.path);
        }
      } catch (_) {
        if (copy is File) kept.add(copy.path);
      }
    }
    return kept;
  }

  /// Move everything from [temp] to [to] without replacing anything there.
  void _commit(Directory temp, Directory to) {
    for (int i = 0; i < _entries.length; i++) {
      final (original, copy) = _entries[i];
      final path = '${to.path}/${copy.path.substring(temp.path.length + 1)}';
      if (original.parent.path == _entries.first.$1.parent.path) {
        if (!moveItem(copy.path, path)) {
          throw FileSystemException('副本在转移时消失了', copy.path);
        }
      }
      // The content of a directory follows it, and was moved together with it.
      _entries[i] = (original, copy is File ? File(path) : Directory(path));
    }
  }

  /// Delete the originals, comparing each one with its copy right before.
  /// When anything is different all originals are put back.
  ///
  /// [indexes] are files in the top directory that the app may already have
  /// changed in the copy. They are removed last, and kept if they differ.
  Future<void> removeOriginals([Set<String> indexes = const {}]) =>
      Isolate.run(() => _removeOriginals(indexes));

  void _removeOriginals(Set<String> indexes) {
    final removed = <(FileSystemEntity, FileSystemEntity)>[];
    final top = _entries.isEmpty ? '' : _entries.first.$1.parent.path;
    try {
      for (final pair in _entries.reversed) {
        final (original, copy) = pair;
        if (original is File) {
          if (indexes.contains(original.name) && original.parent.path == top) {
            continue;
          }
          if (!_sameContent(original, copy as File)) {
            throw FileSystemException('原文件或副本在转移时发生了变化', original.path);
          }
        }
        original.deleteSync(); // Never recursively delete unverified children.
        removed.add(pair);
      }
      for (final (original, copy) in _entries) {
        if (original is File && copy is File && _sameContent(original, copy)) {
          original.deleteSync();
          removed.add((original, copy));
        }
      }
    } catch (_) {
      // Restore removed parents before their children.
      try {
        for (final (original, copy) in removed.reversed) {
          if (_exists(original)) continue; // created again by something else
          if (copy is File) {
            copy.copySync(original.path);
            if (!_sameContent(original as File, copy)) {
              throw OriginalsLostException();
            }
          } else {
            Directory(original.path).createSync();
          }
        }
      } catch (_) {
        throw OriginalsLostException();
      }
      rethrow;
    }
  }
}

String _resolve(String path) {
  final directory = Directory(path);
  return directory.existsSync()
      ? directory.resolveSymbolicLinksSync()
      : directory.absolute.path;
}

bool _isSame(String a, String b) =>
    Directory(a).existsSync() &&
    Directory(b).existsSync() &&
    FileSystemEntity.identicalSync(_resolve(a), _resolve(b));

bool _containsDirectory(String parent, String child) {
  for (var d = Directory(_resolve(child)); ; d = d.parent) {
    if (_isSame(parent, d.path)) return true;
    if (d.parent.path == d.path) return false;
  }
}

/// Whether a library in [path] contains the working files of the app.
bool containsAppData(String path) =>
    [App.dataPath, App.cachePath].any((dir) =>
        _containsDirectory(path, dir));

/// Whether [path] shares files with the app. Only the default download
/// directory is reserved for the library.
bool overlapsAppData(String path) {
  if (_isSame(path, '${App.dataPath}/download')) return false;
  return containsAppData(path) ||
      [App.dataPath, App.cachePath].any((dir) =>
          _containsDirectory(dir, path));
}

/// [indexes] are files in the top directory that the app may change meanwhile.
/// What only exists while they are written is not copied.
///
/// [onCopied] is called in the isolate when everything is in the temporary
/// directory, before it is compared.
Future<DirectoryCopy> copyDirectory(Directory source, Directory destination,
    {Set<String> indexes = const {},
    void Function(Directory temp)? onCopied}) {
  return Isolate.run(() {
    final from = Directory(source.resolveSymbolicLinksSync());
    final to = Directory(destination.resolveSymbolicLinksSync());
    if (_containsDirectory(from.path, to.path) ||
        _containsDirectory(to.path, from.path)) {
      throw const FileSystemException('下载目录不能相同或互相包含');
    }
    for (final item in from.listSync(followLinks: false)) {
      if (_exists(File('${to.path}/${item.name}'))) {
        throw FileSystemException('目标已有同名文件或目录', '${to.path}/${item.name}');
      }
    }
    final copy = DirectoryCopy();
    // Not needed: every open database has undone what was not finished before.
    final unfinished = {
      for (final name in indexes) ...['$name-journal', '$name.tmp']
    };
    // Only this copy uses it, so nothing else is mixed with unfinished files.
    final temp = to.createTempSync('.pica-move-');
    void walk(Directory dir, Directory dest) {
      for (final item in dir.listSync(followLinks: false)) {
        if (dir == from && item is File && unfinished.contains(item.name)) {
          continue;
        }
        final next = '${dest.path}/${item.name}';
        if (item is Directory) {
          final child = Directory(next)..createSync();
          copy._entries.add((item, child));
          walk(item, child);
        } else if (item is File) {
          try {
            item.copySync(next);
          } catch (_) {
            // Not finished, some systems leave a part of the file.
            if (_exists(File(next))) File(next).deleteSync();
            rethrow;
          }
          copy._entries.add((item, File(next)));
          if (dir == from && indexes.contains(item.name)) {
            copy._written[item.path] = _digest(File(next));
          }
        } else {
          throw FileSystemException('不能转移链接', item.path);
        }
      }
    }

    void removeTemp() {
      try {
        temp.deleteSync();
      } catch (_) {
        // There is something in it that is kept.
      }
    }

    try {
      walk(from, temp);
      onCopied?.call(temp);
      for (final (original, target) in copy._entries) {
        if (original is File && !_sameContent(original, target as File)) {
          // Only the app itself changes an index.
          throw FileSystemException(
              copy._written.containsKey(original.path)
                  ? '请在下载任务完成后进行操作'
                  : '复制校验失败',
              original.path);
        }
      }
      copy._commit(temp, to);
      removeTemp();
      return copy;
    } catch (e) {
      final kept = copy._discard();
      removeTemp();
      if (kept.isEmpty) rethrow;
      throw CopyLeftovers(
          e is FileSystemException ? e.osError?.message ?? e.message : '$e',
          kept);
    }
  });
}

///检查下载目录是否可用, 不可用则重置
Future<void> checkDownloadPath() async {
  var path = appdata.settings[22];
  if (path != "") {
    var directory = Directory(path);
    if (!directory.existsSync()) {
      appdata.settings[22] = "";
      appdata.updateSettings();
    }
  }
}

/// Pack [staging], and the pages in [library] if there is one. The app goes on
/// while this runs in another isolate, so only what nobody changes is read
/// directly: the comics in the folders [finished]. It fails if one of these is
/// removed meanwhile. The files [own] belong to this export and are left out.
String? _exportData(String staging, String? library, Set<String> finished,
    String outPath, List<String> own) {
  final encode = ZipFile.open(outPath);
  final packed = <String>{};
  try {
    final prepared = Directory(staging);
    for (final entry in prepared.listSync(recursive: true).whereType<File>()) {
      encode.addFile(
          entry.path.substring(staging.length + 1).replaceAll('\\', '/'),
          entry.path);
    }
    if (library == null) return null;

    final copy = File('$staging/copy');
    bool isOwn(FileSystemEntity entry) => own.any((path) =>
        entry.name.toLowerCase() == File(path).name.toLowerCase() &&
        File(path).existsSync() &&
        FileSystemEntity.identicalSync(entry.path, path));
    void add(Directory directory, String name, bool stable) {
      final List<FileSystemEntity> entries;
      try {
        entries = directory.listSync();
      } on FileSystemException {
        // A canceled download is removed.
        if (stable || directory.existsSync()) rethrow;
        return;
      }
      packed.add(name.substring('download/'.length));
      for (final entry in entries) {
        if (_isUnfinished(entry) || isOwn(entry)) continue;
        final nameInZip = '$name/${entry.name}';
        if (entry is Directory) {
          add(entry, nameInZip, stable);
        } else if (stable) {
          encode.addFile(nameInZip, entry.path);
        } else {
          // An entry that was started can not be left out any more.
          try {
            File(entry.path).copySync(copy.path);
          } on FileSystemException {
            if (entry.existsSync()) rethrow;
            continue;
          }
          encode.addFile(nameInZip, copy.path);
        }
      }
    }

    for (final entry in Directory(library).listSync()) {
      if (_isUnfinished(entry) || isOwn(entry)) continue;
      // Already there, as they were when the export was started.
      if (entry.name.startsWith('download.db') ||
          entry.name == 'newDownload.json') {
        continue;
      }
      if (entry is Directory) {
        add(entry, 'download/${entry.name}', finished.contains(entry.name));
      } else {
        encode.addFile('download/${entry.name}', entry.path);
      }
    }
    for (final folder in finished.difference(packed)) {
      // Otherwise it is only written differently in the index.
      if (!Directory('$library/$folder').existsSync()) {
        return 'A comic was removed during the export: $folder';
      }
    }
    return null;
  } catch (e) {
    return e.toString();
  } finally {
    encode.close();
  }
}

int _runningExports = 0;

/// Copy everything that the app may change at any time. Without a gap, so that
/// it fits together and no file is written meanwhile.
/// Returns the folders of the finished comics.
Set<String> _prepareExport(
    Directory staging, String appdataString, bool includeDownload) {
  final path = App.dataPath;
  File('${staging.path}/appdata').writeAsStringSync(appdataString);
  for (final name in ['local_favorite.db', 'history.db', 'cookies.db']) {
    final file = File('$path/$name');
    final copy = '${staging.path}/$name';
    file.existsSync() ? file.copySync(copy) : File(copy).createSync();
  }
  final sources = Directory('$path/comic_source');
  if (sources.existsSync()) {
    final copy = Directory('${staging.path}/comic_source')..createSync();
    for (final file in sources.listSync().whereType<File>()) {
      if (file.name.endsWith('.tmp')) continue;
      file.copySync('${copy.path}/${file.name}');
    }
  }
  if (!includeDownload) return const {};
  final library = Directory('${staging.path}/download')..createSync();
  return DownloadManager().copyIndex(library);
}

Future<void> _overwrite(File target, String source) async {
  final output = await target.open(mode: FileMode.write);
  try {
    await for (final data in File(source).openRead()) {
      await output.writeFrom(data);
    }
    await output.flush();
  } finally {
    await output.close();
  }
  if (!await _hasContent(target, source)) {
    throw FileSystemException('写入的内容不完整', target.path);
  }
}

Future<bool> _hasContent(File file, String source) {
  final path = file.path;
  return Isolate.run(() => _sameContent(File(path), File(source)));
}

/// Write [source] to [target], whose folder can not be written. The previous
/// content is put back after a failure. It is copied to [old] for that.
Future<void> _writeInPlace(String source, File target, String old) async {
  final existed = target.existsSync();
  if (existed) await target.copy(old);
  try {
    await _overwrite(target, source);
  } catch (_) {
    if (!existed) {
      await target.deleteIgnoreError();
      rethrow;
    }
    try {
      if (!await _hasContent(target, old)) await _overwrite(target, old);
    } catch (_) {
      final name = findFreeName([App.dataPath], '${target.name}.bak');
      final kept = '${App.dataPath}/$name';
      // Moving needs no space on the disk. The cache is on the same as [old].
      for (final save in [
        () => File(old).rename(kept),
        () => File(old).copy(kept),
        () => File(old).rename('${App.cachePath}/$name'),
      ]) {
        try {
          throw _OldBackupMoved((await save()).path);
        } on FileSystemException {
          await File(kept).deleteIgnoreError(); // a part of the copy
        }
      }
      throw _OldBackupMoved(old);
    }
    rethrow;
  }
}

/// Writing a backup failed, and the previous one is only left at [path].
class _OldBackupMoved implements Exception {
  final String path;

  const _OldBackupMoved(this.path);

  @override
  String toString() => "${"原来的备份已保存到".tl}: $path";
}

/// A file that already exists is only replaced by a complete one.
Future<String> exportDataToFile(bool includeDownload, String outPath,
    {int? version, Map<String, String>? merged}) async {
  final parent = Directory('${App.cachePath}/export_staging');
  if (_runningExports++ == 0 && parent.existsSync()) {
    try {
      parent.deleteSync(recursive: true); // after a crash
    } on FileSystemException {
      // It does not disturb, every export has its own folder.
    }
  }
  Directory? staging;
  final part = File('$outPath.part');
  var inPlace = false;
  try {
    parent.createSync(recursive: true);
    staging = parent.createTempSync();
    try {
      part.createSync();
    } on FileSystemException {
      // The user only gave access to the chosen file, not to its folder.
      inPlace = true;
    }
    final snapshot = appdata.toJson();
    if (version != null) {
      snapshot["settings"] = List.of(appdata.settings)..[46] = '$version';
    }
    // The cloud backups whose data is already part of this one.
    if (merged != null) snapshot["merged"] = merged;
    final library = includeDownload ? DownloadManager().path : null;
    final data = Directory('${staging.path}/data')..createSync();
    final finished =
        _prepareExport(data, jsonEncode(snapshot), library != null);
    final from = data.path;
    final to = inPlace ? '${staging.path}/complete' : part.path;
    final own = [part.path, outPath];
    final error = await Isolate.run(() {
      final error = _exportData(from, library, finished, to, own);
      // A full disk is not reported when the zip is closed.
      if (error == null) zipEntries(to);
      return error;
    });
    if (error != null) {
      throw Exception(error);
    }
    if (inPlace) {
      await _writeInPlace(to, File(outPath), '${staging.path}/old');
    } else {
      await part.rename(outPath);
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    if (!inPlace) await part.deleteIgnoreError();
    // Nothing else is left of the previous backup.
    if (e is _OldBackupMoved && e.path == '${staging?.path}/old') staging = null;
    rethrow;
  } finally {
    await staging?.deleteIgnoreError(recursive: true);
    _runningExports--;
  }
  return outPath;
}

/// What the user should know about the last failed [runExportData].
String? exportMessage;

/// Whether it was saved, or null if the user canceled that.
Future<bool?> runExportData(bool includeDownload) async {
  exportMessage = null;
  try {
    var outPath = '${App.cachePath}/userdata.picadata';
    if (App.isDesktop) {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: 'userData.picadata');
      if (result == null) return null;
      outPath = result.path;
    }
    await exportDataToFile(includeDownload, outPath);

    if (App.isMobile) {
      try {
        var params = SaveFileDialogParams(sourceFilePath: outPath);
        if (await FlutterFileDialog.saveFile(params: params) == null) {
          return null;
        }
      } finally {
        await File(outPath).deleteIgnoreError();
      }
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    if (e is _OldBackupMoved) exportMessage = "$e";
    return false;
  }
  return true;
}

/// Why the last [importData] failed, or what it had to leave out.
String? importMessage;

/// Import a file that the user picks, or [filePath].
///
/// Without [filePath] everything including the downloads is replaced.
/// [restore] applies the settings even if they are not newer.
/// [onIncomplete] see [importBackup].
Future<bool> importData(
    [String? filePath,
    bool restore = false,
    Future<bool> Function(List<String> names)? onIncomplete]) async {
  importMessage = null;
  final notices = <String>{};
  final manual = filePath == null;
  if (filePath == null) {
    if (App.isMobile) {
      var params = const OpenFileDialogParams();
      filePath = await FlutterFileDialog.pickFile(params: params);
    } else {
      const XTypeGroup typeGroup = XTypeGroup(
        label: 'data',
      );
      final XFile? file =
          await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);
      filePath = file?.path;
    }
    if (filePath == null) {
      LogManager.addLog(LogLevel.error, "importData", "filePath is null");
      return false;
    }
  }
  final file = filePath;
  try {
    if (manual) {
      await Webdav.exclusive(
          () => importBackup(file,
              manual: true,
              onIncomplete: onIncomplete,
              onNotice: notices.add));
    } else {
      await importBackup(file, restore: restore, onNotice: notices.add);
    }
    if (notices.isNotEmpty) importMessage = notices.join("\n");
    return true;
  } catch (e, s) {
    Log.error("importData", "$e\n$s");
    importMessage = switch (e) {
      UnusableLibrary() => "${e.message}\n${"当前的数据未改动".tl}",
      FormatException() => "文件已损坏, 当前的数据未改动".tl,
      StateError() => e.message,
      _ => null,
    };
    return false;
  }
}

/// Merge a backup and return its app data.
///
/// The backup is unpacked and checked first. If it is damaged, a
/// [FormatException] is thrown and nothing was changed. The version of the
/// backup is only saved after everything else, so an interrupted import is
/// repeated. Never starts an upload.
///
/// * [restore]: apply the settings even if they are not newer, and bring back
///   the favorites that were deleted on this device.
/// * [keepSettings]: only merge favorites, history and tags.
/// * [manual]: replace all settings and, if there are any, the downloads.
///   Throws an [UnusableLibrary] if those are not complete.
/// * [again]: a version without the clocks merged it before. Change nothing if
///   it has none, that would only bring back what was deleted since.
/// * [onIncomplete]: gets the names of the comics that are not complete, and
///   returns whether to import everything else. Those that this device already
///   has are kept. Without it nothing is imported.
/// * [onNotice]: gets what the user should know about a successful import.
Future<Map<String, dynamic>> importBackup(String file,
    {bool restore = false,
    bool keepSettings = false,
    bool manual = false,
    bool again = false,
    Future<bool> Function(List<String> names)? onIncomplete,
    void Function(String)? onNotice}) async {
  final path = App.dataPath;
  // Only used here. The library is never allowed inside the data directory.
  final parent = Directory('$path/import_staging');
  final current = DownloadManager().path;
  if (current != null && !overlapsAppData(current)) {
    await parent.deleteIgnoreError(recursive: true); // after a crash
  }
  parent.createSync(recursive: true);
  final staging = parent.createTempSync().path;
  Future<void> Function()? undoAppdata;
  Future<void> Function(bool success)? finishLibrary;
  void Function()? undoCookies;
  void Function()? undoSources;
  try {
    // Read everything before changing anything.
    final Map<String, dynamic> json;
    final int version;
    final List<List<Object?>> history;
    final Map<String, int> clock;
    final Map<FavoriteKey, (int, bool)> favoriteClock;
    final List<ImageFavorite> images;
    final List<FavoriteItemWithFolderInfo> favorites;
    var library = Directory('$staging/download');
    final cookies = File('$staging/cookies.db');
    var unreadable = 0;
    final bool older;
    try {
      await Isolate.run(() => extractZip(file, staging));
      for (final item in Directory(staging).listSync()) {
        if (item is Directory &&
            item.name != "comic_source" &&
            item.name != "download" &&
            !library.existsSync()) {
          item.renameSync(library.path);
        }
      }
      json = jsonDecode(File('$staging/appdata').readAsStringSync());
      List<String>.from(json["firstUse"]);
      version = int.parse(
          List<String>.from(json["settings"]).elementAtOrNull(46) ?? "1");
      final historyFile = File('$staging/history.db');
      final (rows, favoriteImages, ticks, skipped) =
          HistoryManager.readBackup(historyFile);
      clock = ticks;
      favoriteClock = FavoriteClock.readBackup(historyFile);
      unreadable = skipped;
      history = rows;
      for (final h in json.remove("history") as List? ?? []) {
        try {
          history.add(HistoryManager.toRow(History.fromMap(h)));
        } catch (_) {
          unreadable++;
        }
      }
      images = favoriteImages;
      final old = File('$staging/localFavorite');
      favorites = LocalFavoritesManager.readBackup(
          old.existsSync() ? old : File('$staging/local_favorite.db'));
      // Older versions merge a backup without the progress and the deletions in
      // it, so theirs do not contain all of it.
      older = clock.isEmpty && favoriteClock.isEmpty;
      if (older) json.remove("merged");
      if (cookies.existsSync() && cookies.lengthSync() > 0) {
        CookieJarSql.check(cookies);
      }
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('Damaged backup: $e');
    }

    if (again && older) return json;

    var useLibrary = manual && library.existsSync();
    var skipped = const <String>[];
    if (useLibrary) {
      try {
        if (!await DownloadManager.checkLibrary(library)) {
          useLibrary = false;
          onNotice?.call("备份中没有已下载的漫画, 已保留当前的下载内容".tl);
        }
      } on IncompleteLibrary catch (e) {
        final names = e.comics.values.toList();
        if (onIncomplete == null || !await onIncomplete(names)) rethrow;
        skipped = e.comics.keys.toList();
        // Nothing to replace the downloads with if there is no other comic.
        useLibrary = DownloadManager.removeFromBackup(library, skipped);
        onNotice?.call(
            "已跳过 @n 本不完整的漫画".tlParams({"n": "${skipped.length}"}));
      }
    }
    if (unreadable > 0) {
      Log.warning("importData", "Skipped $unreadable history entries");
      onNotice?.call("${"无法识别的历史记录已跳过".tl}: $unreadable");
    }

    final useSettings = manual ||
        restore ||
        (!keepSettings && version > int.parse(appdata.settings[46]));
    if (useLibrary) {
      finishLibrary = await DownloadManager().replaceLibrary(library, keep: skipped);
    }
    final (sourcesChanged, revertSources) = _importSources(
        Directory('$staging/comic_source'), staging, useSettings);
    undoSources = revertSources;
    if (useSettings && cookies.existsSync() && cookies.lengthSync() > 0) {
      undoCookies = _replaceCookies(cookies, staging);
    }
    if (!manual && (json["settings"] as List).length > 45) {
      // Another device may use a different address, or have sync turned off.
      json["settings"][45] = appdata.settings[45];
    }
    // Not earlier, the user can change something until now.
    final undo = _snapshotAppdata();
    if (!appdata.readDataFromJson(json, useSettings)) {
      throw Exception('Failed to read app data');
    }
    undoAppdata = undo;
    await appdata.writeData(false);
    await appdata.writeHistory();
    // Commit both databases synchronously after all slow/awaited steps finish
    // so no transaction is held open across awaits.
    HistoryManager().mergeBackup(history, images,
        clock: clock,
        reading: {
          for (final reader in StateController.findAll<ComicReadingPageLogic>())
            if (reader.seen case final seen? when !reader.hdClosed)
              reader.data.resolve(seen.order).$1.id
        },
        mergeFavorites: (db) => LocalFavoritesManager()
            .mergeBackup(db, favorites, favoriteClock,
                manual: manual, restore: restore));
    await finishLibrary?.call(true);
    finishLibrary = null;
    if (sourcesChanged || useSettings) {
      try {
        await ComicSource.reload();
      } catch (e, s) {
        Log.error("importData", "$e\n$s");
      }
    }
    LocalFavoritesManager().updateUI();
    // Otherwise an open page would continue from the previous position.
    for (final page in StateController.findAll<ComicPageLogic>()) {
      Future.microtask(page.reloadHistory);
    }
    return json;
  } catch (_) {
    await undoAppdata?.call();
    try {
      undoCookies?.call();
    } catch (e) {
      Log.error("importData", "Could not restore the cookies (${e.runtimeType})");
    }
    try {
      undoSources?.call();
    } catch (e) {
      Log.error("importData", "Could not restore comic sources ($e)");
    }
    rethrow;
  } finally {
    await finishLibrary?.call(false);
    await Directory(staging).deleteIgnoreError(recursive: true);
  }
}

/// The returned function puts the current app data back, in memory and on disk.
/// That includes the version, so that the backup is tried again.
Future<void> Function() _snapshotAppdata() {
  final settings = List.of(appdata.settings);
  final firstUse = List.of(appdata.firstUse);
  final blockingKeyword = List.of(appdata.blockingKeyword);
  final favoriteTags = Set.of(appdata.favoriteTags);
  final searchHistory = List.of(appdata.searchHistory);
  final file = File('${App.dataPath}/settings');
  final bytes = file.existsSync() ? file.readAsBytesSync() : null;
  return () async {
    appdata.settings = settings;
    appdata.firstUse = firstUse;
    appdata.blockingKeyword = blockingKeyword;
    appdata.favoriteTags = favoriteTags;
    appdata.searchHistory = searchHistory;
    try {
      if (bytes != null) {
        file.replaceSync(bytes);
      } else if (file.existsSync()) {
        file.deleteSync();
      }
    } catch (e) {
      Log.error("importData", "Could not restore settings file ($e)");
    }
    try {
      final s = await SharedPreferences.getInstance();
      await s.setStringList("blockingKeyword", blockingKeyword);
      await s.setStringList("firstUse", firstUse);
      await s.setStringList("search", searchHistory);
      await s.setStringList("favoriteTags", favoriteTags.toList());
    } catch (e) {
      Log.error("importData", "Could not restore preferences ($e)");
    }
  };
}

/// Replace the cookies with a checked database. The returned function puts the
/// previous ones back, which are in [staging] until then.
void Function() _replaceCookies(File checked, String staging) {
  final live = File('${App.dataPath}/cookies.db');
  final previous = File('$staging/previous_cookies.db');
  final existed = live.existsSync();
  final jar = SingleInstanceCookieJar.instance;
  var replaced = false;
  void undo() {
    jar?.dispose();
    try {
      if (replaced) {
        existed ? previous.renameSync(live.path) : live.deleteSync();
      }
    } finally {
      jar?.init();
    }
  }

  jar?.dispose();
  try {
    if (existed) live.copySync(previous.path);
    checked.renameSync(live.path); // There is always a complete database.
    replaced = true;
    jar?.init();
  } catch (_) {
    undo();
    rethrow;
  }
  return undo;
}

/// Replace the comic sources, or only add missing ones.
/// Returns whether sources changed and a rollback callback.
(bool, void Function()) _importSources(
    Directory from, String staging, bool replace) {
  if (!from.existsSync()) return (false, () {});
  final current = Directory('${App.dataPath}/comic_source');
  if (replace) {
    final old = Directory('$staging/old_sources');
    final hadCurrent = current.existsSync();
    if (hadCurrent) current.renameSync(old.path);
    try {
      from.renameSync(current.path);
    } catch (_) {
      if (hadCurrent && old.existsSync()) old.renameSync(current.path);
      rethrow;
    }
    return (
      true,
      () {
        if (current.existsSync()) {
          current.deleteSync(recursive: true);
        }
        if (hadCurrent && old.existsSync()) {
          old.renameSync(current.path);
        }
      }
    );
  }
  final createdDir = !current.existsSync();
  if (createdDir) current.createSync();
  final added = <File>[];
  try {
    for (final file in from.listSync().whereType<File>()) {
      final dst = File('${current.path}/${file.name}');
      if (_exists(dst)) continue;
      file.copySync(dst.path);
      added.add(dst);
    }
  } catch (_) {
    for (final f in added) {
      if (f.existsSync()) f.deleteSync();
    }
    if (createdDir && current.existsSync()) {
      current.deleteSync(recursive: true);
    }
    rethrow;
  }
  return (
    added.isNotEmpty,
    () {
      for (final f in added) {
        if (f.existsSync()) f.deleteSync();
      }
      if (createdDir && current.existsSync()) {
        try {
          current.deleteSync();
        } catch (_) {}
      }
    }
  );
}

void saveLog(String log) async {
  var path = (await getTemporaryDirectory()).path;
  var file = File("$path${pathSep}logs.txt");
  file.writeAsStringSync(log);
  if (App.isMobile) {
    var params =
        SaveFileDialogParams(sourceFilePath: "$path${pathSep}logs.txt");
    await FlutterFileDialog.saveFile(params: params);
  } else {
    final String? directoryPath = await getDirectoryPath();
    if (directoryPath != null) {
      await file.copy("$directoryPath${pathSep}logs.txt");
    }
  }
}

Future<void> exportStringDataAsFile(String data, String fileName) async {
  if (App.isMobile) {
    var cachePath = (await getApplicationCacheDirectory()).path;
    var file = File("$cachePath$pathSep$fileName");
    if (!file.existsSync()) {
      file.createSync();
    }
    file.writeAsStringSync(data);
    var params = SaveFileDialogParams(sourceFilePath: file.path);
    await FlutterFileDialog.saveFile(params: params);
  } else {
    final FileSaveLocation? result =
        await getSaveLocation(suggestedName: fileName);
    if (result == null) {
      return;
    }

    final Uint8List fileData =
        Uint8List.fromList(const Utf8Encoder().convert(data));
    const String mimeType = 'text/plain';
    final XFile textFile =
        XFile.fromData(fileData, mimeType: mimeType, name: fileName);
    await textFile.saveTo(result.path);
  }
}

Future<String?> getDataFromUserSelectedFile(List<String> extensions) async {
  String? filePath;
  if (App.isMobile) {
    var params = const OpenFileDialogParams();
    filePath = await FlutterFileDialog.pickFile(params: params);
  } else {
    XTypeGroup typeGroup = XTypeGroup(
      label: 'data',
      extensions: extensions,
    );
    final XFile? file =
        await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);
    filePath = file?.path;
  }
  if (filePath == null) {
    return null;
  }
  return File(filePath).readAsStringSync();
}

extension FileExtension on File {
  String get name => uri.pathSegments.last;
}

String bytesLengthToReadableSize(int size) {
  if (size < 1024) {
    return "$size B";
  } else if (size < 1024 * 1024) {
    return "${(size / 1024).toStringAsFixed(2)} KB";
  } else if (size < 1024 * 1024 * 1024) {
    return "${(size / 1024 / 1024).toStringAsFixed(2)} MB";
  } else {
    return "${(size / 1024 / 1024 / 1024).toStringAsFixed(2)} GB";
  }
}
