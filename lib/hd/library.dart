import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../library/fingerprint.dart';
import '../network/download.dart';
import '../tools/page_files.dart';
import 'client.dart';

typedef HdRequest = Future<Uint8List> Function(
    Uint8List original, HdCancel cancel);
typedef HdProgress = void Function(
    int done, int total, int reused, String message);

/// Content hashes of pages that already are enhanced versions. Without them a
/// second run would enlarge a replaced page again.
abstract interface class HdMarks {
  bool contains(String digest);
  void add(String digest);
}

class _DownloadMarks implements HdMarks {
  @override
  bool contains(String digest) => DownloadManager().isHdPage(digest);
  @override
  void add(String digest) => DownloadManager().markHdPage(digest);
}

class HdLibrary {
  HdLibrary(this.base, this.cache, this.space, this.marks,
      {this.limit = 256 * mib});
  final Directory base, cache;
  final Future<int> Function() space;
  final HdMarks marks;
  int limit;
  static Future<HdLibrary>? _local;
  static Future<HdLibrary> get local => _local ??= _open();
  static Future<HdLibrary> _open() async {
    final support = await getApplicationSupportDirectory(),
        temp = await getTemporaryDirectory();
    return HdLibrary(Directory('${support.path}/PicaHD-v1'),
        Directory('${temp.path}/PicaHD-v1'), () async {
      if (!Platform.isIOS) return 1 << 50;
      return (await const MethodChannel('pica/hd')
              .invokeMethod<int>('available')) ??
          0;
    }, _DownloadMarks());
  }

  String _book(String id) => sha256.convert(utf8.encode(id)).toString();
  Directory folder(String id) => Directory('${base.path}/${_book(id)}');
  Future<void> reserve(int bytes) async {
    if (await space() < 128 * mib + bytes) throw const HdError('剩余空间不足，请先清理空间');
  }

  Future<Uint8List?> _read(File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final length = await file.length();
    if (length < 33 || length > 96 * mib + 32) return null;
    final bytes = await file.readAsBytes();
    final data = Uint8List.sublistView(bytes, 32);
    if (await hashBytes(data) != Digest(bytes.sublist(0, 32))) return null;
    return data;
  }

  /// The names of the files that are being written.
  static final _writing = <String>{};

