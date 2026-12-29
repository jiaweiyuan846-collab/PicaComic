import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/file_type.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/page_files.dart';
import 'package:pica_comic/tools/translations.dart';

import '../base.dart';
import 'app_dio.dart';
import 'download.dart';

abstract class DownloadedItem {
  ///漫画源
  DownloadType get type;

  ///漫画名
  String get name;

  ///章节
  List<String> get eps;

  ///已下载的章节
  List<int> get downloadedEps;

  ///标识符
  String get id;

  ///副标题, 通常为作者
  String get subTitle;

  ///大小
  double? get comicSize;

  ///下载的时间
  DateTime? time;

  /// tags
  List<String> get tags;

  /// How many pages a comic without chapters has according to its source.
  /// Null if the source did not tell.
  int? get pageCount => null;

  Map<String, dynamic> toJson();

  set comicSize(double? value);

  String? directory;
}

enum DownloadType {
  picacg,
  ehentai,
  jm,
  hitomi,
  htmanga,
  nhentai,
  other,
  favorite;

  ComicType toComicType() => switch (this) {
        picacg => ComicType.picacg,
        ehentai => ComicType.ehentai,
        jm => ComicType.jm,
        hitomi => ComicType.hitomi,
        htmanga => ComicType.htManga,
        nhentai => ComicType.nhentai,
        other => ComicType.other,
        favorite => ComicType.other,
      };
}

typedef DownloadProgressCallback = void Function();

typedef DownloadProgressCallbackAsync = Future<void> Function();

/// What is still written to or removed from the folders of downloads. That goes
/// on for a moment after a download was paused or canceled.
abstract final class FolderWork {
  static final _running = <Object, (String, Future<void>)>{};

  static Future<T> add<T>(String folder, Future<T> work) {
    final key = Object();
    void remove([_]) => _running.remove(key);
    // Already removed when this completes.
    _running[key] = (folder, work.then<void>(remove, onError: remove));
    return work;
  }

  /// Completes when everything that goes on in [folder] now has ended.
  static Future<void> of(String folder) => Future.wait([
        for (final (path, work) in _running.values)
          if (path == folder || path.startsWith('$folder/')) work
      ]);

  /// Completes when nothing goes on in any folder.
  static Future<void> get done async {
    while (_running.isNotEmpty) {
      await Future.wait([for (final (_, work) in _running.values) work]);
    }
  }
}

typedef _Page = ({String path, int size, int modified});

_Page _snapshot(File file) {
  final stat = file.statSync();
  return (path: file.path, size: stat.size, modified: stat.modified.microsecondsSinceEpoch);
}

abstract class DownloadingItem with _TransferSpeedMixin {
  ///完成时调用
  final DownloadProgressCallback? onFinish;

  ///出现错误时调用
  final DownloadProgressCallback? onError;

  ///更新下载信息
  final DownloadProgressCallbackAsync? updateInfo;

  ///标识符, 对于哔咔和eh, 直接使用其提供的漫画id, 禁漫开头加jm, hitomi开头加hitomi
  final String id;

  ///类型
  DownloadType type;

  /// run function start will cause this increasing by 1
  ///
  /// this is used for preventing running multiple downloading function at the same time
  int _runtimeKey = 0;

  /// Changes when it is started, paused or stopped.
  @protected
  int get currentRun => _runtimeKey;

  int _retryTimes = 0;

  String? directory;

  bool restored = false;
  // Relative names only. On cancellation we enumerate real files and match
  // their stamps, never interpret names supplied by a queue as paths.
  final _created = <String, List<int>>{};

  bool _firstPageSaved = false;

  void trackCreatedFile(File file, {File? pending}) {
    final root = path.replaceAll('\\', '/');
    final filename = file.path.replaceAll('\\', '/');
    if (!filename.startsWith('$root/')) return;
    final entry = _snapshot(pending ?? file);
    final name = filename.substring(root.length + 1);
    _created[name] = [entry.size, entry.modified];
  }

  // On each start, publish the first new page only after the queue has
  // recorded it. A rename preserves the temporary file's stamp.
  Future<void> _trackPage(File file, File pending) async {
    trackCreatedFile(file, pending: pending);
    if (!_firstPageSaved) {
      await downloadManager.saveDownloadStart(this);
      _firstPageSaved = true;
    }
  }

  // Archive pages will keep their timestamps when renamed into the book.
  Future<void> trackArchivePages(Map<String, List<int>> pages) async {
    _created.addAll(pages);
    await downloadManager.saveDownloadStart(this);
  }

