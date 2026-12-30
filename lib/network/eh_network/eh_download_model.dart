import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'package:pica_comic/base.dart';
import 'archive_approval.dart';
import 'package:pica_comic/foundation/session_gate.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/file_downloader.dart';
import 'package:pica_comic/network/http_client.dart';
import 'package:pica_comic/tools/file_type.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/page_files.dart';
import 'package:pica_comic/tools/zip_check.dart';
import 'dart:io';
import '../../tools/io_tools.dart';
import '../download.dart';
import 'eh_main_network.dart';
import 'get_gallery_id.dart';

class DownloadedGallery extends DownloadedItem{
  Gallery gallery;
  double? size;
  DownloadedGallery(this.gallery,this.size);

  @override
  Map<String, dynamic> toJson()=>{
    "gallery": gallery.toJson(),
    "size": size
  };
  DownloadedGallery.fromJson(Map<String, dynamic> map):
        gallery = Gallery.fromJson(map["gallery"]),
        size = map["size"];

  @override
  DownloadType get type => DownloadType.ehentai;

  @override
  List<int> get downloadedEps => [0];

  @override
  List<String> get eps => ["EP 1"];

  @override
  int? get pageCount => int.tryParse(gallery.maxPage);

  @override
  String get name {
    if(appdata.settings[78] == "1"){
      return gallery.subTitle ?? gallery.title;
    } else {
      return gallery.title;
    }
  }

  @override
  String get id => getGalleryId(gallery.link);

  @override
  String get subTitle => gallery.uploader;

  @override
  double? get comicSize => size;

  @override
  set comicSize(double? value) {
    size = value;
  }

  List<String> _getTags(){
    var res = <String>[];
    gallery.tags.forEach((key, value) => value.forEach((element) => res.add(element)));
    return res;
  }

  @override
  List<String> get tags => _getTags();
}

///e-hentai的下载进程模型
class EhDownloadingItem extends DownloadingItem{
  EhDownloadingItem(
      this.gallery,
      super.whenFinish,
      super.onError,
      super.updateInfo,
      super.id,
      this.downloadType,
      {super.type = DownloadType.ehentai, String? downloadLink}
  ) : _downloadLink = downloadLink,
      _approval = downloadLink == null
          ? EhArchiveApproval.confirm(gallery.auth?['archiveDownload'], downloadType)
          : null;

  ///画廊模型
  final Gallery gallery;

  final int downloadType;

  @override
  Map<String, String> get headers => {
    if (ImageManager.isEhSite(cover)) "Cookie": EhNetwork().cookiesStr,
    "User-Agent": webUA,
    "Referer": EhNetwork().ehBaseUrl,
  };

  @override
  String get cover => ImageManager.ehCoverUrl(gallery.coverPath);

  @override
  String get title => gallery.title;

  @override
  Future<Map<int, List<String>>> getLinks() async{
    return {
      0: List.generate((int.parse(gallery.maxPage)), (index) => (index+1).toString())
    };
  }

  @override
  Stream<DownloadProgress> downloadImage(String link) {
    return ImageManager().getEhImageNew(gallery, int.parse(link));
  }

  @override
  Map<String, dynamic> toMap() => {
    "gallery": gallery.toJson(),
    "downloadType": downloadType,
    if (_approval != null) "archiveApproval": _approval,
    if (_unlockSent) "archiveSent": true,
    if (_quoted) "archiveQuoted": true,
    "_downloadLink": _downloadLink,
    "_currentBytes": _currentBytes,
    "_totalBytes": _totalBytes,
    if (_newArchiveParts.isNotEmpty) 'archiveParts': _newArchiveParts.toList(),
    ...super.toBaseMap()
  };

  @override
  Future<void> onStart() async{
    await super.onStart();
    // clear showKey and imageKey
    // imageKey is saved through the network cache mechanism
    gallery.auth?.remove("showKey");
    await CacheManager().deleteKeyword("exhentai.org");
    await CacheManager().deleteKeyword("e-hentai.org");
  }

  int? _currentBytes;

  int? _totalBytes;

  @override
  int get totalPages {
    if(downloadType == 0){
      return super.totalPages;
    } else {
      return _totalBytes ?? 1;
    }
  }

  @override
  int get downloadedPages {
    if(downloadType == 0){
      return super.downloadedPages;
    } else {
      return _currentBytes ?? 0;
    }
  }

  _IsolateDownloader? _downloader;
  final _newArchiveParts = <String>{};

