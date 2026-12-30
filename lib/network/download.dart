import '../library/fingerprint.dart';
import '../library/recycle.dart';
import '../library/search.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/widgets.dart' hide Row;
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart' show showToast;
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/archive_approval.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/network/favorite_download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/tools/device_error.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/page_files.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/tools/zip_check.dart';
import 'package:sqlite3/sqlite3.dart';

import 'nhentai_network/models.dart';
import 'picacg_network/models.dart';

typedef DownloadingCallback = void Function();

/// The downloads in a backup cannot replace the library.
class UnusableLibrary implements Exception {
  final String message;

  const UnusableLibrary(this.message);

  @override
  String toString() => message;
}

/// Only some comics of a backup are not complete, the others can be restored.
class IncompleteLibrary extends UnusableLibrary {
  /// The names of these comics by their id.
  final Map<String, String> comics;

  const IncompleteLibrary(super.message, this.comics);

  /// The first few of [names], and how many there are if that is not all.
  static String list(Iterable<String> names, String separator) => [
        ...names.take(5),
        if (names.length > 5) "等 @n 本".tlParams({"n": "${names.length}"})
      ].join(separator);
}

enum LibraryContents { empty, queue, books }

class DownloadManager with _DownloadDb implements Listenable {
  static DownloadManager? cache;

  factory DownloadManager() => cache ?? (cache = DownloadManager._create());

  DownloadManager._create();

  static int _rawEpCount(DownloadedItem comic) => switch (comic) {
        DownloadedComic() => comic.chapters.length,
        CustomDownloadedItem(chapters: final c?) => c.length,
        _ => comic.eps.length,
      };

  static ExpectedLayout expectedLayout(DownloadedItem comic) {
    final chapters = switch (comic) {
      DownloadedComic() || DownloadedJmComic() => comic.downloadedEps,
      CustomDownloadedItem(chapters: != null) => comic.downloadedEps,
      _ => null,
    };
    if (chapters == null) {
      return (chapters: null, pageCount: comic.pageCount);
    }
    final rawCount = _rawEpCount(comic);
    return (
      chapters: [
        for (final ep in chapters)
          if (ep >= 0 && ep < rawCount) ep + 1
      ],
      pageCount: null,
    );
  }

  RecycleBin get recycleBin {
    final root = path!;
    return RecycleBin(
      _db!,
      root,
      sanitizeFileName,
      () =>
          path != root ||
          _changingPath ||
          _finishing.isNotEmpty ||
          downloading.isNotEmpty ||
          isDownloading,
      (id, json) {
        final comic = _getComicFromJson(id, json, DateTime(0));
        return comic == null ? null : expectedLayout(comic);
      },
    );
  }

  void libraryChanged() {
    _DownloadDb._cache.clear();
    _downloadedFileName.clear();
    if (path != null) clearExpectedLayouts(path);
    notifyListeners();
  }

  Iterable<BookInput> libraryBooks({int? limit, int offset = 0}) sync* {
    final root = path!;
    final rows = _db!.select(
        'SELECT * FROM download ORDER BY id LIMIT ? OFFSET ?', [limit ?? -1, offset]);
    for (final row in rows) {
      try {
        final comic = _getComicFromJson(row['id'], row['json'],
            DateTime.fromMillisecondsSinceEpoch(row['time']), row['directory']);
        if (comic == null) continue;
        final id = row['id'] as String;
        registerExpectedLayout(root, id, expectedLayout(comic));
        yield (
          id: id,
          title: comic.name,
          source: comic is CustomDownloadedItem ? comic.sourceKey : comic.type.name,
          language: languageOf([comic.name, ...comic.tags].join(' ')),
          directory: sanitizeFileName(row['directory']),
        );
      } catch (_) {
        // A malformed record must not block other books or new downloads.
        continue;
      }
    }
  }

  ///下载目录
  String? path;

  ///下载队列
  var downloading = Queue<DownloadingItem>();

  /// Downloads whose pages are complete, but which are not in the library yet.
  /// They are not in [downloading] any more, but still saved and exported with
  /// it, so that they are always in one of both.
  var _finishing = <DownloadingItem>[];

  ///是否正在下载
  bool isDownloading = false;

  ///是否出现了错误
  bool _error = false;

  ///是否出现了错误
  bool get error => _error;

  ///是否初始化
  bool _runInit = false;

  @override
  Database? _db;

  final List<VoidCallback> _listeners = [];