  /// Returns false if it is in use and can not be deleted.
  Future<bool> _delete(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // Pages are loaded at the same time, another one has removed it.
    } on FileSystemException {
      return false;
    }
    return true;
  }

  Future<void> _save(File file, Uint8List data, HdCancel cancel,
      {void Function()? check}) async {
    await reserve(data.length + 32);
    final hash = await hashBytes(data);
    cancel.check();
    await file.parent.create(recursive: true);
    final temp =
        File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.part');
    final name = temp.uri.pathSegments.last;
    _writing.add(name);
    try {
      final handle = await temp.open(mode: FileMode.writeOnly);
      try {
        await handle.writeFrom(hash.bytes);
        await handle.writeFrom(data);
        await handle.flush();
      } finally {
        await handle.close();
      }
      cancel.check();
      check?.call();
      temp.renameSync(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
      _writing.remove(name);
    }
  }

  Future<List<File>> _files(Directory directory) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return [];
    }
    return directory
        .list(recursive: true, followLinks: false)
        .where((e) =>
            e is File &&
            RegExp(r'^[0-9a-f]{64}\.hd(\.\d+\.part)?$')
                .hasMatch(e.uri.pathSegments.last) &&
            !_writing.contains(e.uri.pathSegments.last))
        .cast<File>()
        .toList();
  }

  Future<int> size(Directory dir) async {
    int total = 0;
    for (final f in await _files(dir)) {
      final stat = await f.stat();
      if (stat.type == FileSystemEntityType.file) total += stat.size;
    }
    return total;
  }

  Future<void> clear(Directory dir) async {
    bool complete = true;
    for (final f in await _files(dir)) {
      if (!await _delete(f)) complete = false;
    }
    if (!complete) throw const HdError('部分文件正在使用，请稍后再试');
  }

  Future<void> trim() async {
    final entries = <(File, FileStat)>[];
    int total = 0;
    for (final f in await _files(cache)) {
      final stat = await f.stat();
      if (stat.type != FileSystemEntityType.file) continue;
      total += stat.size;
      entries.add((f, stat));
    }
    entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (file, stat) in entries) {
      if (total <= limit) break;
      // Tried again after the next page.
      if (await _delete(file)) total -= stat.size;
    }
  }

  Future<({Uint8List bytes, bool reused})> page(
      String book, Uint8List original, HdRequest? request, HdCancel cancel,
      {required bool persist, void Function()? check}) async {
    cancel.check();
    if (original.isEmpty || original.length > 24 * mib) {
      throw const HdError('原图为空或过大');
    }
    final key = await hashBytes(original);
    check?.call();
    if (marks.contains('$key')) return (bytes: original, reused: true);
    final offline = File('${folder(book).path}/$key.hd');
    final temporary = File('${cache.path}/$key.hd');
    final saved = await _read(offline);
    cancel.check();
    if (saved != null) return (bytes: saved, reused: true);
    final hit = await _read(temporary);
    cancel.check();
    if (hit == null && request == null) throw const HdError('没有高清副本，请先配对');
    if (hit == null) await reserve(16 * mib);
    cancel.check();
    check?.call();
    final bytes = hit ?? await request!(original, cancel);
    cancel.check();
    check?.call();
    if (persist) {
      await _save(offline, bytes, cancel, check: check);
    } else if (hit != null) {
      await temporary.setLastModified(DateTime.now());
    } else if (bytes.length + 32 <= limit) {
      await _save(temporary, bytes, cancel);
      await trim();
    }
    return (bytes: bytes, reused: hit != null);
  }

  /// Overwrites a downloaded page with its enhanced version and returns whether
  /// existing work was reused.
  ///
  /// The page keeps its file name, so a single rename swaps the content: an
  /// interruption leaves either the complete original or the complete result.
  /// Readers detect the image format by content.
  Future<bool> _replacePage(String root, String book, File file,
      Uint8List original, Digest key, HdRequest request, HdCancel cancel,
      void Function() check, void Function() checkBook) async {
    cancel.check();
    if (original.isEmpty) throw const HdError('原图为空或过大');
    checkBook();
    if (marks.contains('$key')) return true;
    final offline = File('${folder(book).path}/$key.hd');
    final temporary = File('${cache.path}/$key.hd');
    final hit = await _read(offline) ?? await _read(temporary);
    cancel.check();
    if (hit == null) await reserve(16 * mib);
    check();
    final bytes = hit ?? await request(original, cancel);
    checkBook();
    if (bytes.isEmpty) throw const HdError('回传内容为空');
    final digest = await hashBytes(bytes);
    await reserve(bytes.length);
    checkBook();
    final temp = File('$root/$_work/$digest.part');
    await temp.parent.create(recursive: true);
    if (await FileSystemEntity.type(temp.parent.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const HdError('无法使用临时目录');
    }
    await temp.create(exclusive: true);
    try {
      await temp.writeAsBytes(bytes, flush: true);
      if (await temp.length() != bytes.length) {
        throw const HdError('写入不完整，原图未改动');
      }
      // Marking can call back into the library. There must be no await
      // between the final identity and content checks and the rename.
      check();
      marks.add('$digest');
      check();
      temp.renameSync(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    if (await offline.exists()) await offline.delete();
    if (await temporary.exists()) await temporary.delete();
    return hit != null;
  }

  /// On the same volume as the downloads, but outside of every comic because
  /// the reader counts the files of a chapter.
  static const _work = '.pica-hd-work';

  Future<void> _clearWork(String root) async {
    final dir = Directory('$root/$_work');
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.directory) {
      throw const HdError('无法使用临时目录');
    }
    final part = RegExp(r'^[0-9a-f]{64}\.part$');
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File && part.hasMatch(entry.uri.pathSegments.last)) {
        await entry.delete();
      }
    }
    if (await dir.list().isEmpty) await dir.delete();
  }

  /// With [replace] the enhanced pages take the place of the originals,
  /// otherwise they are stored as separate copies.
  Future<void> batch(String root, Map<String, String> books, HdRequest request,
      HdCancel cancel, HdProgress progress,
      {bool replace = false, bool Function(String)? current}) async {
    final manager = DownloadManager();
    if (current == null && (marks is _DownloadMarks || manager.path == root)) {
      current = manager.captureBooks(root, books);
    }
    if (replace) await _clearWork(root);
    try {
      await _batch(root, books, request, cancel, progress, replace, current);
    } finally {
      if (replace) await _clearWork(root);
    }
  }

  Future<void> _batch(String root, Map<String, String> books,
      HdRequest request, HdCancel cancel, HdProgress progress, bool replace,
      bool Function(String)? current) async {
    final pages = <(String, File, Digest?)>[];
    void checkBook(String id) {
      cancel.check();
      if (current?.call(id) == false) throw const HdError('书库已更改，已停止处理');
    }
    for (final entry in books.entries) {
      checkBook(entry.key);
      final path = childPath(root, entry.value);
      final list = <(int, int, File)>[];
      void collect(Directory dir, int chapter) {
        cancel.check();
        for (final page in pageFiles(dir).entries) {
          list.add((chapter, page.key, page.value));
        }
      }

      final book = Directory(path);
      collect(book, 0);
      await for (final child in book.list(followLinks: false)) {
        if (child is! Directory) continue;
        final name = child.path.substring(path.length + 1);
        final chapter = int.tryParse(name);
        if (chapter != null && chapter > 0 && name == '$chapter') {
          collect(child, chapter);
        }
      }
      if (list.isEmpty) throw const HdError('下载目录没有可读取页面');
      list.sort(
          (a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
      for (final (_, _, file) in list) {
        pages.add((entry.key, file, null));
      }
    }
    // Snapshot every page before the first request. Scanned pages are not
    // completed enhancements, so report this phase in the status text.
    final scan = Stopwatch()..start();
    progress(0, pages.length, 0, '正在预扫描，已核对 0 页');
    for (int i = 0; i < pages.length; i++) {
      final (id, file, _) = pages[i];
      checkBook(id);
      if (await file.length() <= 24 * mib) {
        pages[i] = (id, file, await hashBytes(await file.readAsBytes()));
      }
      if (i + 1 == pages.length || scan.elapsedMilliseconds >= 150) {
        progress(0, pages.length, 0, '正在预扫描，已核对 ${i + 1} 页');
        scan.reset();
      }
    }
    int done = 0, reused = 0, failed = 0;
    await reserve(0);
    for (final (id, file, key) in pages) {
      checkBook(id);
      progress(done, pages.length, reused, '处理第 ${done + 1} 页');
      try {
        if (key == null) throw const HdError('单页过大');
        final original = await file.readAsBytes();
        if (await hashBytes(original) != key) {
          throw const HdError('页面已更改，已停止处理');
        }
        void check() {
          checkBook(id);
          if (FileSystemEntity.typeSync('$root/${books[id]}', followLinks: false) !=
                  FileSystemEntityType.directory ||
              FileSystemEntity.typeSync(file.parent.path, followLinks: false) !=
                  FileSystemEntityType.directory ||
              FileSystemEntity.typeSync(file.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              file.lengthSync() != original.length ||
              !listEquals(file.readAsBytesSync(), original)) {
            throw const HdError('页面已更改，已停止处理');
          }
        }

        final bool hit;
        if (replace) {
          hit = await _replacePage(root, id, file, original, key,
              request, cancel, check, () => checkBook(id));
        } else {
          hit = (await page(id, original, request, cancel,
              persist: true, check: check)).reused;
        }
        if (hit) reused++;
      } on HdError catch (e) {
        if (!e.message.startsWith('单页') &&
            !e.message.startsWith('仅支持') &&
            !e.message.startsWith('原图') &&
            !e.message.startsWith('图片损坏')) {
          rethrow;
        }
        failed++;
      }
      done++;
    }
    progress(done, pages.length, reused,
        failed == 0 ? '全部完成' : '已完成，$failed 页损坏、过大或是动图，保留了原图');
  }
}

/// At most three compressed pages. Old completions cannot update a new chapter.
class HdWindow {
  HdCancel _job = HdCancel();
  final ready = <int, Uint8List>{};
  int? chapter;
  void reset() {
    _job.cancel();
    ready.clear();
    chapter = null;
  }

  Future<void> focus(
      int ep,
      int current,
      int length,
      Future<Uint8List> Function(int index, HdCancel job) load,
      void Function() changed) async {
    _job.cancel();
    final job = _job = HdCancel();
    if (chapter != ep) ready.clear();
    chapter = ep;
    ready.removeWhere((i, _) => i < current || i > current + 2);
    for (int i = current; i < current + 3 && i < length; i++) {
      if (job.stopped) return;
      if (ready.containsKey(i)) continue;
      try {
        final page = await load(i, job);
        if (job.stopped) return;
        ready[i] = page;
        changed();
      } catch (_) {/* The original image stays visible. */}
    }
  }
}

class HdSession {
  static HdClient? paired;
  static bool batchActive = false;
}