  static const _parts = {
    'temp.zip', 'temp.zip.part', 'temp.zip.download', 'temp.zip.download.tmp'
  };

  @override
  bool isArchivePart(String name) =>
      downloadType != 0 && _parts.contains(name) && _newArchiveParts.contains(name);

  // Reserve only absent writer files, before the worker can start. A restart
  // may interrupt a write, so the final size is known only when it closes.
  Future<void> _reserveArchiveParts() async {
    for (final name in _parts) {
      if (FileSystemEntity.typeSync('$path/$name', followLinks: false) ==
          FileSystemEntityType.notFound) {
        _newArchiveParts.add(name);
      }
    }
    await downloadManager.saveDownloadStart(this);
  }

  void _rememberParts(String root) {
    for (final name in _newArchiveParts) {
      final file = File('$root/$name');
      if (file.existsSync()) trackCreatedFile(file);
    }
  }

  /// Changes with every start, pause and stop, so that an earlier start which
  /// still waits for something does not go on.
  int _run = 0;

  @override
  int get currentRun => downloadType == 0 ? super.currentRun : _run;

  String? _downloadLink;

  // An unlock can spend account credits. Its authorization belongs to the
  // queued item, not to whichever profile is active when it reaches the head.
  // Already unlocked archives and individual images only need reads.
  String? _approval;
  bool _checkedUnpacked = false;

  // The final byte marker is only a hint. Let start() verify the local
  // pages before deciding that a new unlock would be required.
  bool get awaitingUnlock => downloadType != 0 && _downloadLink == null &&
      (_checkedUnpacked || (_totalBytes ?? 0) <= 0 || _currentBytes != _totalBytes);

  // The approval identifies the member even after its one POST was spent.
  // A quote permits a new choice. An unavailable status permits only a GET.
  bool _quoted = false;
  // In-memory only. The first queue run after a restart may check once.
  bool _deferred = false;
  bool get previouslySubmitted => awaitingUnlock && _unlockSent && _approved();
  bool get statusUnknown =>
      !_quoted && previouslySubmitted && !_unlocking.containsKey(_approval);
  bool get needsConfirmation =>
      awaitingUnlock && !SessionGate.isSwapping && (_quoted || !_approved());
  bool get waiting => needsConfirmation || statusUnknown;
  bool get skipForNow => needsConfirmation || _deferred;

  void retryStatus() => _deferred = false;

  bool discardObsoleteApproval() {
    if (_downloadLink != null ||
        (_approval == null && !_unlockSent) ||
        _approved()) {
      return false;
    }
    _approval = null;
    _unlockSent = _quoted = _deferred = false;
    return true;
  }

  void _waitForConfirmation() {
    if (!DownloadManager().deferArchive(this)) onError?.call();
  }

  /// Only an explicit choice in the current price dialog can call this.
  /// Retain the directory, progress and file ownership stamps on replacement.
  EhDownloadingItem? reconfirmed(Gallery current, int type, {String? link}) {
    if (!needsConfirmation || getGalleryId(current.link) != id) return null;
    final approval = link == null
        ? EhArchiveApproval.confirm(current.auth?['archiveDownload'], type)
        : null;
    if (type != 0 && approval == null && link == null) return null;
    return EhDownloadingItem.fromMap({
      ...toMap(),
      'gallery': current.toJson(),
      'downloadType': type,
      'archiveApproval': approval,
      'archiveSent': false,
      'archiveQuoted': false,
      '_downloadLink': link,
    }, onFinish!, onError!, updateInfo!, id)
      ..restored = restored;
  }

  bool _approved() => EhArchiveApproval.matches(
      _approval, gallery.auth?['archiveDownload'], downloadType);

  bool _unlockSent = false;

  // A pause only stops the download worker. While an unlock is in flight a
  // resumed worker (even one reloaded from disk) must join that same result.
  static final _unlocking = <String, Future<ArchiveCheck>>{};