  /// Timestamp (ms since epoch) recorded when this task started finishing.
  /// Saved to the queue before writing to the database so startup dedup only
  /// removes tasks whose DB record was written at or after this mark.
  int? finishingAt;

  String get path {
    var downloadPath = DownloadManager().path!;
    return "$downloadPath/$directory";
  }

  /// headers for downloading cover
  Map<String, String> get headers => {};

  int _downloadedNum = 0;

  int _downloadingEp = 0;

  /// index of downloading episode
  ///
  /// Attention, this is used for array indexing, so it starts with 0
  int get downloadingEp => _downloadingEp;

  int index = 0;

  /// all image urls
  Map<int, List<String>>? links;

  int get allowedLoadingNumber => int.tryParse(appdata.settings[79]) ?? 6;

  DownloadingItem(this.onFinish, this.onError, this.updateInfo, this.id,
      {required this.type});

  Future<void> downloadCover() async {
    if (cover.trim().isEmpty) return;
    var file = File("$path/cover.jpg");
    var run = currentRun;
    if (file.existsSync()) {
      try {
        final existing = await file.readAsBytes();
        if (run != currentRun) return;
        if (await isUsableImage(existing)) return;
      } catch (_) {
        if (run != currentRun) return;
      }
      await file.deleteIgnoreError();
    }
    final Response<Uint8List> res;
    final dio = logDio();
    try {
      // logDio limits connection and idle time. A slow response can still
      // make progress beyond a fixed wall-clock deadline.
      res = await dio.get<Uint8List>(cover,
          options: Options(responseType: ResponseType.bytes, headers: headers));
    } on DioException catch (e) {
      LogManager.addLog(LogLevel.warning, "Download",
          "There is no cover (${e.response?.statusCode ?? e.type.name})");
      return;
    } finally {
      dio.close(force: true);
    }
    // The folder of a canceled download must not be created again.
    if (run != currentRun) return;
    final data = res.data;
    if (data == null || !await isUsableImage(data)) {
      LogManager.addLog(
          LogLevel.warning, "Download", "Invalid cover image");
      return;
    }
    if (run != currentRun) return;
    file.parent.createSync(recursive: true);
    final existed = file.existsSync();
    file.replaceSync(data);
    if (!existed) trackCreatedFile(file);
  }

  /// retry when error
  Future<void> retry() async {
    _retryTimes++;
    if (_retryTimes > 4) {
      onError?.call();
      _retryTimes = 0;
    } else {
      var currentKey = _runtimeKey;
      await Future.delayed(Duration(seconds: 2 << _retryTimes));
      // paused, stopped or restarted while waiting
      if (currentKey != _runtimeKey) return;
      start();
    }
  }

  @mustCallSuper
  Future<void> onStart() async {
    if (directory == null) {
      if(DownloadManager().isExists(id)) {
        directory = DownloadManager().getDirectory(id);
      } else {
      directory = findValidDirectoryName(DownloadManager().path!, title);
      Directory(path).createSync(recursive: true);
      }
    }
    // It may have been canceled and added again, or paused and continued.
    await FolderWork.of(path);
    if (downloadManager.folderInUse(this)) {
      throw StateError('Download directory in use');
    }
    await downloadManager.saveDownloadStart(this);
  }

  final _downloading = <(int, int), _ImageDownloadWrapper>{};
  Map<int, _Page> _existingPages = const {};

  /// The complete pages of each chapter. The saved progress can be ahead of
  /// the files, so only trust the files.
  ///
  /// Pages that are cut off stay there until they are downloaded again. What
  /// an interrupted write of this app left is removed.
  Future<Map<int, Map<int, _Page>>> _pagesOnDisk() async {
    final root = path;
    final chapters = haveEps;
    final episodes = links!.keys.toList();
    final pages = {for (final ep in episodes) ep: <int, _Page>{}};
    final files = await Isolate.run(() {
      final files = <(int, int, _Page)>[];
      final temporary = RegExp(r'^\.\d+-\d+\.part$');
      for (final ep in episodes) {
        final dir = Directory(chapters ? '$root/$ep' : root);
        if (!dir.existsSync()) continue;
        final entries = dir.listSync(followLinks: false).whereType<File>();
        for (final file in entries) {
          if (!temporary.hasMatch(file.name)) continue;
          try {
            file.deleteSync();
          } catch (_) {
            // A canceled task is still writing it, and removes it itself.
          }
        }
        for (final MapEntry(key: page, value: file) in selectPages(entries).entries) {
          files.add((ep, page, _snapshot(file)));
        }
      }
      return files;
    });
    for (final (ep, page, file) in files) {
      if (await isUsableImage(await File(file.path).readAsBytes())) {
        pages[ep]![page] = file;
      }
    }
    return pages;
  }