  @override
  void addListener(VoidCallback listener) {
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void notifyListeners() {
    for (var listener in _listeners) {
      listener();
    }
  }

  ///获取下载目录
  Future<void> _getPath() async {
    if (appdata.settings[22] == "") {
      final appPath = await getApplicationSupportDirectory();
      path = "${appPath.path}/download";
    } else {
      path = appdata.settings[22];
    }
    if (App.isIOS) {
      if (path!.startsWith('/var/mobile/Containers/Data/Application/')) {
        if (!Directory(path!).existsSync()) {
          final appPath = await getApplicationSupportDirectory();
          path = "${appPath.path}/download";
        }
      }
    }
    var dir = Directory(path!);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    if (App.isAndroid) {
      var file = File("$path/.nomedia");
      if (!file.existsSync()) {
        await file.create();
      }
    }
  }

  bool _changingPath = false;

  /// See [copyDirectory].
  @visibleForTesting
  void Function(Directory temp)? onCopied;

  ///更换下载目录
  Future<String> updatePath(String newPath, {bool transform = true}) async {
    if (!_retryQueue()) return queueNotice ?? '下载队列暂时无法读取';
    if (_changingPath ||
        _finishing.isNotEmpty ||
        downloading.isNotEmpty ||
        isDownloading) {
      return "请在下载任务完成后进行操作".tl;
    }
    _changingPath = true;
    final oldSetting = appdata.settings[22];
    final oldPath = path!;
    final oldDb = _db!;
    var closed = false;
    var kept = <String>[];
    // Files that may have been changed are never removed by undoing the copy.
    String leftovers() => kept.isEmpty
        ? ""
        : "\n${"目标目录中有无法确认的文件, 已保留".tl} (${kept.length}): ${kept.first}";
    try {
      final destination = Directory(newPath.isEmpty
          ? "${App.dataPath}/download" : newPath);
      if (!destination.existsSync()) {
        if (newPath.isNotEmpty) return "目录不存在".tl;
        destination.createSync();
      }
      if (FileSystemEntity.identicalSync(oldPath, destination.path)) return "ok";
      if (overlapsAppData(destination.path) ||
          transform && containsAppData(oldPath)) {
        return "下载目录不能与应用数据目录重叠".tl;
      }
      await idle;
      if ((_saveTimer != null || _writeFailed) &&
          !await _saveInfo(flush: true)) {
        throw const FileSystemException('Failed to save download queue');
      }
      // Every change to the library is recorded in the database.
      int changes() =>
          oldDb.select("SELECT total_changes()").first.columnAt(0) as int;
      final before = changes();
      const indexes = {"download.db", "newDownload.json"};
      final copy = transform
          ? await copyDirectory(Directory(oldPath), destination,
              indexes: indexes, onCopied: onCopied)
          : null;
      if (downloading.isNotEmpty ||
          isDownloading ||
          path != oldPath ||
          changes() != before) {
        kept = await copy?.discard() ?? kept;
        return "请在下载任务完成后进行操作".tl + leftovers();
      }

      path = destination.path;
      _db = null;
      try {
        if (transform) {
          if (!File("$path/download.db").existsSync()) {
            throw const FileSystemException('下载数据库缺失');
          }
          _db = sqlite3.open("$path/download.db");
          _db!.select("SELECT id FROM download LIMIT 1");
        } else {
          _getInfo();
          await _initDb();
        }
        if (App.isAndroid) File("$path/.nomedia").createSync();
        appdata.saveDownloadPath(newPath);
        oldDb.dispose();
        closed = true;
        await copy?.removeOriginals(indexes);
      } catch (e) {
        // The new directory may already have been used, or is the only one
        // that is complete.
        if (closed &&
            (e is OriginalsLostException ||
                downloading.isNotEmpty ||
                isDownloading ||
                _db!.select("SELECT total_changes()").first.columnAt(0) != 0)) {
          Log.error("IO", "Failed to clean up the old download directory\n$e");
          libraryChanged();
          return "已切换到新目录, 但旧目录未能清理".tl;
        }
        _saveTimer?.cancel();
        _saveTimer = null;
        downloading.clear();
        _db?.dispose();
        path = oldPath;
        _db = closed ? sqlite3.open("$oldPath/download.db") : oldDb;
        if (appdata.settings[22] != oldSetting) {
          appdata.saveDownloadPath(oldSetting);
        }
        kept = await copy?.discard() ?? kept;
        rethrow;
      }
      libraryChanged();
      return "ok";
    } catch (e) {
      Log.error("IO", "Failed to change the download directory\n$e");
      if (e is CopyLeftovers) kept = e.files;
      final reason = e is FileSystemException
          ? e.osError?.message ?? e.message
          : e.toString();
      return "${"转移失败, 原数据和设置未改动".tl}\n$reason${leftovers()}";
    } finally {
      _changingPath = false;
    }
  }

  static String _folderKey(String name) =>
      name.replaceFirst(RegExp(r'[. ]+$'), '').toLowerCase();

  // A queue entry is not proof of ownership. Other tasks, including ones
  // finishing now, and every recorded book have priority over cleanup.
  bool folderInUse(DownloadingItem task, {bool cleaning = false}) {
    final folder = task.directory;
    if (folder == null || _db == null) return true;
    final key = _folderKey(folder);
    for (final row in _db!.select("SELECT id, directory FROM download")) {
      if (_folderKey(row['directory']) == key && row['id'] != task.id) {
        return true;
      }
    }
    return _finishing.followedBy(downloading).any((other) =>
        !identical(other, task) &&
        (cleaning || other.id != task.id) &&
        other.directory != null &&
        _folderKey(other.directory!) == key);
  }

  static List<DownloadingItem> _backupQueue(Directory staged) {
    final file = File("${staged.path}/newDownload.json");
    if (!file.existsSync()) return const [];
    try {
      final tasks = jsonDecode(file.readAsStringSync())["downloading"] as List;
      final queue = [
        for (final task in tasks)
          downloadingItemFromMap(task, () {}, () {}, () async {})
      ];
      final owners = <String, String>{};
      for (final item in queue) {
        final folder = item.directory;
        if (folder == null) continue;
        if (owners.putIfAbsent(_folderKey(folder), () => item.id) != item.id) {
          throw const FormatException('Shared download folder');
        }
      }
      return queue;
    } on FileSystemException {
      rethrow;
    } catch (_) {
      throw UnusableLibrary("备份中有无法识别的下载记录".tl);
    }
  }

  /// Open the unpacked library in [staged] like [init] does, and check that
  /// every finished comic can be read. Throws an [UnusableLibrary] if not, or
  /// an [IncompleteLibrary] if that is only because some have missing pages.
  ///
  /// Libraries of old versions without a database get one here.
  /// Returns false if neither finished comics nor queued downloads exist.
  static Future<bool> checkLibrary(Directory staged) async =>
      await inspectLibrary(staged) != LibraryContents.empty;

  static Future<LibraryContents> inspectLibrary(Directory staged,
      {LibraryZip? archive,
      void Function()? onUnknownLength,
      void Function(String)? onNotice}) async {
    for (final name in ['download.db', 'newDownload.json']) {
      final matches = staged.listSync(followLinks: false).where(
          (entry) => entry.name.toLowerCase() == name.toLowerCase()).toList();
      if (matches.isEmpty) continue;
      if (matches.length != 1 || matches.single is! File) {
        throw UnusableLibrary("备份中有无法识别的下载记录".tl);
      }
      final target = File('${staged.path}/$name');
      if (!target.existsSync()) matches.single.renameSync(target.path);
    }
    final hadIndex = File("${staged.path}/download.db").existsSync();
    final manager = DownloadManager._create()..path = staged.path;
    try {
      final List<Row> rows;
      try {
        if (hadIndex) {
          final db = sqlite3.open("${staged.path}/download.db");
          try {
            if (db.select("PRAGMA quick_check(1);").first.columnAt(0) != "ok") {
              throw const FormatException("Damaged download database");
            }
            db.select("SELECT id, json, directory, time FROM download LIMIT 1");
          } finally {
            db.dispose();
          }
        }
        await manager._initDb();
        rows = manager._db!.select("SELECT * FROM download").toList();
      } catch (e) {
        Log.error("IO", "The library of a backup is not usable\n$e");
        if (isDeviceError(e)) rethrow;
        throw UnusableLibrary("备份的下载索引无法打开".tl);
      }
      // A full backup can carry pending tasks as well. Never replace the
      // current library if only part of that queue can be reconstructed.
      final queue = _backupQueue(staged);
      final queued = queue.isNotEmpty;
      final owners = <String, String>{};
      for (final item in queue) {
        if (item.directory != null) owners[_folderKey(item.directory!)] = item.id;
      }
      if (!hadIndex) {
        // Left there because it could not be read.
        for (final item in staged.listSync().whereType<Directory>()) {
          if (File("${item.path}/info.json").existsSync()) {
            throw UnusableLibrary("${"备份中有无法识别的下载记录".tl}: ${item.name}");
          }
        }
        if (rows.isEmpty && !queued) {
          throw UnusableLibrary("备份中没有下载索引, 无法恢复下载内容".tl);
        }
      }
      final dirNames = {
        for (final item in staged.listSync())
          if (item is Directory) item.name,
      };
      final specs = <(String, String, List<int>?, int, int?)>[];
      for (final row in rows) {
        DownloadedItem? comic;
        var folder = "";
        try {
          folder = sanitizeFileName(row["directory"]);
          comic = _DownloadDb._fromRow(row);
        } catch (_) {
          // reported below
        }
        if (comic == null ||
            owners.putIfAbsent(_folderKey(folder), () => row["id"]) != row["id"]) {
          throw UnusableLibrary(
              "${"备份中有无法识别的下载记录".tl}: ${row["title"] ?? row["id"]}");
        }
        if (!dirNames.contains(folder)) {
          final stripped = folder.replaceFirst(RegExp(r'[.\s]+$'), '');
          if (stripped.isNotEmpty &&
              stripped != folder &&
              dirNames.contains(stripped)) {
            manager._db!.execute(
                'UPDATE download SET directory = ? WHERE id = ?',
                [stripped, row["id"]]);
            folder = stripped;
          }
        }
        final chapters = switch (comic) {
          DownloadedComic() || DownloadedJmComic() =>
            List<int>.from(comic.downloadedEps),
          CustomDownloadedItem(chapters: != null) =>
            List<int>.from(comic.downloadedEps),
          _ => null,
        };
        if (chapters != null || (comic.pageCount ?? 0) <= 0) {
          onUnknownLength?.call();
        }
        specs.add((
          comic.name,
          archive == null ? "${staged.path}/$folder" : "download/$folder",
          chapters,
          _rawEpCount(comic),
          chapters == null ? comic.pageCount : null,
        ));
      }
      final files = archive?.files.toList();
      final (missing, images) =
          await Isolate.run(() => _findMissingInLibrary(specs, files));
      var unsupported = 0;
      final watch = Stopwatch()..start();
      for (final (comic, label, filePath) in images) {
        if (missing.containsKey(comic)) continue;
        final data = await (archive?.read(filePath) ?? File(filePath).readAsBytes());
        switch (await inspectBackupImage(data)) {
          case BackupImage.valid:
            break;
          case BackupImage.unsupported:
            unsupported++;
          case BackupImage.damaged:
            missing[comic] = label;
        }
        if (watch.elapsedMilliseconds > 6) {
          await Future.delayed(Duration.zero);
          watch.reset();
        }
      }
      if (missing.isNotEmpty) {
        final comics = missing.keys.toList()..sort();
        throw IncompleteLibrary(
            "${"备份中的漫画缺少图片".tl}: ${IncompleteLibrary.list([
              for (final i in comics) "${specs[i].$1} (${missing[i]})"
            ], ", ")}",
            {for (final i in comics) rows[i]["id"]: specs[i].$1});
      }
      if (unsupported > 0) {
        onNotice?.call('$unsupported 张图片无法在本机解码，已按原样保留');
      }
      if (rows.isNotEmpty) return LibraryContents.books;
      return queued ? LibraryContents.queue : LibraryContents.empty;
    } finally {
      manager._db?.dispose();
    }
  }

  /// List the files in an isolate, then read and decode one page at a time.
  static (Map<int, String>, List<(int, String, String)>)
      _findMissingInLibrary(
          List<(String, String, List<int>?, int, int?)> specs,
          List<(String, int)>? files) {
    final archived = <String, Map<int, String>>{};
    if (files != null) {
      for (final (path, size) in files) {
        if (!path.startsWith('download/')) continue;
        final slash = path.lastIndexOf('/');
        final dir = path.substring(0, slash);
        final pages = archived.putIfAbsent(dir, () => {});
        final page = pageNumber(path.substring(slash + 1));
        if (page != null && (size > 0 || !pages.containsKey(page))) {
          pages[page] = path;
        }
      }
    }
    final missing = <int, String>{};
    final images = <(int, String, String)>[];
    String? check(int comic) {
      final (_, comicPath, chapters, epCount, pageCount) = specs[comic];
      if (files == null && !Directory(comicPath).existsSync()) {
        return comicPath.split("/").last;
      }
      var checked = 0;
      for (final chapter in chapters ?? const [-1]) {
        final name = chapters == null ? "" : "${chapter + 1}/";
        final path = chapters == null ? comicPath : '$comicPath/${chapter + 1}';
        final directory = Directory(path);
        if (files == null ? !directory.existsSync() : !archived.containsKey(path)) {
          // Old records can contain chapter indices outside the raw chapter list.
          if (chapter < 0 || chapter >= epCount) continue;
          return name;
        }
        // Numbered without gaps, starting with 0. That the last ones are
        // missing can only be seen when their number is known.
        final pages = files == null
            ? pageFiles(directory).map((i, file) => MapEntry(i, file.path))
            : archived[path]!;
        final count = max(pages.length, pageCount ?? 1);
        for (int i = 0; i == 0 || i < count; i++) {
          final file = pages[i];
          if (file == null) return "$name${i + 1}";
          images.add((comic, "$name${i + 1}", file));
        }
        checked++;
      }
      return checked == 0 ? comicPath.split("/").last : null;
    }

    for (int i = 0; i < specs.length; i++) {
      if (check(i) case final label?) missing[i] = label;
    }
    return (missing, images);
  }

  /// Remove [ids] from the unpacked library in [staged]. Returns whether other
  /// comics are left.
  static bool removeFromBackup(Directory staged, Iterable<String> ids) {
    final db = sqlite3.open("${staged.path}/download.db");
    try {
      final folders = <String>{};
      for (final id in ids) {
        for (final row
            in db.select("SELECT directory FROM download WHERE id = ?", [id])) {
          folders.add(sanitizeFileName(row["directory"]));
        }
        db.execute("DELETE FROM download WHERE id = ?", [id]);
        db.execute("DELETE FROM download_series WHERE id = ?", [id]);
      }
      final left = db.select("SELECT directory FROM download");
      final used = {
        for (final row in left)
          sanitizeFileName(row["directory"]).toLowerCase()
      };
      for (final folder in folders) {
        final directory = Directory("${staged.path}/$folder");
        if (!used.contains(folder.toLowerCase()) && directory.existsSync()) {
          directory.deleteSync(recursive: true);
        }
      }
      return left.isNotEmpty || _backupQueue(staged).isNotEmpty;
    } finally {
      db.dispose();
    }
  }

  /// Replace the library with a checked backup in [staged]. The comics [keep]
  /// stay if they are in the current library, they must not be in the backup.
  ///
  /// Nothing is deleted before the returned function is called with true.
  /// Calling it with false puts everything back.
  Future<Future<void> Function(bool success)> replaceLibrary(Directory staged,
      {Iterable<String> keep = const [], LibraryContents? checked}) async {
    if (!_retryQueue()) throw FileSystemException(queueNotice ?? '下载队列暂时无法读取');
    if (_changingPath) throw StateError("请在下载任务完成后进行操作".tl);
    final root = path!;
    if (overlapsAppData(root)) {
      throw StateError("下载目录不能与应用数据目录重叠".tl);
    }
    _changingPath = true;
    // Everything stays inside the library, so that it only has to be renamed.
    final id = DateTime.now().millisecondsSinceEpoch;
    final incoming = Directory("$root/.pica-new-$id");
    final previous = Directory("$root/.pica-old-$id");
    final moved = <String>[];
    final added = <String>[];
    final kept = <(String, String)>[]; // old and new folder
    final owned = <String>{"download.db", "newDownload.json", ".nomedia"};
    var closed = false;

    Future<void> undo() async {
      try {
        if (closed) {
          dispose();
          await idle;
        }
        for (final (from, to) in kept) {
          moveItem("$root/$to", "${previous.path}/$from");
        }
        for (final name in {...added, ...moved}) {
          moveItem("$root/$name", "${incoming.path}/$name");
        }
        for (final name in moved.reversed) {
          moveItem("${previous.path}/$name", "$root/$name");
        }
        await previous.deleteIgnoreError();
        await incoming.deleteIgnoreError(recursive: true);
      } finally {
        if (closed) await init();
        libraryChanged();
        _changingPath = false;
      }
    }

    try {
      try {
        staged.renameSync(incoming.path);
      } on FileSystemException {
        // On another volume.
        incoming.createSync();
        await copyDirectory(staged, incoming);
      }
      if (!await _saveInfo(flush: true)) {
        throw const FileSystemException('Failed to save download queue');
      }
      for (final row in _db!.select("SELECT directory FROM download")) {
        owned.add(sanitizeFileName(row["directory"]));
      }
      for (final item in _finishing.followedBy(downloading)) {
        if (!item.restored && item.directory != null) owned.add(item.directory!);
      }
      if (recycleBin.exists) {
        for (final row in recycleBin.entries) {
          owned.add(".pica-recycle-${row["token"]}");
        }
      }
      // Only these, the user can have a folder with such a name as well.
      for (final row in _db!.select("SELECT staged FROM pending_delete")) {
        final staged = row["staged"];
        if (staged is String && _isStagedName(staged)) owned.add(staged);
      }
      final names = {for (final item in incoming.listSync()) item.name};
      // Only a checked, nonempty index can authorize moving existing books.
      // The spelling returned by a case-insensitive filesystem is irrelevant.
      final contents = checked ?? await inspectLibrary(incoming);
      if (contents == LibraryContents.empty) {
        throw UnusableLibrary("备份中没有下载索引, 无法恢复下载内容".tl);
      }
      final queueOnly = contents == LibraryContents.queue;
      if (!queueOnly) {
        final db = sqlite3.open("${incoming.path}/download.db",
            mode: OpenMode.readOnly);
        try {
          if (db.select("SELECT id FROM download LIMIT 1").isEmpty) {
            throw UnusableLibrary("备份中有无法识别的下载记录".tl);
          }
        } finally {
          db.dispose();
        }
      }
      if (queueOnly) {
        final queue = _backupQueue(incoming);
        if (queue.isEmpty || downloading.isNotEmpty || _finishing.isNotEmpty ||
            queue.any((item) => isExists(item.id))) {
          throw StateError("请在下载任务完成后进行操作".tl);
        }
        owned.retainAll({"newDownload.json"});
        names
          ..clear()
          ..add("newDownload.json");
        for (final task in queue) {
          final folder = task.directory;
          if (folder == null) continue;
          if (!isLibraryFolderName(folder) ||
              sanitizeFileName(folder) != folder ||
              FileSystemEntity.typeSync("$root/$folder", followLinks: false) !=
                  FileSystemEntityType.notFound) {
            throw UnusableLibrary("备份中有无法识别的下载记录".tl);
          }
          if (Directory("${incoming.path}/$folder").existsSync()) {
            names.add(folder);
          }
        }
      }
      final comics = [
        for (final id in queueOnly ? const <String>[] : keep)
          ..._db!.select("SELECT * FROM download WHERE id = ?", [id])
      ];
      final series = seriesNames;
      final hdPages = comics.isEmpty
          ? const <Row>[]
          : _db!.select("SELECT digest FROM hd_page").toList();
      previous.createSync();
      closed = true;
      dispose();
      await idle;
      for (final name in queueOnly ? owned : {...owned, ...names}) {
        if (moveItem("$root/$name", "${previous.path}/$name")) moved.add(name);
      }
      // The backup can use the folder of a comic that is kept for another one.
      final folders = <String, String>{};
      final assigned = <String>{};
      for (final row in comics) {
        final from = sanitizeFileName(row["directory"]);
        folders.putIfAbsent(from, () {
          final target =
              findFreeName([root, incoming.path], from, used: assigned);
          assigned.add(target.toLowerCase());
          return target;
        });
      }
      if (comics.isNotEmpty) {
        final db = sqlite3.open("${incoming.path}/download.db");
        try {
          db.execute("BEGIN");
          for (final row in comics) {
            db.execute("INSERT INTO download VALUES (?,?,?,?,?,?,?)", [
              row["id"],
              row["title"],
              row["subtitle"],
              row["time"],
              folders[sanitizeFileName(row["directory"])],
              row["size"],
              row["json"],
            ]);
            if (series[row["id"]] case final name?) {
              db.execute("INSERT INTO download_series VALUES (?,?)",
                  [row["id"], name]);
            }
          }
          for (final page in hdPages) {
            db.execute("INSERT OR IGNORE INTO hd_page VALUES (?)",
                [page["digest"]]);
          }
          db.execute("COMMIT");
        } finally {
          db.dispose();
        }
      }
      for (final name in names) {
        if (moveItem("${incoming.path}/$name", "$root/$name")) added.add(name);
      }
      for (final MapEntry(key: from, value: to) in folders.entries) {
        if (moveItem("${previous.path}/$from", "$root/$to")) {
          kept.add((from, to));
        }
      }
      await init();
      _db!.select("SELECT id FROM download LIMIT 1");
      libraryChanged();
    } catch (_) {
      await undo();
      rethrow;
    }
    return (success) async {
      if (!success) return undo();
      _changingPath = false;
      await incoming.deleteIgnoreError(recursive: true);
      for (final name in owned.intersection(moved.toSet())) {
        final item = "${previous.path}/$name";
        final isDirectory = FileSystemEntity.isDirectorySync(item);
        await (isDirectory ? Directory(item) : File(item))
            .deleteIgnoreError(recursive: true);
      }
      // Files of the user that had the same name as a new one stay there.
      await previous.deleteIgnoreError();
    };
  }

  Timer? _retryRead;
  String? queueNotice;

  @override
  Future<List<DownloadedItem>> loadAll(
      [String order = 'time', String direction = 'desc']) async {
    final items = await super.loadAll(order, direction);
    final notice = queueNotice;
    if (notice != null && App.globalContext != null) {
      queueNotice = null;
      showToast(message: notice);
    }
    return items;
  }

  // Decode separately from the file read. Invalid UTF-8 is damaged content,
  // but a sharing violation is temporary and must block all queue writes.
  void _getInfo() {
    _retryRead?.cancel();
    _retryRead = null;
    final file = File("$path/newDownload.json");
    final recovery = File("${file.path}.recovery");
    try {
      for (final input in [recovery, file]) {
        if (!input.existsSync()) continue;
        final bytes = input.readAsBytesSync();
        final loaded = <DownloadingItem>[];
        var damaged = false;
        try {
          final tasks = jsonDecode(utf8.decode(bytes))["downloading"] as List;
          for (final task in tasks) {
            try {
              loaded.add(downloadingItemFromMap(
                  task, _onFinish, _onError, _saveInfo)..restored = true);
            } catch (_) {
              damaged = true;
            }
          }
        } catch (_) {
          damaged = true;
        }
        if (damaged) {
          final saved = File('${input.path}.${DateTime.now().microsecondsSinceEpoch}.bad');
          saved.createSync(exclusive: true);
          saved.writeAsBytesSync(bytes, flush: true);
          queueNotice = '部分下载任务无法读取，原队列已保留';
          if (input == recovery && loaded.isEmpty) {
            recovery.deleteSync();
            continue;
          }
        } else if (input == recovery) {
          queueNotice = '已恢复上次未能保存的下载队列';
        }
        downloading.addAll(loaded);
        if (damaged || input == recovery) _saveInfo();
        return;
      }
      _saveInfo();
    } on FileSystemException {
      if (_changingPath) rethrow;
      queueNotice = '下载队列暂时无法读取，稍后自动重试';
      _retryRead = Timer(const Duration(seconds: 2), _retryQueue);
    }
  }

  bool _retryQueue() {
    if (_retryRead == null) return true;
    queueNotice = null;
    _getInfo();
    if (_retryRead != null) return false;
    _reconcileQueue();
    notifyListeners();
    return true;
  }

  void _reconcileQueue() {
    downloading.removeWhere(_isRecorded);
    for (final item in downloading) {
      item.finishingAt = null;
    }
  }

  Future<void> _initDb() async {
    var oldData = <String, DownloadedItem>{};
    if (!File("$path/download.db").existsSync()) {
      for (var entry in Directory(path!).listSync()) {
        if (entry is Directory) {
          var infoFile = File("${entry.path}/info.json");
          if (infoFile.existsSync()) {
            var id = entry.name;
            var json = infoFile.readAsStringSync();
            var time = infoFile.lastModifiedSync();
            var comic = _getComicFromJson(id, json, time);
            if (comic != null) {
              infoFile.deleteSync();
              var directory = comic.name;
              int i = -1;
              while (entry is Directory) {
                try {
                  entry = entry.renameX(directory);
                  break;
                } catch (e) {
                  i++;
                  if(i > 20) {
                    // it seems that the error is unrelated to the directory name
                    Log.error("IO", "Failed to rename directory: Trying rename ${entry.name} to ${comic.name}\n$e");
                    break;
                  }
                  directory = comic.name + i.toString();
                }
              }
              oldData[entry.name] = comic;
            }
          }
        }
      }
    }
    _db = sqlite3.open("$path/download.db");
    _createTable();
    try {
      recycleBin.recover();
    } catch (e) {
      Log.error('IO', 'Recycle recovery failed: $e');
    }
    try {
      _cleanupPendingDeletes();
    } catch (e) {
      Log.error('IO', 'Pending delete cleanup failed: $e');
    }
    for (var entry in oldData.entries) {
      _addToDb(entry.value, entry.key);
    }
  }

  void dispose() {
    _stopArchiveRecovery();
    SessionGate.restored.removeListener(_afterRestore);
    EhArchiveApproval.revoked.removeListener(_afterRestore);
    _waitingForRestore = false;
    _error = false;
    _runInit = false;
    _active = null;
    _DownloadDb._cache.clear();
    _downloadedFileName.clear();
    _retryRead?.cancel();
    _retryRead = null;
    queueNotice = null;
    // A new empty library also schedules a timer, but has no changes to save.
    final pendingProgress = _saveTimer != null &&
        (_finishing.isNotEmpty || downloading.isNotEmpty);
    if (_db != null && (pendingProgress || _writing != null || _writeFailed)) {
      // Keep the old queue alive until this last write, even if the pending
      // write fails after dispose. Do not reuse a blocked .tmp file.
      unawaited(_writeInfo(closing: true));
    }
    _writeFailed = false;
    _saveTimer?.cancel();
    _saveTimer = null;
    if (path != null) clearExpectedLayouts(path);
    // 仅释放资源, 不能删除未完成的下载
    _finishing.followedBy(downloading).forEach((e) => e.pause());
    // The old queue stays as it is, it may still have to be saved.
    downloading = Queue();
    _finishing = [];
    isDownloading = false;
    _db?.dispose();
    _db = null;
  }

  ///初始化下载管理器
  Future<void> init() async {
    if (_runInit) {
      _retryQueue();
      return;
    }
    _runInit = true;
    try {
      await _writing;
      await _getPath();
      _getInfo();
      await _initDb();
      _reconcileQueue();
      EhArchiveApproval.watchLogin();
      SessionGate.restored.addListener(_afterRestore);
      EhArchiveApproval.revoked.addListener(_afterRestore);
      _afterRestore();
    } catch (_) {
      _db?.dispose();
      _db = null;
      dispose();
      rethrow;
    }
  }

  /// Whether [item] had started finishing and its library record was written
  /// at or after that timestamp.
  bool _isRecorded(DownloadingItem item) {
    final startedAt = item.finishingAt;
    if (startedAt == null) return false;
    final recordedAt = _dbTime(item.id);
    return recordedAt != null && recordedAt >= startedAt;
  }

  /// Completes when nothing is written to the library any more. That can take
  /// a moment after [dispose], [pause] or [cancel].
  Future<void> get idle async {
    await _writing;
    await FolderWork.done;
  }

  /// Copy the index and the queue to [target], as they are at this moment.
  /// Returns the folders of the finished comics that no download is changing,
  /// and those of their chapters.
  Set<String> copyIndex(Directory target) {
    if (!_retryQueue()) throw FileSystemException(queueNotice ?? '下载队列暂时无法读取');
    final index = File("$path/download.db");
    if (index.existsSync()) index.copySync("${target.path}/download.db");
    final queue = File("${target.path}/newDownload.json");
    if (_db == null) {
      final saved = File("$path/newDownload.json");
      if (saved.existsSync()) saved.copySync(queue.path);
      return const {};
    }
    queue.writeAsStringSync(_encodeQueue(_finishing.followedBy(downloading)));
    final folders = {
      for (final row in _db!.select("SELECT * FROM download")) ...[
        sanitizeFileName(row["directory"]),
        for (final ep in _DownloadDb._fromRow(row)?.downloadedEps ?? const [])
          "${sanitizeFileName(row["directory"])}/${ep + 1}"
      ]
    };
    for (final item in _finishing.followedBy(downloading)) {
      // Not known before the first start, more chapters of a comic use its own.
      final folder =
          item.directory ?? (isExists(item.id) ? getDirectory(item.id) : null);
      if (folder == null) continue;
      final name = sanitizeFileName(folder);
      folders.removeWhere((e) => e == name || e.startsWith("$name/"));
    }
    // What was already missing can not get lost.
    return folders..retainWhere((e) => Directory("$path/$e").existsSync());
  }

  Timer? _saveTimer;

  /// Null if nothing is being written.
  Future<bool>? _writing;

  List<DownloadingItem>? _writeFinishing;

  bool _writeQueued = false;
  bool _writeFailed = false;

  /// Persist the resolved folder and ownership list before writing into it.
  Future<void> saveDownloadStart(DownloadingItem item) async {
    if (!downloading.any((e) => identical(item, e))) return;
    if (!await _writeInfo()) {
      throw const FileSystemException('Could not save the download queue');
    }
  }

  ///储存当前的下载队列信息, 每完成一张图片的下载调用一次
  ///
  /// 编码整个队列(包含所有图片链接)的开销很大, 因此进度更新最多每秒写入一次.
  /// 队列本身发生变化时应当使用[flush]立即写入. 丢失一秒内的进度只会重新下载几张图片.
  /// [flush]为true时返回此次是否成功写入磁盘.
  Future<bool> _saveInfo({bool flush = false}) async {
    notifyListeners();
    if (!flush) {
      _saveTimer ??= Timer(const Duration(seconds: 1), () {
        _saveTimer = null;
        _writeInfo();
      });
      return false;
    }
    _saveTimer?.cancel();
    _saveTimer = null;
    return _writeInfo();
  }

  /// 依次写入, 并且先写入临时文件, 避免中断后留下损坏的队列
  Future<bool> _writeInfo({bool closing = false}) {
    if (_retryRead != null) return Future.value(false);
    // [dispose] can replace all of them before it is written.
    final finishing = _finishing;
    final queue = downloading;
    final file = "$path${pathSep}newDownload.json";
    // 批量添加任务时, 尚未开始的写入会包含之后的变化
    if (!closing && _writeQueued && identical(_writeFinishing, finishing)) {
      return _writing!;
    }
    _writeQueued = true;
    _writeFinishing = finishing;
    late final Future<bool> current;
    current = (_writing ?? Future.value(true)).then((_) async {
      if (identical(_writing, current)) {
        _writeQueued = false;
        _writeFinishing = null;
      }
      var saved = false;
      File? reserved;
      try {
        if (closing) {
          reserved = await File('$file.${DateTime.now().microsecondsSinceEpoch}.tmp')
              .create(exclusive: true);
        }
        final temp = reserved ?? File("$file.tmp");
        await temp.writeAsString(_encodeQueue(finishing.followedBy(queue)),
            flush: true);
        try {
          await temp.rename(file);
          await File('$file.recovery').deleteIgnoreError();
        } on FileSystemException {
          if (!closing) rethrow;
          // The fully flushed snapshot can survive a locked destination.
          await temp.rename('$file.recovery');
        }
        saved = true;
      } catch (e, s) {
        LogManager.addLog(
            LogLevel.error, "IO", "Failed to save download queue\n$e\n$s");
      }
      if (!saved) await reserved?.deleteIgnoreError();
      if (identical(_writing, current)) {
        if (identical(_finishing, finishing)) _writeFailed = !saved;
        _writing = null;
      }
      return saved;
    });
    return _writing = current;
  }

  static String _encodeQueue(Iterable<DownloadingItem> queue) => jsonEncode({
        "downloading": [for (var item in queue) item.toMap()]
      });

  // A waiting archive can precede the running item. Queue order is also
  // the order saved on disk, so never rotate the queue to select a worker.
  DownloadingItem? _active;
  DownloadingItem? get currentTask => _active ?? downloading.firstOrNull;

  void moveToFirst(DownloadingItem item) {
    if (_changingPath ||
        identical(downloading.firstOrNull, item) ||
        !downloading.any((e) => identical(e, item))) {
      return;
    }
    downloading.removeWhere((e) => identical(e, item));
    downloading.addFirst(item);
    unawaited(_saveInfo(flush: true));
  }

  void _replaceQueued(DownloadingItem before, DownloadingItem after) {
    final items = [
      for (final task in downloading) identical(task, before) ? after : task,
    ];
    downloading
      ..clear()
      ..addAll(items);
    if (identical(_active, before)) _active = after;
  }

  void resolveFavorite(FavoriteDownloading task, DownloadingItem resolved) {
    if (!identical(currentTask, task)) return;
    _replaceQueued(task, resolved);
    resolved.start();
  }

  String generateId(String source, String id) {
    var comicSource = ComicSource.find(source);
    if (comicSource?.matchBriefIdReg != null) {
      id = RegExp(comicSource!.matchBriefIdReg!).firstMatch(id)!.group(1)!;
    }
    id = "$source-$id";
    return id;
  }

  /// Save the finishing mark to disk, then add [task] to the library.
  /// Put it back into the queue if any step fails.
  Future<void> _record(DownloadingItem task) async {
    final finishing = _finishing;
    void remove() => finishing.removeWhere((e) => identical(e, task));
    try {
      final dir = task.directory!;
      if (folderInUse(task)) throw StateError('Download directory in use');
      final existingTime = _dbTime(task.id);
      final now = DateTime.now().millisecondsSinceEpoch;
      final startedAt =
          existingTime != null && existingTime >= now ? existingTime + 1 : now;
      task.finishingAt = startedAt;

      var saved = false;
      for (var attempt = 0; attempt < 3; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          if (!identical(finishing, _finishing)) return;
        }
        saved = await _saveInfo(flush: true);
        if (!identical(finishing, _finishing)) return;
        if (saved) break;
      }
      if (!saved) {
        throw const FileSystemException(
            'Failed to save finishing mark to queue');
      }

      final item = await task.toDownloadedItem();
      // Released meanwhile, the saved queue still has it.
      if (!identical(finishing, _finishing)) return;
      if (task.haveEps && isExists(task.id)) {
        final current = _getComicWithDb(task.id)?.downloadedEps;
        if (current != null) {
          final added = {
            for (final ep in task.links?.keys ?? const <int>[]) ep - 1
          };
          item.downloadedEps.retainWhere((ep) =>
              current.contains(ep) ||
              (added.contains(ep) &&
                  Directory("$path/$dir/${ep + 1}").existsSync()));
        }
      }
      if (folderInUse(task)) throw StateError('Download directory in use');
      final recordedAt = max(DateTime.now().millisecondsSinceEpoch, startedAt);
      _addToDb(item, dir, DateTime.fromMillisecondsSinceEpoch(recordedAt));
      task.finishingAt = null;
      remove();
    } catch (e, s) {
      if (!identical(finishing, _finishing)) return;
      LogManager.addLog(LogLevel.error, "Download",
          "Failed to add a finished download to the library\n$e\n$s");
      task.finishingAt = null;
      remove();
      downloading.addFirst(task);
      _onError();
    }
  }

  /// Wait for finished downloads of [ids] that are not in the library yet.
  Future<void> _recorded(Set<String> ids) async {
    for (final task in _finishing.toList()) {
      if (ids.contains(task.id)) await FolderWork.of(task.path);
    }
  }

  /// Whether [_onFinish] still has to start the next download.
  var _nextWaits = false;

  bool _waitingForRestore = false;
  StreamSubscription<void>? _archiveRecovery;

  void _stopArchiveRecovery() {
    _archiveRecovery?.cancel();
    _archiveRecovery = null;
  }

  void _watchArchiveRecovery() {
    _archiveRecovery ??= AppHttpAdapter.recovered.listen((_) {
      if (_changingPath || SessionGate.isSwapping || _error) return;
      final pending = downloading
          .whereType<EhDownloadingItem>()
          .where((item) => item.statusUnknown)
          .toList();
      _stopArchiveRecovery();
      if (pending.isEmpty) return;
      // A dialog may have rechecked just one item in a paused queue.
      if (!isDownloading &&
          !downloading
              .every((item) => item is EhDownloadingItem && item.waiting)) {
        return;
      }
      for (final task in pending) {
        task.retryStatus();
      }
      // Leave any running task alone. The next selection will see the
      // re-enabled status checks without disturbing the queue's order.
      if (!isDownloading) start();
    });
  }

  void _afterRestore() {
    if (SessionGate.isSwapping) return;
    var changed = false;
    for (final task in downloading.whereType<EhDownloadingItem>()) {
      if (task.discardObsoleteApproval()) changed = true;
    }
    final first = currentTask;
    if (isDownloading &&
        (_waitingForRestore ||
            (first is EhDownloadingItem && first.needsConfirmation))) {
      first?.pause();
      _startFirst();
    }
    if (changed) {
      if (!downloading
          .whereType<EhDownloadingItem>()
          .any((e) => e.statusUnknown)) {
        _stopArchiveRecovery();
      }
      unawaited(_saveInfo(flush: true));
    }
  }

  /// An account can change after scheduling, e.g. while the cover is loading.
  /// A stale worker must never advance the queue of a different library.
  bool deferArchive(EhDownloadingItem task) {
    if (!isDownloading || !identical(currentTask, task)) return false;
    task.pause();
    if (task.statusUnknown) _watchArchiveRecovery();
    _startFirst();
    return true;
  }

  // Wait for a finishing task before selecting the next runnable item.
  void _startFirst() {
    if (_finishing.isNotEmpty) return;
    _nextWaits = false;
    _waitingForRestore = false;
    _active = null;
    for (final task in downloading) {
      if (task is EhDownloadingItem && task.awaitingUnlock) {
        if (SessionGate.isSwapping) {
          _waitingForRestore = true;
          return;
        }
        if (task.skipForNow) continue;
      }
      _active = task;
      task.start();
      notifyListeners();
      return;
    }
    isDownloading = false;
    _error = false;
    notifications.endProgress();
    notifyListeners();
  }

  ///当一个下载任务完成时, 调用此函数
  void _onFinish() async {
    final queue = downloading;
    final task = currentTask!;
    _active = null;
    queue.removeWhere((e) => identical(e, task));
    _finishing.add(task);
    _nextWaits = true;
    await FolderWork.add(task.path, _record(task));
    // The queue of another library must not be written.
    if (!identical(queue, downloading)) return;
    await _saveInfo(flush: true);
    if (!identical(queue, downloading)) return;
    StateController.findOrNull<DownloadPageLogic>()?.onDownloadFinished();
    if (downloading.isNotEmpty) {
      //清除已完成的任务, 开始下一个任务. 保存时可能已被暂停, 或已重新开始
      if (isDownloading && _nextWaits) _startFirst();
    } else {
      //标记状态为未在下载
      isDownloading = false;
      notifications.endProgress();
    }
  }

  ///暂停下载
  void pause() {
    _stopArchiveRecovery();
    isDownloading = false;
    // Empty while the last one is added to the library.
    currentTask?.pause();
    if (downloading.isNotEmpty) unawaited(_writeInfo());
  }

  ///出现错误时调用此函数
  void _onError() {
    pause();
    _error = true;
    notifications.sendNotification("下载出错".tl, "点击查看详情".tl);
    notifyListeners();
  }

  ///开始或继续下载
  void start() {
    if (_changingPath) return;
    _error = false;
    if (isDownloading) return;
    _stopArchiveRecovery();
    for (final item in downloading.whereType<EhDownloadingItem>()) {
      item.retryStatus();
    }
    isDownloading = true;
    _startFirst();
  }

  ///取消指定的下载. 取消第一个时开始下一个, 已暂停的队列保持暂停
  void cancel(String id) {
    var startNext = false;
    final current = currentTask;
    if (current != null && current.id == id) {
      startNext = isDownloading || _error;
      _error = false;
      current.stop();
      downloading.removeWhere((task) => identical(task, current));
      _active = null;
    } else {
      for (final item in downloading.where((e) => e.id == id)) {
        item.cleanCanceledFiles();
      }
      downloading.removeWhere((element) => element.id == id);
    }

    notifyListeners();

    if (downloading.isEmpty) {
      isDownloading = false;
      notifications.endProgress();
    } else if (startNext) {
      isDownloading = true;
      _startFirst();
    }
    _saveInfo(flush: true);
  }

  /// 是否已在下载队列中
  bool isQueued(String id) =>
      _finishing.followedBy(downloading).any((e) => e.id == id);

  /// Pin the database instance and each selected record for a long-running
  /// operation. A library restore may reuse a directory and even a book id.
  bool Function(String id) captureBooks(String root, Map<String, String> books) {
    final db = _db;
    if (db == null || root != path || _changingPath) return (_) => false;
    (String, int, String)? read(String id) {
      final row = db.select(
          'SELECT directory, time, json FROM download WHERE id = ?', [id]).firstOrNull;
      if (row == null || sanitizeFileName(row['directory']) != books[id]) return null;
      return (row['directory'] as String, row['time'] as int, row['json'] as String);
    }

    final before = {for (final id in books.keys) id: read(id)};
    return (id) => identical(db, _db) && path == root && !_changingPath &&
        before[id] != null && read(id) == before[id] && !isQueued(id);
  }

  /// Capture the books before the first asynchronous step of a batch.
  Future<void> Function() preparePagesReplaced(Iterable<String> ids) {
    if (_changingPath) throw StateError("请在下载任务完成后进行操作".tl);
    final db = _db!;
    final root = path!;
    final rows = [
      for (final id in ids)
        ...db.select('SELECT * FROM download WHERE id = ?', [id])
    ];
    bool current() => !_changingPath && identical(db, _db) && root == path;
    return () async {
      for (final row in rows) {
        if (!current()) return;
        final comic = _DownloadDb._fromRow(row);
        if (comic == null) continue;
        final folder = sanitizeFileName(row['directory']);
        comic.comicSize = await getFolderSize(Directory('$root/$folder'));
        if (!current()) return;
        // A removal or a replacement can race the size calculation. Never
        // insert a missing row or change the current book's directory.
        db.execute(
            'UPDATE download SET size = ?, json = ? '
            'WHERE id = ? AND directory = ? AND time = ? AND json = ?', [
          comic.comicSize, jsonEncode(comic.toJson()), row['id'],
          row['directory'], row['time'], row['json']
        ]);
      }
      if (!current()) return;
      PaintingBinding.instance.imageCache.clear();
      libraryChanged();
    };
  }

  Future<void> pagesReplaced(Iterable<String> ids) =>
      preparePagesReplaced(ids)();

  Future<DownloadedItem?> getComicOrNull(String id) async {
    return _getComicWithDb(id);
  }

  static const _pendingDeletePrefix = '.pica-del-';

  static bool _isStagedName(String name) =>
      name.startsWith(_pendingDeletePrefix) &&
      name.length > _pendingDeletePrefix.length &&
      isLibraryFolderName(name);

  /// Atomically rename [source] into a `.pica-del-*` directory at the library
  /// root after recording the intent in `pending_delete`. If renaming fails
  /// (e.g. a file is locked on Windows), cleans up the intent row and rethrows
  /// with both files and DB untouched.
  String? _stageDirectoryForDelete(String id, Directory source, String target,
      {int? ep}) {
    if (!source.existsSync()) return null;
    final stagedName =
        '$_pendingDeletePrefix${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(source)}';
    _db!.execute(
      'insert or replace into pending_delete (staged, target, id, ep) values (?, ?, ?, ?)',
      [stagedName, target, id, ep],
    );
    try {
      source.renameSync('$path/$stagedName');
      return stagedName;
    } on PathNotFoundException {
      _db!.execute('delete from pending_delete where staged = ?', [stagedName]);
      return null;
    } catch (_) {
      _db!.execute('delete from pending_delete where staged = ?', [stagedName]);
      rethrow;
    }
  }

  /// Immediately rename a staged `.pica-del-*` folder back when a DB write
  /// fails. If renaming back also fails, leave `pending_delete` for startup
  /// recovery.
  void _restoreStaged(String stagedName, String target) {
    final stagedDir = Directory('$path/$stagedName');
    final origDir = Directory('$path/$target');
    try {
      if (stagedDir.existsSync() && !origDir.existsSync()) {
        origDir.parent.createSync(recursive: true);
        stagedDir.renameSync(origDir.path);
      }
      if (!stagedDir.existsSync()) {
        _db?.execute('delete from pending_delete where staged = ?', [stagedName]);
      }
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "IO",
          "Failed to restore staged folder $stagedName to $target\n$e\n$s");
    }
  }

  /// Best-effort deletion of a staged `.pica-del-*` folder after DB update.
  /// Any failure is logged and left for startup cleanup.
  Future<void> _tryRemoveStaged(String stagedName) async {
    final stagedDir = Directory('$path/$stagedName');
    try {
      if (stagedDir.existsSync()) {
        await stagedDir.delete(recursive: true);
      }
      _db?.execute('delete from pending_delete where staged = ?', [stagedName]);
    } on PathNotFoundException {
      _db?.execute('delete from pending_delete where staged = ?', [stagedName]);
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.error, "IO", "Failed to remove staged folder $stagedName\n$e\n$s");
    }
  }

  /// Reconcile `.pica-del-*` leftovers on startup: restore the directory name
  /// if the DB record still exists, or remove the directory if the record is gone.
  void _cleanupPendingDeletes() {
    for (final row in _db!.select('select staged, target, id, ep from pending_delete')) {
      final staged = row['staged'] as String;
      final target = row['target'] as String;
      final id = row['id'] as String;
      final ep = row['ep'] as int?;
      final parts = target.split('/');
      if (!_isStagedName(staged) ||
          !isLibraryFolderName(parts.first) ||
          (ep == null
              ? parts.length != 1
              : ep < 0 || parts.length != 2 || parts.last != '${ep + 1}')) {
        continue;
      }
      final stagedDir = Directory('$path/$staged');
      final origDir = Directory('$path/$target');

      if (!stagedDir.existsSync()) {
        _db!.execute('delete from pending_delete where staged = ?', [staged]);
        continue;
      }

      final recordStillExists = ep == null
          ? isExists(id)
          : (_getComicWithDb(id)?.downloadedEps.contains(ep) ?? false);
      if (recordStillExists) {
        if (!origDir.existsSync()) {
          origDir.parent.createSync(recursive: true);
          stagedDir.renameSync(origDir.path);
        }
        if (!stagedDir.existsSync()) {
          _db!.execute('delete from pending_delete where staged = ?', [staged]);
        }
      } else {
        try {
          stagedDir.deleteSync(recursive: true);
          _db!.execute('delete from pending_delete where staged = ?', [staged]);
        } catch (e) {
          Log.error('IO', 'Failed to clean up pending delete $staged: $e');
        }
      }
    }
  }

  ///删除已下载的漫画
  Future<void> delete(List<String> ids) async {
    final targets = ids.toSet();
    if (_finishing.isNotEmpty) await _recorded(targets);
    if (_changingPath) throw StateError("请在下载任务完成后进行操作".tl);
    final activePaths = <String, Set<String>>{};
    for (final item in downloading) {
      if (targets.contains(item.id) && item.directory != null) {
        (activePaths[item.id] ??= {}).add(item.path);
      }
    }
    // Remove queued matches before canceling the current task.
    if (downloading.length > 1) {
      final first = currentTask;
      final before = downloading.length;
      downloading.removeWhere((e) {
        if (identical(e, first) || !targets.contains(e.id)) return false;
        e.pause();
        e.cleanCanceledFiles();
        return true;
      });
      if (downloading.length != before) {
        notifyListeners();
        _saveInfo(flush: true);
      }
    }
    if (currentTask case final first?
        when targets.contains(first.id)) {
      cancel(first.id);
    }

    final failed = <String, Object>{};
    for (var id in ids) {
      if (!isExists(id)) continue;
      String? staged;
      String? dirName;
      try {
        dirName = getDirectory(id);
        final folders = <String>{
          "$path/$dirName",
          ...?activePaths[id],
        };
        for (final folder in folders) {
          await FolderWork.of(folder);
        }
        if (!isExists(id)) continue;
        // 先原子改名验证未被占用, 改名成功后立即删记录, 再尽力删目录
        staged = _stageDirectoryForDelete(id, Directory("$path/$dirName"), dirName);
        _deleteFromDb(id);
        _DownloadDb._cache.remove(id);
      } catch (e, s) {
        if (staged != null && dirName != null) {
          _restoreStaged(staged, dirName);
        }
        LogManager.addLog(
            LogLevel.error, "IO", "Failed to delete comic $id\n$e\n$s");
        failed[id] = e;
        continue;
      }
      if (staged != null) {
        await _tryRemoveStaged(staged);
      }
    }
    _downloadedFileName.clear();
    if (failed.isNotEmpty) {
      if (failed.length == 1) {
        throw failed.values.first;
      }
      throw FileSystemException(
          "Failed to delete ${failed.length} comics: ${failed.values.first}");
    }
  }

  /// return error message when error, or null if success.
  Future<String?> deleteEpisode(DownloadedItem comic, int ep) async {
    if (_finishing.isNotEmpty) await _recorded({comic.id});
    if (_changingPath) return "请在下载任务完成后进行操作".tl;
    String? staged;
    String? target;
    try {
      final latest = _getComicWithDb(comic.id);
      if (latest == null) {
        return "Delete Error: comic not found";
      }
      if (latest.downloadedEps.length <= 1) {
        return "Delete Error: only one downloaded episode";
      }
      final dirName = getDirectory(comic.id);
      target = "$dirName/${ep + 1}";
      await FolderWork.of("$path/$target");
      staged = _stageDirectoryForDelete(
        comic.id,
        Directory("$path/$target"),
        target,
        ep: ep,
      );
      var size = Directory("$path/$dirName").getMBSizeSync();
      latest.downloadedEps.remove(ep);
      latest.comicSize = size;
      _addToDb(latest, latest.directory ?? dirName, latest.time);
      final toRemove = staged;
      staged = null;
      comic.downloadedEps.remove(ep);
      comic.comicSize = size;
      _downloadedFileName.clear();
      if (toRemove != null) {
        await _tryRemoveStaged(toRemove);
      }
      return null;
    } catch (e, s) {
      if (staged != null && target != null) {
        _restoreStaged(staged, target);
      }
      LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
      return e.toString();
    }
  }

  /// 获取漫画章节的长度, 适用于有章节的漫画
  Future<int> getEpLength(String id, int ep) async {
    return pageFiles(Directory("$path/${getDirectory(id)}/$ep")).length;
  }

  /// 获取漫画的长度, 适用于无章节的漫画
  Future<int> getComicLength(String id) async {
    return pageFiles(Directory("$path/${getDirectory(id)}")).length;
  }

  /// Whether the downloaded chapter [ep] has more than [length] pages. It is 0
  /// for a comic without chapters.
  bool hasPagesAfter(String id, int ep, int length) {
    final comic = _getComicWithDb(id);
    if (comic == null || ep != 0 && !comic.downloadedEps.contains(ep - 1)) {
      return false;
    }
    final folder = "$path/${getDirectory(id)}";
    return pageFiles(Directory(ep == 0 ? folder : "$folder/$ep"))
        .entries
        .any((page) => page.key >= length && page.value.lengthSync() > 0);
  }

  ///获取图片, 对于无章节的漫画, ep参数为0
  File getImage(String id, int ep, int index) {
    String downloadPath;
    if (ep == 0) {
      downloadPath = "$path/${getDirectory(id)}/";
    } else {
      downloadPath = "$path/${getDirectory(id)}/$ep/";
    }
    return pageFiles(Directory(downloadPath))[index] ??
        (throw Exception("File not found"));
  }

  Future<File> getImageAsync(String id, int ep, int index) async {
    String downloadPath;
    if (ep == 0) {
      downloadPath = "$path/${getDirectory(id)}/";
    } else {
      downloadPath = "$path/${getDirectory(id)}/$ep/";
    }
    var fileName  = _downloadedFileName[(id, ep, index)];
    if(fileName != null) {
      var file = File(downloadPath + fileName);
      if(await file.exists()) return file;
    }
    var pages = pageFiles(Directory(downloadPath));
    for (var MapEntry(key: i, value: file) in pages.entries) {
      if(_downloadedFileName.length > 2000) {
        _downloadedFileName.remove(_downloadedFileName.keys.first);
      }
      _downloadedFileName[(id, ep, i)] = file.name;
    }
    return pages[index] ?? (throw Exception("File not found"));
  }

  static final _downloadedFileName = <(String, int, int), String>{};

  ///获取封面, 所有漫画源通用
  File getCover(String id) {
    return File("$path/${getDirectory(id)}/cover.jpg");
  }
}

