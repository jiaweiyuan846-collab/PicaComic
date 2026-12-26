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
import 'package:pica_comic/components/components.dart';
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

    var file = File('${data.path}$pathSep$name.zip');
    file.delete();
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
    await Isolate.run(() => runningExportComics(exportDatas));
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
      file.delete();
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
      File(pdfPath).delete();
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

Future<bool> runningExportComic(ExportComicData data) async {
  final fileName = '${data.path}/${data.name}.zip';
  try {
    final path = Directory("${data.path}/${data.directory}");
    var zipFile = ZipFile.open(fileName);
    String? currentDirName;

    void walk(String path) {
      for (var entry in Directory(path).listSync()) {
        if (entry is Directory) {
          var index = int.parse(entry.name) - 1;
          currentDirName = sanitizeFileName(
              data.epNames?.elementAtOrNull(index) ?? "Chapter ${index + 1}");
          walk(entry.path);
        } else {
          var filePathInZip = sanitizeFileName(data.name);
          if (currentDirName != null) {
            filePathInZip += "/$currentDirName";
          }
          filePathInZip += "/${entry.name}";
          zipFile.addFile(filePathInZip, entry.path);
        }
      }
    }

    walk(path.path);
    zipFile.close();
    return true;
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    return false;
  }
}

Future<bool> runningExportComics(List<ExportComicData> datas) async {
  try {
    var result = "${datas.first.path}/comics.zip";
    if (File(result).existsSync()) {
      File(result).deleteSync();
    }
    var zipFile = ZipFile.open(result);
    for (var data in datas) {
      final directory = Directory('${data.path}/${data.directory}');

      String? currentDirName;

      void walk(String path) {
        for (var entry in Directory(path).listSync()) {
          if (entry is Directory) {
            var index = int.parse(entry.name) - 1;
            currentDirName = sanitizeFileName(
                data.epNames?.elementAtOrNull(index) ?? "Chapter ${index + 1}");
            walk(entry.path);
          } else {
            var filePathInZip = sanitizeFileName(data.name);
            if (currentDirName != null) {
              filePathInZip += "/$currentDirName";
            }
            filePathInZip += "/${entry.name}";
            zipFile.addFile(filePathInZip, entry.path);
          }
        }
      }

      walk(directory.path);
    }
    zipFile.close();
    return true;
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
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
///
/// [onCopied] is called in the isolate when everything is in the temporary
/// directory, before it is compared.
Future<DirectoryCopy> copyDirectory(Directory source, Directory destination,
    {Set<String> indexes = const {},
    @visibleForTesting void Function(Directory temp)? onCopied}) {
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
    // Only this copy uses it, so nothing else is mixed with unfinished files.
    final temp = to.createTempSync('.pica-move-');
    void walk(Directory dir, Directory dest) {
      for (final item in dir.listSync(followLinks: false)) {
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
          throw FileSystemException('复制校验失败', original.path);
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

Future<String?> _exportData(String path, String appdataString,
    String? downloadPath, String outPath) async {
  var encode = ZipFile.open(outPath);
  try {
    var filePath = "$path${pathSep}appdata";
    var file = File(filePath);
    if (file.existsSync()) {
      file.deleteSync();
    }
    file.createSync();
    file.writeAsStringSync(appdataString);
    encode.addFile(file.uri.pathSegments.last, file.path);
    var localFavorite = File("$path${pathSep}local_favorite.db");
    var history = File("$path${pathSep}history.db");
    if (!localFavorite.existsSync()) {
      localFavorite.createSync();
    }
    if (!history.existsSync()) {
      history.createSync();
    }
    encode.addFile(
        localFavorite.name, localFavorite.path.replaceAll("\\", "/"));
    encode.addFile(history.name, history.path);
    encode.addFile('cookies.db', "$path/cookies.db");
    await for (var entry in Directory("$path/comic_source").list()) {
      if (entry is File) {
        encode.addFile('comic_source/${entry.name}', entry.path);
      }
    }
    if (downloadPath != null) {
      downloadPath = downloadPath.replaceAll('\\', '/');
      var sourceFolder =
          downloadPath.substring(0, downloadPath.lastIndexOf('/'));
      void walk(String path) {
        for (var entry in Directory(path).listSync()) {
          if (entry is Directory) {
            if (entry.name.startsWith('.pica-del-')) continue;
            walk(entry.path);
          } else {
            var filePathInZip = entry.path.replaceFirst(sourceFolder, "");
            if (filePathInZip.startsWith('/') ||
                filePathInZip.startsWith('\\')) {
              filePathInZip = filePathInZip.substring(1);
            }
            encode.addFile(filePathInZip, entry.path);
          }
        }
      }

      walk(downloadPath);
    }
    return null;
  } catch (e) {
    return e.toString();
  } finally {
    encode.close();
  }
}

Future<String> exportDataToFile(bool includeDownload, String outPath,
    {int? version, Map<String, String>? merged}) async {
  var path = App.dataPath;
  try {
    final snapshot = appdata.toJson();
    if (version != null) {
      snapshot["settings"] = List.of(appdata.settings)..[46] = '$version';
    }
    // The cloud backups whose data is already part of this one.
    if (merged != null) snapshot["merged"] = merged;
    var appdataString = const JsonEncoder().convert(snapshot);
    var downloadPath = includeDownload ? DownloadManager().path : null;
    var res = await compute<List<String?>, String?>(
        (message) =>
            _exportData(message[0]!, message[1]!, message[2], message[3]!),
        [path, appdataString, downloadPath, outPath]);

    if (res != null) {
      throw Exception(res);
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    rethrow;
  }
  return outPath;
}

Future<bool> runExportData(bool includeDownload) async {
  try {
    var outPath = '${App.cachePath}/userdata.picadata';
    if (App.isDesktop) {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: 'userData.picadata');
      if (result == null) {
        return true;
      }
      outPath = result.path;
    }
    if (await File(outPath).exists()) {
      await File(outPath).delete();
    }
    await exportDataToFile(includeDownload, outPath);

    var dialog = showLoadingDialog(
      App.globalContext!,
      barrierDismissible: false,
      allowCancel: false,
    );

    if (App.isMobile) {
      var params = SaveFileDialogParams(sourceFilePath: outPath);
      await FlutterFileDialog.saveFile(params: params);
      File(outPath).delete();
    }

    dialog.close();
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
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
/// * [restore]: apply the settings even if they are not newer.
/// * [keepSettings]: only merge favorites, history and tags.
/// * [manual]: replace all settings and, if there are any, the downloads.
///   Throws an [UnusableLibrary] if those are not complete.
/// * [onIncomplete]: gets the names of the comics that are not complete, and
///   returns whether to import everything else. Those that this device already
///   has are kept. Without it nothing is imported.
/// * [onNotice]: gets what the user should know about a successful import.
Future<Map<String, dynamic>> importBackup(String file,
    {bool restore = false,
    bool keepSettings = false,
    bool manual = false,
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
      if (clock.isEmpty && favoriteClock.isEmpty) json.remove("merged");
      if (cookies.existsSync() && cookies.lengthSync() > 0) {
        CookieJarSql.check(cookies);
      }
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('Damaged backup: $e');
    }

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
            .mergeBackup(db, favorites, favoriteClock, manual: manual));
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
        await file.writeAsBytes(bytes, flush: true);
      } else if (file.existsSync()) {
        await file.delete();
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
