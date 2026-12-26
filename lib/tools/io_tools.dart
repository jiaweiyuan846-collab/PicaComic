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
import 'package:pica_comic/tools/io_extensions.dart';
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

/// Keep a manifest so cleanup can never delete unrelated or newly added files.
class DirectoryCopy {
  final _entries = <(FileSystemEntity, FileSystemEntity)>[];

  /// Undo the copy. The originals must still exist.
  void discard() {
    for (final (_, copy) in _entries.reversed) {
      try {
        copy.deleteSync();
      } catch (_) {
        // Something else is using the file or was added to the directory.
      }
    }
  }

  void removeOriginals() {
    final removed = <(FileSystemEntity, FileSystemEntity)>[];
    try {
      for (final pair in _entries.reversed) {
        pair.$1.deleteSync(); // Never recursively delete unverified children.
        removed.add(pair);
      }
    } catch (_) {
      // A locked file can interrupt cleanup even after successful verification.
      // Restore removed parents before their children. Keep the verified copy.
      try {
        for (final (original, copy) in removed.reversed) {
          if (copy is Directory) {
            Directory(original.path).createSync();
          } else {
            (copy as File).copySync(original.path);
          }
        }
      } catch (_) {
        throw OriginalsLostException();
      }
      rethrow;
    }
  }
}

bool _containsDirectory(Directory parent, Directory child) {
  for (var d = child; ; d = d.parent) {
    if (FileSystemEntity.identicalSync(parent.path, d.path)) return true;
    if (d.parent.path == d.path) return false;
  }
}