  void _addDownloading(String link, int ep, int index) {
    final key = _runtimeKey;
    var downloadTo = '';
    var basename = '';
    if (haveEps) {
      downloadTo = "$path/$ep";
      basename = index.toString();
    } else {
      downloadTo = path;
      basename = index.toString();
    }
    if (_downloading[(ep, index)] == null ||
        _downloading[(ep, index)]!.error != null) {
      _downloading[(ep, index)] = _ImageDownloadWrapper(
        downloadImage(link),
        downloadTo,
        basename,
        _trackPage,
        onData,
        () {
          if (key != _runtimeKey) return;
          updateInfo?.call();
          _scheduleTasks(ep, this.index);
        },
      );
    }
  }

  void _scheduleTasks(int ep, int index) {
    var urls = links![ep]!;
    int downloading = 0;
    for (int i = index; i < urls.length; i++) {
      if (_existingPages.containsKey(i)) continue;
      var task = _downloading[(ep, i)];
      if (task == null || task.error != null) {
        _addDownloading(urls[i], ep, i);
        downloading++;
      } else if (!task.isFinished) {
        downloading++;
      }
      if (downloading >= allowedLoadingNumber) {
        break;
      }
    }
  }

  /// begin or continue downloading
  void start() async {
    _runtimeKey++;
    var currentKey = _runtimeKey;
    try {
      await onStart();
      if (_runtimeKey != currentKey) return;
      notifications.sendProgressNotification(downloadedPages, totalPages,
          "下载中".tl, "${downloadManager.downloading.length} Tasks");

      // get image links and cover
      links ??= await getLinks();
      if (_runtimeKey != currentKey) return;
      await downloadCover();
      if (_runtimeKey != currentKey) return;
      final existing = await FolderWork.add(path, _pagesOnDisk());
      if (_runtimeKey != currentKey) return;
      _stopAllTasks();
      _downloading.clear();
      _firstPageSaved = false;
      _downloadingEp = index = _downloadedNum = 0;
      if (totalPages == 0 || links!.values.any((urls) => urls.isEmpty)) {
        links = null; // get them again when retrying
        throw Exception('Missing image links');
      }
      runRecorder();

      // download images
      while (_downloadingEp < links!.length && currentKey == _runtimeKey) {
        int ep = links!.keys.elementAt(_downloadingEp);
        var urls = links![ep]!;
        _existingPages = existing[ep]!;
        while (index < urls.length && currentKey == _runtimeKey) {
          if (_existingPages.containsKey(index)) {
            index++;
            _downloadedNum++;
            continue;
          }
          notifications.sendProgressNotification(downloadedPages, totalPages,
              "下载中".tl, "${downloadManager.downloading.length} Tasks");
          _scheduleTasks(ep, index);
          if (currentKey != _runtimeKey) return;
          var task = _downloading[(ep, index)];
          if (task == null) {
            throw Exception("Task not started");
          }
          await task.wait();
          if (currentKey != _runtimeKey) return;
          if (task.error != null) {
            throw task.error!;
          }
          if (!task.isFinished) {
            throw Exception("Task not finished");
          }
          _existingPages[index] = task.saved!;
          _downloading.remove((ep, index));
          index++;
          _downloadedNum++;
          await updateInfo?.call();
        }
        if (currentKey != _runtimeKey) return;
        index = 0;
        _downloadingEp++;
        await updateInfo?.call();
      }

      // finish downloading
      if (currentKey != _runtimeKey) return;
      // Both resumed and newly written pages have already been decoded.
      // Check their file stamps without listing or decoding the book again.
      final pages = existing.values.expand((ep) => ep.values).toList();
      await FolderWork.add(path, Isolate.run(() {
        for (final page in pages) {
          if (_snapshot(File(page.path)) != page) {
            throw const FileSystemException('Downloaded page changed');
          }
        }
      }));
      if (currentKey != _runtimeKey ||
          !identical(DownloadManager().downloading.firstOrNull, this)) {
        return;
      }
      for (final entry in links!.entries) {
        for (int i = 0; i < entry.value.length; i++) {
          if (!existing[entry.key]!.containsKey(i)) {
            throw Exception('Missing page ${entry.key}/$i');
          }
        }
      }
      stopRecorder();
      onFinish?.call();
      _stopAllTasks();
    } catch (e, s) {
      if (currentKey != _runtimeKey) return;
      _stopAllTasks();
      stopRecorder();
      LogManager.addLog(LogLevel.error, "Download", "$e\n$s");
      retry();
    }
  }