  Future<ArchiveCheck> _resolve(String approval, int run) async {
    final url = gallery.auth!['archiveDownload']!;
    bool approved() => _approval == approval && _approved();
    bool running() =>
        run == _run && identical(downloadManager.currentTask, this);
    var mayPost = false;
    if (!_unlockSent && running()) {
      // A crash from this point on is ambiguous. Both the queued snapshot
      // and any earlier export must be unable to replay a dispatched POST.
      _unlockSent = true;
      try {
        await downloadManager.saveDownloadStart(this);
        await EhArchiveApproval.waitForSwap();
        if (running() && approved()) {
          mayPost = EhArchiveApproval.consume(approval, url, downloadType);
        }
      } catch (_) {
        // No request was prepared. A failed durable write cannot authorize one.
        _unlockSent = false;
        rethrow;
      }
    }
    return EhNetwork().getArchiveDownloadLink(url, downloadType,
        approved: approved,
        mayUnlock: () => mayPost && running() && approved());
  }

  Future<ArchiveCheck> _ensureLink(int run) async {
    final approval = _approval!;
    final result = await _unlocking.putIfAbsent(
        approval,
        () => _resolve(approval, run).whenComplete(() {
              _unlocking.remove(approval);
            }));
    await EhArchiveApproval.waitForSwap();
    if (_approval != approval || !_approved() || _downloadLink != null) {
      return const ArchiveUnavailable();
    }
    _unlockSent = true;
    _quoted = result is ArchiveDownloadInfo;
    _deferred = result is ArchiveUnavailable;
    if (result is ArchiveReady) _downloadLink = result.link;
    // Retain the outcome even if the user paused while the POST was in flight.
    await downloadManager.saveDownloadStart(this);
    if (run != _run &&
        downloadManager.downloading.any((e) => identical(e, this))) {
      downloadManager.notifyListeners();
    }
    return result;
  }

  Future<ArchiveCheck> checkSubmitted() async {
    if (!previouslySubmitted) return const ArchiveUnavailable();
    // The dialog owns this check. Let newly queued downloads pass it.
    _deferred = true;
    return _ensureLink(_run);
  }

  int _currentSpeed = 0;

  @override
  int get currentSpeed => downloadType == 0
      ? super.currentSpeed
      : _currentSpeed;

  @override
  start() async{
    if(downloadType == 0){
      return super.start();
    } else {
      final run = ++_run;
      // Never two at the same time, they would write to the same file.
      final previous = _downloader?..stop();
      try {
        await onStart();
      } catch (_) {
        if (run == _run) onError?.call();
        return;
      }
      await previous?.exited;
      // Paused while the pages were unpacked, wait for that to end.
      final unpacked = await previous?.unpacking ?? await _isUnpacked();
      if (run != _run) return;
      if (unpacked) {
        finish();
        return;
      }
      _checkedUnpacked = true;
      if (skipForNow) {
        _waitForConfirmation();
        return;
      }
      try{
        // A submitted item checks its status before any cover request.
        final checking = _unlockSent && _downloadLink == null;
        if (!checking) await downloadCover();
        if (run != _run) return;
        if (_downloadLink == null) {
          await EhArchiveApproval.waitForSwap();
          if (run != _run) return;
          if (_approved()) await _ensureLink(run);
          if (run != _run) return;
          if (_downloadLink == null) {
            _waitForConfirmation();
            return;
          }
        }
        if (checking) await downloadCover();
        if (run != _run) return;
        await _reserveArchiveParts();
        if (run != _run) return;
        final root = path;
        _downloader = _IsolateDownloader(
            _downloadLink!,
            path,
            int.tryParse(gallery.maxPage),
            (current, total, speed){
              _currentBytes = current;
              _totalBytes = total;
              _currentSpeed = speed;
              updateInfo?.call();
              if(current == total){
                if (!identical(DownloadManager().currentTask, this)) return;
                finish();
              }
            },
            onError!,
            () => _rememberParts(root),
            trackArchivePages,
        );
        _downloader!.start();
      }
      catch(e, s){
        if (run != _run) return;
        log("Archive download failed (${e.runtimeType})\n$s", "Download", LogLevel.error);
        onError?.call();
        return;
      }
    }
  }

  /// Whether an earlier start already saved all pages, but the gallery did not
  /// get into the library. The archive is gone then.
  Future<bool> _isUnpacked() async {
    // Only equal after unpacking, see [_IsolateDownloader.start].
    final total = _totalBytes ?? 0;
    if (total == 0 || _currentBytes != total) return false;
    final folder = path;
    final minCount = max(1, int.tryParse(gallery.maxPage) ?? 1);
    return FolderWork.add(folder, _checkUnpacked(folder, minCount));
  }