Future<DirectoryCopy> copyDirectory(Directory source, Directory destination) {
  return Isolate.run(() async {
    final from = Directory(source.resolveSymbolicLinksSync());
    final to = Directory(destination.resolveSymbolicLinksSync());
    if (_containsDirectory(from, to) || _containsDirectory(to, from)) {
      throw const FileSystemException('下载目录不能相同或互相包含');
    }
    final copy = DirectoryCopy();
    void walk(Directory dir, Directory dest) {
      for (final item in dir.listSync(followLinks: false)) {
        final next = '${dest.path}/${item.name}';
        if (FileSystemEntity.typeSync(next, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw FileSystemException('目标已有同名文件或目录', next);
        }
        if (item is Directory) {
          final child = Directory(next)..createSync();
          copy._entries.add((item, child));
          walk(item, child);
        } else if (item is File) {
          final file = File(next)..createSync(exclusive: true);
          copy._entries.add((item, file));
          item.copySync(next);
        } else {
          throw FileSystemException('不能转移链接', item.path);
        }
      }
    }

    try {
      walk(from, to);
      for (final (original, target) in copy._entries) {
        if (original is File && target is File) {
          if (original.lengthSync() != target.lengthSync() ||
              await sha256.bind(original.openRead()).first !=
                  await sha256.bind(target.openRead()).first) {
            throw FileSystemException('复制校验失败', original.path);
          }
        }
      }
      return copy;
    } catch (_) {
      copy.discard();
      rethrow;
    }
  });
}

/// move all files and directories from source to destination
Future<void> moveDirectory(Directory source, Directory destination) async {
  try {
    source = source.absolute;
    destination = destination.absolute;
    List<FileSystemEntity> contents = source.listSync();
    for (FileSystemEntity content in contents) {
      if (content is File) {
        await content
            .rename(destination.path + Platform.pathSeparator + content.name);
      } else if (content is Directory) {
        Directory newDirectory =
            Directory(destination.path + Platform.pathSeparator + content.name);
        newDirectory.createSync(recursive: true);
        await moveDirectory(content, newDirectory);
      }
    }
    await source.deleteIgnoreError(recursive: true);
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    rethrow;
  }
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
    {int? version}) async {
  var path = App.dataPath;
  try {
    final snapshot = appdata.toJson();
    if (version != null) {
      snapshot["settings"] = List.of(appdata.settings)..[46] = '$version';
    }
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

/// import data, filePath is used for webdav
Future<bool> importData([String? filePath]) async {
  final enableCheck = filePath != null;
  var path = (await getApplicationSupportDirectory()).path;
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
  SingleInstanceCookieJar.instance?.dispose();
  // WebDAV backups contain settings and metadata only. Keep the local
  // queue, database and in-flight image writes alive during sync.
  if (!enableCheck) DownloadManager().dispose();
  String data = '';
  try {
    data = await compute<List<String>, String>((data) async {
      var path = data[0];
      final temp = Directory("$path/dataTemp");
      if (temp.existsSync()) temp.deleteSync(recursive: true);
      ZipFile.openAndExtract(data[1], "$path/dataTemp");
      var downloadPath = Directory(data[2]);
      List<FileSystemEntity> contents = Directory("$path/dataTemp").listSync();
      for (FileSystemEntity item in contents) {
        if (item is Directory) {
          if (item.name != "comic_source" && item.name != "download") {
            item.renameSync('$path/dataTemp/download');
          }
        }
      }
      final json = File("$path/dataTemp/appdata").readAsStringSync();
      int fileVersion = int.parse(
          ((const JsonDecoder().convert(json))["settings"] as List)
                  .elementAtOrNull(46) ??
              "1");
      if (fileVersion <= int.parse(data[3]) && data[4] == "1") {
        return json;
      }
      var localFavorite = File('$path/dataTemp/localFavorite');
      if (localFavorite.existsSync()) {
        localFavorite.copySync('$path/localFavorite');
      } else {
        var localFavorite2 = File('$path/dataTemp/local_favorite.db');
        localFavorite2.copySync('$path/local_favorite_temp.db');
      }
      var history = File('$path/dataTemp/history.db');
      if (history.existsSync()) {
        history.copySync('$path/history_temp.db');
      }
      var comicSource = Directory('$path/dataTemp/comic_source');
      if (comicSource.existsSync()) {
        Directory("$path/comic_source").deleteSync(recursive: true);
        comicSource.renameSync('$path/comic_source');
      }
      var cookies = File('$path/dataTemp/cookies.db');
      if (cookies.existsSync()) {
        cookies.copySync('$path/cookies.db');
      }
      var downloadData = Directory("$path/dataTemp/download");
      if (data[4] != "1" && downloadData.existsSync()) {
        downloadPath.deleteSync(recursive: true);
        downloadPath.createSync();
        await moveDirectory(downloadData, downloadPath);
      }
      return json;
    }, [
      path,
      filePath,
      DownloadManager().path!,
      appdata.settings[46],
      (enableCheck ? "1" : "0")
    ]);
  } catch (e, s) {
    Log.error("importData", "$e\n$s");
    return false;
  } finally {
    if (data.isNotEmpty) await ComicSource.reload();
    SingleInstanceCookieJar.instance?.init();
    if (!enableCheck) await DownloadManager().init();
    await Directory("$path/dataTemp").deleteIgnoreError(recursive: true);
  }
  var json = const JsonDecoder().convert(data);
  int fileVersion =
      int.parse((json["settings"] as List).elementAtOrNull(46) ?? "1");
  int appVersion = int.parse(appdata.settings[46]);
  if (fileVersion <= appVersion && enableCheck) {
    LogManager.addLog(
        LogLevel.info,
        "Appdata",
        "The data file version is $fileVersion, while the app data version is "
            "$appVersion\nStop importing data");
  }
  // Another device may use a different address, or have sync turned off.
  if (enableCheck && (json["settings"] as List).length > 45) {
    json["settings"][45] = appdata.settings[45];
  }
  var dataReadRes = appdata.readDataFromJson(json);
  if (!dataReadRes) {
    LogManager.addLog(
        LogLevel.error, "Appdata", "appdata.readDataFromJson(json) failed");
    return false;
  }
  await LocalFavoritesManager().readData();
  LocalFavoritesManager().updateUI();
  await HistoryManager().tryUpdateDb();
  return true;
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
