import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../library/fingerprint.dart';
import 'client.dart';

typedef HdRequest = Future<Uint8List> Function(
    Uint8List original, HdCancel cancel);
typedef HdProgress = void Function(
    int done, int total, int reused, String message);

class HdLibrary {
  HdLibrary(this.base, this.cache, this.space, {this.limit = 256 * mib});
  final Directory base, cache;
  final Future<int> Function() space;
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
    });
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

  Future<void> _save(File file, Uint8List data, HdCancel cancel) async {
    await reserve(data.length + 32);
    final hash = await hashBytes(data);
    cancel.check();
    await file.parent.create(recursive: true);
    final temp =
        File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.part');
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
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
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
                .hasMatch(e.uri.pathSegments.last))
        .cast<File>()
        .toList();
  }

  Future<int> size(Directory dir) async {
    int total = 0;
    for (final f in await _files(dir)) {
      total += (await f.stat()).size;
    }
    return total;
  }

  Future<void> clear(Directory dir) async {
    for (final f in await _files(dir)) {
      await f.delete();
    }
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
      await file.delete();
      total -= stat.size;
    }
  }

  Future<({Uint8List bytes, bool reused})> page(
      String book, Uint8List original, HdRequest? request, HdCancel cancel,
      {required bool persist}) async {
    cancel.check();
    if (original.isEmpty || original.length > 24 * mib) {
      throw const HdError('原图为空或过大');
    }
    final key = await hashBytes(original);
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
    final bytes = hit ?? await request!(original, cancel);
    cancel.check();
    if (persist) {
      await _save(offline, bytes, cancel);
    } else if (hit != null) {
      await temporary.setLastModified(DateTime.now());
    } else if (bytes.length + 32 <= limit) {
      await _save(temporary, bytes, cancel);
      await trim();
    }
    return (bytes: bytes, reused: hit != null);
  }

  Future<void> batch(String root, Map<String, String> books, HdRequest request,
      HdCancel cancel, HdProgress progress) async {
    final pages = <(String, File)>[];
    for (final entry in books.entries) {
      final path = childPath(root, entry.value);
      final list = <(int, int, File)>[];
      await for (final file
          in Directory(path).list(recursive: true, followLinks: false)) {
        cancel.check();
        if (file is! File) continue;
        final relative =
            file.path.substring(path.length + 1).replaceAll('\\', '/');
        final m =
            RegExp(r'^(?:(\d+)/)?(\d+)\.[a-zA-Z0-9]+$').firstMatch(relative);
        if (m != null) {
          list.add((int.parse(m[1] ?? '0'), int.parse(m[2]!), file));
        }
      }
      if (list.isEmpty) throw const HdError('下载目录没有可读取页面');
      list.sort(
          (a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
      pages.addAll(list.map((e) => (entry.key, e.$3)));
    }
    int done = 0, reused = 0, failed = 0;
    await reserve(0);
    for (final (id, file) in pages) {
      cancel.check();
      progress(done, pages.length, reused, '处理第 ${done + 1} 页');
      try {
        if (await file.length() > 24 * mib) throw const HdError('单页过大');
        final bytes = await file.readAsBytes();
        final result = await page(id, bytes, request, cancel, persist: true);
        if (result.reused) reused++;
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
        failed == 0 ? '全部完成' : '跳过 $failed 页损坏或过大的图片');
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