  static Future<bool> _checkUnpacked(String folder, int minCount) async {
    try {
      final files = await Isolate.run<List<File>?>(() {
        if (File("$folder/temp.zip").existsSync()) return null;
        final dir = Directory(folder);
        if (!dir.existsSync()) return null;
        final pages = pageFiles(dir);
        if (pages.length < minCount) return null;
        for (int i = 0; i < pages.length; i++) {
          if (!pages.containsKey(i)) return null;
        }
        return pages.values.toList();
      });
      if (files == null) return false;
      for (final file in files) {
        if (!await isUsableImage(await file.readAsBytes())) return false;
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  void finish() async{
    onFinish?.call();
  }

  @override
  pause() async{
    if(downloadType == 0){
      return super.pause();
    } else {
      _run++;
      _downloader?.pause();
    }
  }

  @override
  stop() async{
    if(downloadType == 0){
      return super.stop();
    } else {
      _run++;
      _downloader?.stop();
      cleanCanceledFiles();
    }
  }

  @override
  void cleanCanceledFiles() {
    if (_downloader == null && directory != null) _rememberParts(path);
    super.cleanCanceledFiles();
  }

  EhDownloadingItem.fromMap(
      Map<String, dynamic> map,
      DownloadProgressCallback whenFinish,
      DownloadProgressCallback whenError,
      DownloadProgressCallbackAsync updateInfo,
      String id
      ):gallery=Gallery.fromJson(map["gallery"]),
        downloadType = map["downloadType"],
        _currentBytes = map["_currentBytes"],
        _totalBytes = map["_totalBytes"],
        _downloadLink = map["_downloadLink"],
        _approval = map['archiveApproval'] is String ? map['archiveApproval'] : null,
        super.fromMap(map, whenFinish, whenError, updateInfo) {
    _unlockSent = map['archiveSent'] == true;
    _deferred = _unlockSent && _downloadLink == null;
    _quoted = _unlockSent && map['archiveQuoted'] == true;
    if (map['archiveParts'] case List parts) {
      _newArchiveParts.addAll(_parts.where(parts.contains));
    }
  }

  @override
  FutureOr<DownloadedItem> toDownloadedItem() async {
    return DownloadedGallery(gallery, await getFolderSize(Directory(path)));
  }
}

/// Turn temp.zip into numbered pages. It is only deleted when it is damaged,
/// so that it gets downloaded again, or when all pages are there. The gallery
/// has [pageCount] of them, if that is known.
typedef _TrackPages = Future<void> Function(Map<String, List<int>> pages);

Future<void> _unpackArchive(
    String savePath, int? pageCount, _TrackPages track) async {
  final work = Directory('$savePath/.archive')..createSync();
  final extracted = work.createTempSync();
  try {
    final pages = await Isolate.run(
        () => _extractPages(savePath, pageCount, extracted));
    final names = <String>[];
    final created = <String, List<int>>{};
    for (final (i, path) in pages.indexed) {
      final page = File(path);
      final bytes = await page.readAsBytes();
      if (!await isUsableImage(bytes)) {
        await File("$savePath/temp.zip").delete();
        throw FormatException('Damaged page in the archive: ${page.name}');
      }
      final ext = detectFileType(bytes).ext;
      final name = ext == '.' ? '$i.${page.name.split('.').last}' : '$i$ext';
      names.add(name);
      if (FileSystemEntity.typeSync('$savePath/$name', followLinks: false) ==
          FileSystemEntityType.notFound) {
        final stat = page.statSync();
        created[name] = [stat.size, stat.modified.microsecondsSinceEpoch];
      }
    }
    await track(created);
    await Isolate.run(() => _savePages(savePath, pages, names));
  } finally {
    if (extracted.existsSync()) await extracted.delete(recursive: true);
    if (work.existsSync() && work.listSync().isEmpty) work.deleteSync();
  }
}

/// The images in the archive in their order.
List<String> _extractPages(String savePath, int? pageCount, Directory extracted) {
  final zip = File("$savePath/temp.zip");
  try {
    extractZip(zip.path, extracted.path);
  } on FormatException {
    zip.deleteSync();
    rethrow;
  }
  final pages = <String>[];
  for (final file in extracted.listSync(recursive: true).whereType<File>()) {
    if (isImageName(file.name)) {
      pages.add(file.path);
      continue;
    }
    final whole = isWholeImage(file.readAsBytesSync());
    if (whole == false) {
      zip.deleteSync();
      throw FormatException('Damaged page in the archive: ${file.name}');
    }
    // Other files, like a text about the gallery, are not needed.
    if (whole == true) pages.add(file.path);
  }
  if (pages.isEmpty) {
    zip.deleteSync();
    throw const FormatException('No images in the archive');
  }
  if (pageCount != null && pages.length < pageCount) {
    zip.deleteSync();
    throw FormatException(
        'Only ${pages.length} of $pageCount pages in the archive');
  }
  return pages..sort();
}

void _savePages(String savePath, List<String> pages, List<String> names) {
  final old = Directory(savePath).listSync(followLinks: false).whereType<File>().toList();
  for (int i = 0; i < pages.length; i++) {
    final page = File(pages[i]);
    final name = names[i];
    page.renameSync("$savePath/$name");
    // The same page of an earlier attempt can have another type.
    for (final file in old) {
      if (pageNumber(file.name) == i &&
          file.name.toLowerCase() != name.toLowerCase()) {
        file.deleteSync();
      }
    }
  }
  File("$savePath/temp.zip").deleteSync();
}

class _IsolateDownloader{
  final String url;

  final String savePath;

  /// Null if it is not known.
  final int? pageCount;

  late ReceivePort port;

  SendPort? sendPort;

  final void Function(int current, int total, int speed) updateInfo;

  final void Function() onError;

  final void Function() onClosed;

  _IsolateDownloader(this.url, this.savePath, this.pageCount, this.updateInfo,
      this.onError, this.onClosed, this.track);

  final _TrackPages track;

  Isolate? isolate;

  /// Completes when the isolate has ended.
  Future<void>? exited;

  bool _stopped = false;

  /// Whether all pages were saved. It never fails.
  Future<bool>? unpacking;

  Future<bool> _unpack() async {
    try {
      await _unpackArchive(savePath, pageCount, track);
      return true;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Download", "$e\n$s");
      return false;
    }
  }

  void stop(){
    _stopped = true;
    final sp = sendPort;
    if (sp != null) {
      sp.send("stop");
    } else {
      isolate?.kill(priority: Isolate.immediate);
    }
    isolate = null;
    port.close();
  }

  void pause(){
    stop();
  }

  void start() async{
    port = ReceivePort();
    final proxy = await getProxy();
    if (_stopped) return;
    final exit = ReceivePort();
    // Wait for the writer to flush and close the archive before recording
    // its final size and modification time for cancellation.
    exited = FolderWork.add(savePath, exit.first.whenComplete(onClosed));
    final spawned = await Isolate.spawn<_DownloadData>(run, _DownloadData(
        port.sendPort, url, savePath, proxy),
        onExit: exit.sendPort);
    if (_stopped) {
      spawned.kill(priority: Isolate.immediate);
      port.close();
      return;
    }
    isolate = spawned;
    var total = 0;
    port.listen((message) async {
      if(message is SendPort){
        sendPort = message;
      } else if(message is DownloadingStatus){
        updateInfo(message.downloadedBytes, message.totalBytes+1, message.bytesPerSecond);
        total = message.totalBytes;
      } else if(message == "finish"){
        isolate?.kill(priority: Isolate.immediate);
        isolate = null;
        final unpacked =
            await (unpacking = FolderWork.add(savePath, _unpack()));
        if (_stopped) return;
        if (unpacked) {
          updateInfo(total+1, total+1, 0);
        } else {
          onError();
        }
      } else if(message is _DownloadException){
        isolate?.kill(priority: Isolate.immediate);
        isolate = null;
        LogManager.addLog(LogLevel.error, "Download", message.message);
        onError();
      }
    });
  }

  static void run(_DownloadData data) async{
    var receivePort = ReceivePort();

    final sendPort = data.port;

    sendPort.send(receivePort.sendPort);

    final url = data.url;

    final savePath = data.savePath;

    FileDownloader? task;

    receivePort.listen((message) {
      if(message == "stop"){
        task?.stop().then((value) => Isolate.current.kill());
      }
    });

    Future.sync(() async{
      task = FileDownloader(url, "$savePath/temp.zip", data.proxy);

      try {
        await for (var status in task!.start()) {
          sendPort.send(status);
        }
        sendPort.send("finish");
      }
      catch(e, s){
        sendPort.send(_DownloadException("$e\n$s"));
      }
    });
  }
}

class _DownloadData{
  final SendPort port;
  final String url;
  final String savePath;
  final String? proxy;

  const _DownloadData(this.port, this.url, this.savePath,
      this.proxy);
}

class _DownloadException{
  final String message;

  const _DownloadException(this.message);
}