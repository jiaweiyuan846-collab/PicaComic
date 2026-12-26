import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/file_downloader.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

/// Configurable downloading item for acceptance tests.
class _TestDownloadingItem extends DownloadingItem {
  final requests = <String>[];
  final Completer<bool> result;
  final Uint8List Function(String link, int attempt) load;

  _TestDownloadingItem._raw(
    Map<String, dynamic> map,
    this.result,
    this.load,
  ) : super.fromMap(
          map,
          () {
            if (!result.isCompleted) result.complete(true);
          },
          () {
            if (!result.isCompleted) result.complete(false);
          },
          null,
        );

  factory _TestDownloadingItem.create({
    String id = 'test',
    String directory = 'test',
    Uint8List Function(String link, int attempt)? load,
    Map<String, List<String>>? links,
    bool chapters = true,
  }) {
    final completer = Completer<bool>();
    return _TestDownloadingItem._raw(
      {
        'id': id,
        'type': (chapters ? DownloadType.picacg : DownloadType.hitomi).index,
        'directory': directory,
        '_downloadedNum': 0,
        '_downloadingEp': 0,
        'index': 0,
        'links': links ??
            {
              if (chapters) '1': ['a', 'b'],
              (chapters ? '2' : '0'): ['c', 'd'],
            },
      },
      completer,
      load ?? ((_, __) => png),
    );
  }

  @override
  Future<void> retry() async {
    if (!result.isCompleted) {
      result.complete(false);
    }
  }

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    requests.add(link);
    final attempt = requests.where((r) => r == link).length;
    yield DownloadProgress(1, 1, link, '', load(link, attempt));
  }

  @override
  Future<void> downloadCover() async {}

  @override
  String get title => 'test';

  @override
  String get cover => '';

  @override
  Map<String, dynamic> toMap() => toBaseMap();

  @override
  Future<Map<int, List<String>>> getLinks() => throw UnimplementedError();

  @override
  DownloadedItem toDownloadedItem() => throw UnimplementedError();
}