  void _stopAllTasks() {
    var shouldRemove = <(int, int)>[];
    for(var entry in _downloading.entries) {
      if(!entry.value.isFinished) {
        entry.value.cancel();
        shouldRemove.add(entry.key);
      }
    }
    for(var key in shouldRemove) {
      _downloading.remove(key);
    }
  }

  /// pause downloading
  void pause() {
    _runtimeKey++;
    stopRecorder();
    notifications.endProgress();
    _stopAllTasks();
    ImageManager.clearTasks();
  }

  /// stop downloading
  void stop() {
    _runtimeKey++;
    stopRecorder();
    _stopAllTasks();
    notifications.endProgress();
    if (directory == null) return; // It was never started.
    cleanCanceledFiles();
  }

  bool isArchivePart(String name) => false;

  void cleanCanceledFiles() {
    if (directory == null) return;
    final folder = path;
    FolderWork.add(folder, _removeFolders(folder));
  }

  Future<void> _removeFolders(String root) async {
    final queue = downloadManager.downloading;
    await FolderWork.of(root);
    if (!identical(queue, downloadManager.downloading) ||
        downloadManager.folderInUse(this, cleaning: true)) {
      return;
    }
    final recorded = downloadManager.isExists(id);
    final comic = recorded ? await downloadManager.getComicOrNull(id) : null;
    if (recorded && comic == null) return;
    if (!identical(queue, downloadManager.downloading) ||
        downloadManager.folderInUse(this, cleaning: true)) {
      return;
    }
    if (FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    final chapters = <int>{...?links?.keys};
    for (final name in _created.keys) {
      final slash = name.indexOf('/');
      if (slash > 0) chapters.add(int.tryParse(name.substring(0, slash)) ?? 0);
    }
    for (final ep in [
      for (final ep in chapters)
        if (ep > 0 && !(comic?.downloadedEps.contains(ep - 1) ?? false)) ep,
      if (!recorded) 0,
    ]) {
      final prefix = ep == 0 ? '' : '$ep/';
      final folder = ep == 0 ? root : '$root/$ep';
      try {
        final dir = Directory(folder);
        if (FileSystemEntity.typeSync(folder, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        for (final file in dir.listSync(followLinks: false).whereType<File>()) {
          final name = file.name;
          if (pageNumber(name) == null &&
              !(prefix.isEmpty && (name == 'cover.jpg' || isArchivePart(name)))) {
            continue;
          }
          final saved = _created['$prefix$name'];
          if (saved == null) continue;
          final now = _snapshot(file);
          if (saved[0] == now.size && saved[1] == now.modified) {
            file.deleteSync();
          }
        }
        if (dir.listSync(followLinks: false).isEmpty) dir.deleteSync();
      } on FileSystemException catch (e) {
        LogManager.addLog(LogLevel.error, "IO",
            "Failed to remove a canceled download: ${e.osError?.errorCode}");
      }
    }
  }

  Map<String, dynamic> toBaseMap() {
    Map<String, List<String>>? convertedData;
    if (links != null) {
      convertedData = {};
      links!.forEach((key, value) {
        convertedData![key.toString()] = value;
      });
    }

    return {
      "id": id,
      "type": type.index,
      "_downloadedNum": _downloadedNum,
      "_downloadingEp": _downloadingEp,
      "index": index,
      "links": convertedData,
      "directory": directory,
      "created": _created,
      if (finishingAt != null) "finishingAt": finishingAt,
    };
  }

  Map<String, dynamic> toMap();

  DownloadingItem.fromMap(
      Map<String, dynamic> map, this.onFinish, this.onError, this.updateInfo)
      : id = map["id"],
        type = DownloadType.values[map["type"]],
        _downloadedNum = map["_downloadedNum"],
        _downloadingEp = map["_downloadingEp"],
        index = map["index"],
        links = null {
    var data = map["links"] as Map<String, dynamic>?;
    if (data != null) {
      links = {};
      data.forEach((key, value) {
        links![int.parse(key)] = List<String>.from(value);
      });
    }
    directory = map["directory"];
    if (directory != null && !isLibraryFolderName(directory!)) {
      throw const FormatException("Invalid download folder");
    }
    if (map['created'] case Map<String, dynamic> created) {
      for (final entry in created.entries) {
        if (entry.value case [int size, int modified]) {
          _created[entry.key] = [size, modified];
        }
      }
    }
    final finishing = map["finishingAt"];
    finishingAt = finishing is int ? finishing : null;
  }

  /// get all image links
  ///
  /// key - episode number(starts with 1), value - image links in this episode
  ///
  /// if platform don't have episode, this only have one key: 0.
  Future<Map<int, List<String>>> getLinks();

  /// whether this platform have episode
  bool get haveEps =>
      type != DownloadType.ehentai &&
      type != DownloadType.hitomi &&
      type != DownloadType.htmanga &&
      type != DownloadType.nhentai;

  Stream<DownloadProgress> downloadImage(String link);

  ///获取封面链接
  String get cover;

  ///总共的图片数量
  int get totalPages => links?.totalLength ?? 0;

  ///已下载的图片数量
  int get downloadedPages => _downloadedNum;

  ///标题
  String get title;

  @override
  bool operator ==(Object other) {
    if (other is DownloadingItem) {
      return id == other.id;
    } else {
      return false;
    }
  }

  @override
  int get hashCode => id.hashCode;

  FutureOr<DownloadedItem> toDownloadedItem();

  @override
  String toString() {
    return "$id: $downloadedPages/$totalPages";
  }
}

class _ImageDownloadWrapper {
  final Stream<DownloadProgress> stream;

  final String path;

  final String fileBaseName;
  final Future<void> Function(File, File) beforeCreate;

  final void Function(int length)? onReceiveData;

  final void Function()? onFinished;

  Object? error;

  bool isFinished = false;
  _Page? saved;

  bool _canceled = false;

  void cancel() {
    _canceled = true;
  }

  _ImageDownloadWrapper(
    this.stream,
    this.path,
    this.fileBaseName,
    this.beforeCreate,
    this.onReceiveData,
    this.onFinished,
  ) {
    listen();
  }

  void listen() async {
    try {
      var last = 0;
      await for (var progress in stream) {
        if(_canceled) {
          for (var c in completers) {
            c.complete(this);
          }
          return;
        }
        onReceiveData?.call(progress.currentBytes - last);
        last = progress.currentBytes;
        if (progress.finished) {
          var data = progress.data ?? await progress.getFile().readAsBytes();
          if (!await isUsableImage(data)) {
            // Otherwise the cache would return the same data again.
            await File(progress.savePath).deleteIgnoreError();
            throw Exception('Not a complete image');
          }
          // Nothing may be created after it was canceled.
          if (_canceled) break;
          isFinished = await FolderWork.add(path, _save(data));
          if (!isFinished) break;
        }
      }
    } catch (e) {
      error = e;
    }
    if (!isFinished && error == null) {
      error = Exception("Failed to download image");
    }
    if (!_canceled && isFinished) onFinished?.call();
    for (var c in completers) {
      c.complete(this);
    }
  }

  /// Returns whether it was saved, not if it was canceled meanwhile.
  Future<bool> _save(Uint8List data) async {
    final type = detectFileType(data);
    final file = File("$path/$fileBaseName${type.ext}");
    await file.parent.create(recursive: true);
    final temp = File('$path/.$fileBaseName-${identityHashCode(this)}.part');
    if (_canceled) return false;
    try {
      await temp.writeAsBytes(data, flush: true);
      if (_canceled) return false;
      if (!file.existsSync()) {
        await beforeCreate(file, temp);
        if (_canceled) return false;
        if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw const FileSystemException('Page appeared during download');
        }
      }
      temp.renameSync(file.path);
      saved = _snapshot(file);
      await _removeOther(file);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
    return true;
  }

  /// A damaged older version of the page can have a different type.
  Future<void> _removeOther(File page) async {
    await for (final file in page.parent.list(followLinks: false)) {
      if (file is File &&
          file.name != page.name &&
          pageNumber(file.name)?.toString() == fileBaseName) {
        await file.deleteIgnoreError();
      }
    }
  }

  var completers = <Completer<_ImageDownloadWrapper>>[];

  Future<_ImageDownloadWrapper> wait() {
    if (isFinished || error != null) {
      return Future.value(this);
    }
    var completer = Completer<_ImageDownloadWrapper>();
    completers.add(completer);
    return completer.future;
  }
}

abstract mixin class _TransferSpeedMixin {
  int _bytesSinceLastSecond = 0;

  int _currentSpeed = 0;

  int get currentSpeed => _currentSpeed;

  Timer? timer;

  void onData(int length) {
    if (timer == null) return;
    _bytesSinceLastSecond += length;
  }

  void onNextSecond(Timer t) {
    _currentSpeed = _bytesSinceLastSecond;
    _bytesSinceLastSecond = 0;
    DownloadManager().notifyListeners();
  }

  void runRecorder() {
    if (timer != null) {
      timer!.cancel();
    }
    timer = Timer.periodic(const Duration(seconds: 1), onNextSecond);
  }

  void stopRecorder() {
    timer?.cancel();
    timer = null;
  }
}