DownloadingItem downloadingItemFromMap(
    Map<String, dynamic> map,
    void Function() whenFinish,
    void Function() whenError,
    Future<void> Function() updateInfo) {
  switch (map["type"]) {
    case 0:
      return PicDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 1:
      return EhDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 2:
      return JmDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 3:
      return HitomiDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 4:
      return DownloadingHtComic.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 5:
      return NhentaiDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 6:
      return CustomDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 7:
      return FavoriteDownloading.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    default:
      throw UnimplementedError();
  }
}

extension AddDownloadExt on DownloadManager {
  void _enqueue(DownloadingItem item) {
    if (_changingPath) throw StateError("请在下载任务完成后进行操作".tl);
    if (!_retryQueue()) {
      _onError();
      return;
    }
    // Already complete, only more chapters can be added.
    if (!item.haveEps && _finishing.contains(item)) return;
    downloading.addLast(item);
    _startQueue();
  }

  void _startQueue() {
    _saveInfo(flush: true);
    if (!isDownloading) start();
  }

  ///添加哔咔漫画下载
  void addPicDownload(ComicItem comic, List<int> downloadEps) {
    _enqueue(PicDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, comic.id));
  }

  EhDownloadingItem? waitingEhArchive(String id) => downloading
      .whereType<EhDownloadingItem>()
      .where((task) => task.id == id && task.waiting)
      .firstOrNull;

  Future<ArchiveCheck?> recheckEhArchive(EhDownloadingItem pending) async {
    if (_changingPath || !identical(waitingEhArchive(pending.id), pending)) {
      return null;
    }
    final result = await pending.checkSubmitted();
    if (_changingPath || !downloading.any((task) => identical(task, pending))) {
      return null;
    }
    if (pending.statusUnknown) _watchArchiveRecovery();
    notifyListeners();
    return result;
  }

  bool confirmEhArchive(EhDownloadingItem pending, Gallery gallery, int type,
      {String? link}) {
    if (_changingPath ||
        SessionGate.isSwapping ||
        !identical(waitingEhArchive(pending.id), pending)) {
      return false;
    }
    final replacement = pending.reconfirmed(gallery, type, link: link);
    if (replacement == null) return false;
    _replaceQueued(pending, replacement);
    _startQueue();
    return true;
  }

  ///添加E-Hentai下载
  void addEhDownload(Gallery gallery, [int type = 0, String? link]) {
    final id = getGalleryId(gallery.link);
    _enqueue(EhDownloadingItem(
        gallery, _onFinish, _onError, _saveInfo, id, type,
        downloadLink: link));
  }

  ///添加禁漫下载
  void addJmDownload(JmComicInfo comic, List<int> downloadEps) {
    _enqueue(JmDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, "jm${comic.id}"));
  }

  ///添加Hitomi下载
  void addHitomiDownload(HitomiComic comic, String cover, String link) {
    final id = "hitomi${comic.id}";
    _enqueue(HitomiDownloadingItem(
        comic, cover, link, _onFinish, _onError, _saveInfo, id));
  }

  ///添加绅士漫画下载
  void addHtDownload(HtComicInfo comic) {
    final id = "Ht${comic.id}";
    _enqueue(DownloadingHtComic(comic, _onFinish, _onError, _saveInfo, id));
  }

  void addNhentaiDownload(NhentaiComic comic) {
    final id = "nhentai${comic.id}";
    _enqueue(
        NhentaiDownloadingItem(comic, _onFinish, _onError, _saveInfo, id));
  }

  void addCustomDownload(ComicInfoData comic, List<int> downloadEps) {
    var id = generateId(comic.sourceKey, comic.comicId);
    _enqueue(CustomDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, id));
  }

  void addFavoriteDownload(FavoriteItem comic) {
    var id = switch (comic.type.key) {
      0 => comic.target,
      1 => getGalleryId(comic.target),
      2 => "jm${comic.target}",
      3 => "hitomi${RegExp(r"\d+(?=\.html)").firstMatch(comic.target)![0]!}",
      4 => "Ht${comic.target}",
      6 => "nhentai${comic.target}",
      _ => generateId(comic.type.comicSource.key, comic.target)
    };
    _enqueue(FavoriteDownloading(comic, _onFinish, _onError, _saveInfo, id));
  }
}