void main() {
  late Directory root;
  final manager = DownloadManager();

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {}
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  setUp(() async {
    resetSync();
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    for (final item in manager.downloading) {
      item.pause();
    }
    manager.downloading.clear();
    manager.isDownloading = false;
    manager.dispose();
    await deleteLibraries();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Open SQLite handles may remain in root.
    }
  });

  File writePage(String dir, String rel, [List<int>? bytes]) =>
      File('$dir/$rel')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes ?? png);

  void insertFinishedComic(
    String libPath,
    String id,
    String dirName, {
    List<int>? chapters,
    int pages = 2,
  }) {
    final comicDir = Directory('$libPath/$dirName')..createSync(recursive: true);
    File('${comicDir.path}/cover.jpg').writeAsBytesSync(png);
    for (final ep in chapters ?? [0]) {
      final folder = Directory(ep == 0 ? comicDir.path : '${comicDir.path}/$ep')
        ..createSync(recursive: true);
      for (int i = 0; i < pages; i++) {
        File('${folder.path}/$i.png').writeAsBytesSync([...png, ep, i]);
      }
    }
    final db = sqlite3.open('$libPath/download.db');
    try {
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
        'src-$id',
        id,
        'author',
        1700000000000,
        dirName,
        1.0,
        jsonEncode({
          'comicSize': 1.0,
          'downloadedEps': [for (final c in chapters ?? [1]) c - 1],
          'chapters': chapters == null
              ? null
              : {for (final c in chapters) 'c$c': 'Chapter $c'},
          'id': 'src-$id',
          'name': id,
          'subTitle': 'author',
          'tags': <String>[],
          'sourceKey': 'src',
          'sourceName': 'Source',
          'cover': '',
          'comicId': id,
        }),
      ]);
    } finally {
      db.dispose();
    }
  }

  group('FileDownloader acceptance (archive downloads & resume)', () {
    test('server omitting Content-Length must not silently finish with 0 bytes',
        () async {
      final data = List<int>.generate(4096, (i) => (i * 31 + 7) % 251);
      var omitLength = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          if (!omitLength) {
            response.contentLength = data.length;
          } else {
            // Valid HTTP response without Content-Length (e.g. chunked / proxy).
            response.headers.chunkedTransferEncoding = true;
          }
          await response.close();
          return;
        }
        final rangeHeader = request.headers.value('range');
        if (rangeHeader != null) {
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader)!;
          response.statusCode = 206;
          response.add(data.sublist(int.parse(m[1]!), int.parse(m[2]!) + 1));
        } else {
          response.statusCode = 200;
          response.add(data);
        }
        await response.close();
      });

      // Control: with Content-Length, download succeeds byte-for-byte.
      final goodFile = File('${manager.path}/archive-ok/temp.zip');
      await FileDownloader(
              'http://127.0.0.1:${server.port}/archive.zip', goodFile.path, null)
          .start()
          .drain<void>();
      expect(goodFile.readAsBytesSync(), data);

      // Fault: HEAD omits Content-Length.
      omitLength = true;
      final noLenFile = File('${manager.path}/archive-nolen/temp.zip');
      var threw = false;
      try {
        await FileDownloader('http://127.0.0.1:${server.port}/archive.zip',
                noLenFile.path, null)
            .start()
            .drain<void>();
      } catch (_) {
        threw = true;
      }
      // Rule 1: either throw an error or actually download all bytes — NEVER
      // finish silently with a 0-byte file.
      final gotCompleteBytes =
          noLenFile.existsSync() && noLenFile.lengthSync() == data.length;
      expect(
        threw || gotCompleteBytes,
        isTrue,
        reason:
            'FileDownloader finished without error and left ${noLenFile.existsSync() ? noLenFile.lengthSync() : -1} bytes instead of ${data.length}',
      );
      if (gotCompleteBytes) {
        expect(noLenFile.readAsBytesSync(), data);
      }
    });

    test('mid-transfer disconnect reports error and recovers byte-for-byte',
        () async {
      final data = List<int>.generate(64 * 1024, (i) => (i * 13 + 3) % 251);
      var dropOnce = true;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = data.length;
          await response.close();
          return;
        }
        final m = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(request.headers.value('range')!)!;
        final start = int.parse(m[1]!);
        final end = int.parse(m[2]!);
        final slice = data.sublist(start, end + 1);
        if (dropOnce) {
          dropOnce = false;
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 206 Partial Content\r\n'
              'content-length: ${slice.length}\r\n\r\n');
          socket.add(slice.sublist(0, slice.length ~/ 3));
          await socket.flush();
          socket.destroy();
          return;
        }
        response.statusCode = 206;
        response.contentLength = slice.length;
        response.add(slice);
        await response.close();
      });

      final file = File('${manager.path}/archive-drop/temp.zip');
      await expectLater(
        FileDownloader('http://127.0.0.1:${server.port}/a.zip', file.path, null)
            .start()
            .drain<void>(),
        throwsA(anything),
      );
      // Next attempt must recover completely.
      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', file.path, null)
          .start()
          .drain<void>();
      expect(file.readAsBytesSync(), data);
      expect(File('${file.path}.download').existsSync(), isFalse);
    });

    test(
        'corrupted half-written .download status file does not wedge recovery permanently',
        () async {
      final data = List<int>.generate(4096, (i) => (i * 17 + 1) % 251);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = data.length;
          await response.close();
          return;
        }
        final m = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(request.headers.value('range')!)!;
        response.statusCode = 206;
        response.add(data.sublist(int.parse(m[1]!), int.parse(m[2]!) + 1));
        await response.close();
      });

      // Preallocated file + half-written .download status file from a crash.
      final file = File('${manager.path}/archive-corrupt-status/temp.zip')
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List(data.length));
      File('${file.path}.download').writeAsStringSync('0-4096-');

      // Either recovers automatically on this run or cleans up so next run works.
      var firstFailed = false;
      try {
        await FileDownloader(
                'http://127.0.0.1:${server.port}/a.zip', file.path, null)
            .start()
            .drain<void>();
      } catch (_) {
        firstFailed = true;
      }
      if (firstFailed) {
        // Must not stay wedged forever on retry.
        await FileDownloader(
                'http://127.0.0.1:${server.port}/a.zip', file.path, null)
            .start()
            .drain<void>();
      }
      expect(file.readAsBytesSync(), data);
    });
  });

  group('DownloadingItem & DownloadManager queue acceptance', () {
    test(
        'N9: live incomplete download survives full native WebDAV sync and finishes',
        () async {
      final dav = ExtendedFakeWebdav();
      await dav.start();
      addTearDown(dav.stop);

      final task = _TestDownloadingItem.create();
      manager.downloading.add(task);
      final existingBytes = Uint8List.fromList([...png, 42]);
      final existingPage = writePage(task.path, '1/0.png', existingBytes);

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      appdata.favoriteTags = {'from-cloud'};
      final archivePath = await exportDataToFile(
          false, '${root.path}/n9-$now.picadata',
          version: now);
      addTearDown(() {
        final f = File(archivePath);
        if (f.existsSync()) f.deleteSync();
      });
      dav.files['/$now.picadata'] = File(archivePath).readAsBytesSync();
      appdata.favoriteTags = {};
      appdata.settings[45] = dav.config;

      expect(await Webdav.downloadData(), isTrue);
      await Future.delayed(const Duration(milliseconds: 300));
      expect(manager.downloading.single, same(task));
      expect(existingPage.readAsBytesSync(), existingBytes);
      expect(appdata.favoriteTags, contains('from-cloud'));
      expect(dav.writes, isEmpty);

      // The surviving task must still be able to resume and finish cleanly.
      task.start();
      expect(await task.result.future, isTrue);
      expect(existingPage.readAsBytesSync(), existingBytes);
      expect(File('${task.path}/1/1.png').readAsBytesSync(), png);
      expect(File('${task.path}/2/0.png').readAsBytesSync(), png);
      expect(File('${task.path}/2/1.png').readAsBytesSync(), png);
      appdata.favoriteTags.clear();
    }, skip: zipMissing);

    test('truncated image bytes fail first attempt and recover on next retry',
        () async {
      var serveBroken = true;
      final truncatedPng = Uint8List.sublistView(png, 0, 12);
      final task1 = _TestDownloadingItem.create(
        chapters: false,
        load: (link, _) => serveBroken && link == 'd' ? truncatedPng : png,
      );
      manager.downloading.add(task1);
      task1.start();
      expect(await task1.result.future, isFalse);
      // Page 0 succeeded, page 1 was truncated and must not exist as a page.
      expect(File('${task1.path}/0.png').readAsBytesSync(), png);
      expect(File('${task1.path}/1.png').existsSync(), isFalse);

      // Next attempt recovers without re-downloading valid page 0.
      serveBroken = false;
      manager.downloading.clear();
      final task2 = _TestDownloadingItem.create(
        chapters: false,
        load: (_, __) => png,
      );
      manager.downloading.add(task2);
      task2.start();
      expect(await task2.result.future, isTrue);
      expect(task2.requests, ['d']);
      expect(File('${task2.path}/0.png').readAsBytesSync(), png);
      expect(File('${task2.path}/1.png').readAsBytesSync(), png);
    });

    test('corrupted newDownload.json does not destroy downloaded library files',
        () async {
      final libPath = manager.path!;
      insertFinishedComic(libPath, 'safe', 'safe');
      final beforeComic = snapshotDir(Directory('$libPath/safe'));
      manager.dispose();

      // Half-written JSON file from interrupted save.
      File('$libPath/newDownload.json').writeAsStringSync('{"downloading": [{"id":');
      await manager.init();

      expect(manager.isExists('src-safe'), isTrue);
      expectDirBytesEqual(Directory('$libPath/safe'), beforeComic);
      expect(manager.downloading, isEmpty);
    });

    test(
        'canceling an incremental chapter download keeps previously downloaded chapters intact',
        () async {
      final libPath = manager.path!;
      insertFinishedComic(libPath, 'multi', 'multi', chapters: [1], pages: 2);
      final ep1Before = snapshotDir(Directory('$libPath/multi/1'));

      // Queue only chapter 2 for the already-existing comic.
      final task = _TestDownloadingItem.create(
        id: 'src-multi',
        directory: 'multi',
        links: {
          '2': ['x', 'y'],
        },
      );
      writePage(task.path, '2/0.png', png);
      manager.downloading.add(task);

      manager.cancel('src-multi');
      await Future.delayed(const Duration(milliseconds: 200));

      expect(manager.downloading, isEmpty);
      expect(manager.isExists('src-multi'), isTrue);
      expectDirBytesEqual(Directory('$libPath/multi/1'), ep1Before);
      expect(Directory('$libPath/multi/2').existsSync(), isFalse);
    });

    test('EH archive download without Content-Length must not silently finish',
        () async {
      final zipFile = File('${root.path}/eh-nolen.zip');
      if (zipFile.existsSync()) zipFile.deleteSync();
      final z = ZipFile.open(zipFile.path);
      for (int i = 0; i < 3; i++) {
        z.addFileFromBytes('$i.png', Uint8List.fromList([...png, i]));
      }
      z.close();
      final archiveBytes = zipFile.readAsBytesSync();
      addTearDown(() {
        if (zipFile.existsSync()) zipFile.deleteSync();
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.headers.chunkedTransferEncoding = true;
          await response.close();
          return;
        }
        response.statusCode = 200;
        response.add(archiveBytes);
        await response.close();
      });

      final folder = Directory('${manager.path}/ehbook')..createSync();
      File('${folder.path}/cover.jpg').writeAsBytesSync(png);
      final result = Completer<bool>();
      final item = EhDownloadingItem.fromMap({
        'gallery': {
          'title': 'ehbook',
          'type': '',
          'time': '',
          'uploader': '',
          'subTitle': '',
          'stars': 1.0,
          'rating': '',
          'coverPath': '',
          'favorite': false,
          'link': 'https://e-hentai.org/g/99/ab/',
          'maxPage': '3',
          'auth': {'archiveDownload': 'unused'},
          'tags': <String, dynamic>{},
        },
        'downloadType': 1,
        '_currentBytes': 0,
        '_totalBytes': 0,
        '_downloadLink': 'http://127.0.0.1:${server.port}/archive.zip',
        'id': '99',
        'type': 1,
        'directory': 'ehbook',
        '_downloadedNum': 0,
        '_downloadingEp': 0,
        'index': 0,
        'links': null,
      }, () {
        if (!result.isCompleted) result.complete(true);
      }, () {
        if (!result.isCompleted) result.complete(false);
      }, () async {}, '99');

      manager.downloading.add(item);
      item.start();
      final finished = await result.future.timeout(const Duration(seconds: 20));
      // Either fails cleanly or actually unpacked all 3 pages.
      if (finished) {
        for (int i = 0; i < 3; i++) {
          expect(File('${folder.path}/$i.png').readAsBytesSync(), [...png, i]);
        }
      } else {
        expect(File('${folder.path}/cover.jpg').readAsBytesSync(), png);
      }
    }, skip: zipMissing);
  });

  group('Change download directory (updatePath) acceptance', () {
    test('refused while download queue is non-empty, succeeds once queue clears',
        () async {
      final source = Directory(manager.path!);
      final target = createLibrary();
      final task = _TestDownloadingItem.create();
      manager.downloading.add(task);
      final page = writePage(task.path, '1/0.png', [...png, 9]);
      final beforeSource = snapshotDir(source);

      final res = await manager.updatePath(target.path);
      expect(res, isNot('ok'));
      expect(manager.path, source.path);
      expect(appdata.settings[22], source.path);
      expect(manager.downloading.single, same(task));
      expectDirBytesEqual(source, beforeSource);
      expect(target.listSync(), isEmpty);

      // Once queue is empty, switching succeeds byte-for-byte.
      manager.downloading.clear();
      expect(await manager.updatePath(target.path), 'ok');
      expect(File('${target.path}/test/1/0.png').readAsBytesSync(), [...png, 9]);
      expect(page.existsSync(), isFalse);
    });

    test('case-only folder collision at target keeps both libraries byte-exact',
        () async {
      final source = Directory(manager.path!);
      final target = createLibrary();
      // Ensure newDownload.json is already materialized before taking snapshot.
      await Future.delayed(const Duration(milliseconds: 1100));
      writePage(source.path, 'Book/0.png', [...png, 1]);
      writePage(target.path, 'book/0.png', [...png, 2]);
      final beforeSource = snapshotDir(source);
      final beforeTarget = snapshotDir(target);

      final res = await manager.updatePath(target.path);
      expect(res, isNot('ok'));
      expect(manager.path, source.path);
      expectDirBytesEqual(source, beforeSource);
      expectDirBytesEqual(target, beforeTarget);

      // Case-only difference on the same directory path is a safe no-op.
      final upper = source.path.toUpperCase();
      expect(await manager.updatePath(upper), 'ok');
      expectDirBytesEqual(source, beforeSource);
    }, skip: !Platform.isWindows);

    test('file-vs-directory name collision refuses transfer and recovers after',
        () async {
      final source = Directory(manager.path!);
      final target = createLibrary();
      await Future.delayed(const Duration(milliseconds: 1100));
      writePage(source.path, 'comicA/0.png', [...png, 5]);
      final blocker = File('${target.path}/comicA')
        ..writeAsStringSync('user-note');
      final beforeSource = snapshotDir(source);

      final res = await manager.updatePath(target.path);
      expect(res, isNot('ok'));
      expect(manager.path, source.path);
      expectDirBytesEqual(source, beforeSource);
      expect(blocker.readAsStringSync(), 'user-note');

      blocker.deleteSync();
      expect(await manager.updatePath(target.path), 'ok');
      expect(File('${target.path}/comicA/0.png').readAsBytesSync(), [...png, 5]);
    });
  });

  group('Local library deletion acceptance', () {
    test('deleteEpisode refuses last chapter and deletes only target chapter',
        () async {
      final libPath = manager.path!;
      insertFinishedComic(libPath, 'epbook', 'epbook', chapters: [1], pages: 2);
      final singleComic = (await manager.getComicOrNull('src-epbook'))!;
      final beforeEp1 = snapshotDir(Directory('$libPath/epbook/1'));

      final err = await manager.deleteEpisode(singleComic, 0);
      expect(err, isNotNull);
      expectDirBytesEqual(Directory('$libPath/epbook/1'), beforeEp1);
      expect((await manager.getComicOrNull('src-epbook'))!.downloadedEps, [0]);

      // Control: comic with 2 chapters can delete chapter 1 and keep chapter 2.
      insertFinishedComic(libPath, 'twoep', 'twoep', chapters: [1, 2], pages: 2);
      final twoComic = (await manager.getComicOrNull('src-twoep'))!;
      final beforeEp2 = snapshotDir(Directory('$libPath/twoep/2'));
      expect(await manager.deleteEpisode(twoComic, 0), isNull);
      expect(Directory('$libPath/twoep/1').existsSync(), isFalse);
      expectDirBytesEqual(Directory('$libPath/twoep/2'), beforeEp2);
      expect((await manager.getComicOrNull('src-twoep'))!.downloadedEps, [1]);
    });

    test(
        'failed delete of locked comic must not remove its DB entry while files stay on disk',
        () async {
      final libPath = manager.path!;
      insertFinishedComic(libPath, 'okbook', 'okbook', pages: 1);
      insertFinishedComic(libPath, 'locked', 'locked', pages: 2);
      final lockedDir = Directory('$libPath/locked');
      final beforeLocked = snapshotDir(lockedDir);

      // Control: unlocked comic deletes cleanly.
      await manager.delete(['src-okbook']);
      expect(manager.isExists('src-okbook'), isFalse);
      expect(Directory('$libPath/okbook').existsSync(), isFalse);

      // Lock a file in 'locked' so recursive delete fails on Windows.
      final handle = File('$libPath/locked/1.png').openSync();
      addTearDown(() {
        try {
          handle.closeSync();
        } catch (_) {}
      });

      var threw = false;
      try {
        await manager.delete(['src-locked']);
      } catch (_) {
        threw = true;
      }

      // Rule 1 & 2: if directory could not be deleted, either deletion failed
      // AND the comic's DB record + files remain consistent (not orphaned!).
      final filesStillOnDisk = lockedDir.existsSync();
      if (filesStillOnDisk) {
        expect(threw, isTrue, reason: 'delete must report failure when locked');
        expect(
          manager.isExists('src-locked'),
          isTrue,
          reason:
              'DB record must not be deleted before files are actually removed',
        );
        expectDirBytesEqual(lockedDir, beforeLocked);
      }
    }, skip: !Platform.isWindows);
  });
}