DownloadedItem? _getComicFromJson(String id, String json, DateTime time, [String? directory]) {
  DownloadedItem comic;
  try {
    if (id.contains('-')) {
      comic = CustomDownloadedItem.fromJson(jsonDecode(json));
    } else if (id.startsWith("jm")) {
      comic = DownloadedJmComic.fromMap(jsonDecode(json));
    } else if (id.startsWith("hitomi")) {
      comic = DownloadedHitomiComic.fromMap(jsonDecode(json));
    } else if (id.startsWith("nhentai")) {
      comic = NhentaiDownloadedComic.fromJson(jsonDecode(json));
    } else if (id.startsWith("Ht")) {
      comic = DownloadedHtComic.fromJson(jsonDecode(json));
    } else if (id.isNum) {
      comic = DownloadedGallery.fromJson(jsonDecode(json));
    } else {
      comic = DownloadedComic.fromJson(jsonDecode(json));
    }
    comic.time = time;
    comic.directory = directory;
    return comic;
  } catch (e, s) {
    LogManager.addLog(
        LogLevel.error, "IO", "Failed to get a downloaded comic info:\n$e\n$s");
    return null;
  }
}

abstract mixin class _DownloadDb {
  Database? get _db;

  void _createTable() {
    _db!.execute('''
      create table if not exists download (
        id text primary key,
        title text,
        subtitle text,
        time int,
        directory text,
        size int,
        json text
      )
    ''');
    // 用户手动指定的系列, name为空表示不参与自动合并
    _db!.execute('''
      create table if not exists download_series (
        id text primary key,
        name text not null
      )
    ''');
    // 已替换为高清版本的图片的sha256
    _db!.execute('''
      create table if not exists hd_page (
        digest text primary key
      ) without rowid
    ''');
    // 正在删除的临时目录记录, 供重启后恢复或清理
    _db!.execute('''
      create table if not exists pending_delete (
        staged text primary key,
        target text not null,
        id text not null,
        ep int
      )
    ''');
  }

  Map<String, String> get seriesNames => {
        for (var row in _db!.select('select id, name from download_series'))
          row['id'] as String: row['name'] as String
      };

  /// [name]为null时恢复自动识别, 为空字符串时保持独立
  void setSeries(Iterable<String> ids, String? name) {
    for (var id in ids) {
      if (name == null) {
        _db!.execute('delete from download_series where id = ?', [id]);
      } else {
        _db!.execute(
            'insert or replace into download_series values (?, ?)', [id, name]);
      }
    }
  }

  bool isHdPage(String digest) => _db!.select(
      'select 1 from hd_page where digest = ?', [digest]).isNotEmpty;

  void markHdPage(String digest) =>
      _db!.execute('insert or ignore into hd_page values (?)', [digest]);

  void _addToDb(DownloadedItem item, String directory, [DateTime? time]) {
    _db!.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      item.id,
      item.name,
      item.subTitle,
      (time ?? DateTime.now()).millisecondsSinceEpoch,
      directory,
      item.comicSize,
      jsonEncode(item.toJson()),
    ]);
  }

  bool isExists(String id) {
    var result = _db!.select('''
      select id from download
      where id = ?
    ''', [id]);
    return result.isNotEmpty;
  }

  int? _dbTime(String id) {
    if (_db == null) return null;
    final result = _db!.select('''
      select time from download
      where id = ?
    ''', [id]);
    if (result.isEmpty) return null;
    final time = result.first['time'];
    return time is int ? time : null;
  }

  void _deleteFromDb(String id) {
    _db!.execute('BEGIN IMMEDIATE');
    try {
      _db!.execute('''
        delete from download
        where id = ?
      ''', [id]);
      setSeries([id], null);
      _db!.execute('COMMIT');
    } catch (_) {
      _db!.execute('ROLLBACK');
      rethrow;
    }
  }

  DownloadedItem? _getComicWithDb(String id) {
    var result = _db!.select('''
      select * from download
      where id = ?
    ''', [id]);
    if (result.isEmpty) return null;
    var data = result.first;
    return _getComicFromJson(
      data['id'],
      data['json'],
      DateTime.fromMillisecondsSinceEpoch(data['time']),
      data['directory'],
    );
  }

  int get total {
    var result = _db!.select('''
      select count(*) from download
    ''');
    return result.first['count(*)'];
  }

  /// order: time, title, subtitle, size
  List<DownloadedItem> getAll(
      [String order = 'time', String direction = 'desc']) {
    var result = _db!.select('''
      select * from download
      order by $order $direction
    ''');
    return result.map(_fromRow).whereType<DownloadedItem>().toList();
  }

  /// 损坏的记录返回null, 避免影响其它漫画
  static DownloadedItem? _fromRow(Row e) => _getComicFromJson(e['id'],
      e['json'], DateTime.fromMillisecondsSinceEpoch(e['time']), e['directory']);

  /// 与[getAll]相同, 但解析大量记录时会定期让出主线程, 避免界面卡顿
  Future<List<DownloadedItem>> loadAll(
      [String order = 'time', String direction = 'desc']) async {
    var rows = _db!.select('''
      select * from download
      order by $order $direction
    ''');
    var res = <DownloadedItem>[];
    var watch = Stopwatch()..start();
    for (var row in rows) {
      var comic = _fromRow(row);
      if (comic != null) res.add(comic);
      if (watch.elapsedMilliseconds > 6) {
        await Future.delayed(Duration.zero);
        watch.reset();
      }
    }
    return res;
  }

  static final _cache = <String, String>{};

  String getDirectory(String id) {
    var directory = _cache[id];
    if(directory == null) {
      var result = _db!.select('''
      select directory from download
      where id = ?
    ''', [id]);
      directory = result.first['directory'];
      directory = _findAccurateDirectory(directory!);
      if(_cache.length > 2000) {
        _cache.remove(_cache.keys.first);
      }
      _cache[id] = directory;
    }
    return directory;
  }

  String _findAccurateDirectory(String directory) {
    return sanitizeFileName(directory);
  }
}
