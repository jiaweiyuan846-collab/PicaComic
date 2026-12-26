import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/file_downloader.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

Future<void> _unpackZip(String zipPath, String outDir) =>
    Isolate.run(() => ZipFile.openAndExtract(zipPath, outDir));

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
    appdata.favoriteTags = {};
    appdata.blockingKeyword = [];
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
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

  void insertComic(String libPath, String id, String dirName, {int pages = 2}) {
    final comicDir = Directory('$libPath/$dirName')..createSync(recursive: true);
    File('${comicDir.path}/cover.jpg').writeAsBytesSync(png);
    for (int i = 0; i < pages; i++) {
      File('${comicDir.path}/$i.png').writeAsBytesSync([...png, i]);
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
          'downloadedEps': [0],
          'chapters': null,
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

  group('Review #1: FileDownloader Range validation & 200 fallback', () {
    test(
        'server ignoring Range with 200 full body or mismatched Content-Range falls back to clean single-stream download',
        () async {
      final data = List<int>.generate(64 * 1024, (i) => (i * 37 + 11) % 251);
      var mode = 'range206';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = data.length;
          await response.close();
          return;
        }
        final rangeHeader = request.headers.value('range');
        if (mode == 'range206' && rangeHeader != null) {
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader)!;
          final start = int.parse(m[1]!);
          final end = int.parse(m[2]!);
          response.statusCode = 206;
          response.headers.set('content-range', 'bytes $start-$end/${data.length}');
          response.contentLength = end - start + 1;
          response.add(data.sublist(start, end + 1));
          await response.close();
          return;
        }
        if (mode == 'bad206' && rangeHeader != null) {
          // Claims 206, but Content-Range ignores requested offset and sends whole file.
          response.statusCode = 206;
          response.headers.set('content-range', 'bytes 0-${data.length - 1}/${data.length}');
          response.contentLength = data.length;
          response.add(data);
          await response.close();
          return;
        }
        // mode == 'ignore200' or plain GET without Range: return 200 + whole file.
        response.statusCode = 200;
        response.contentLength = data.length;
        response.add(data);
        await response.close();
      });

      // Control: compliant 206 with matching Content-Range succeeds byte-for-byte.
      final okFile = File('${manager.path}/r1-ok/archive.zip');
      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', okFile.path, null)
          .start()
          .drain<void>();
      expect(okFile.readAsBytesSync(), data);

      // Fault A: resuming from 16KB when server ignores Range and replies 200 + full body.
      // Old code wrote the full 64KB starting at offset 16384 -> corrupt 80KB file!
      mode = 'ignore200';
      final f200 = File('${manager.path}/r1-200/archive.zip')
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List(data.length)
          ..setRange(0, 16384, data.sublist(0, 16384)));
      File('${f200.path}.download').writeAsStringSync('0-${data.length}-16384');
      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', f200.path, null)
          .start()
          .drain<void>();
      expect(f200.lengthSync(), data.length);
      expect(f200.readAsBytesSync(), data);
      expect(File('${f200.path}.download').existsSync(), isFalse);

      // Fault B: server replies 206 but Content-Range does not match requested range.
      mode = 'bad206';
      final fBad = File('${manager.path}/r1-bad206/archive.zip')
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List(data.length)
          ..setRange(0, 16384, data.sublist(0, 16384)));
      File('${fBad.path}.download').writeAsStringSync('0-${data.length}-16384');
      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', fBad.path, null)
          .start()
          .drain<void>();
      expect(fBad.lengthSync(), data.length);
      expect(fBad.readAsBytesSync(), data);
      expect(File('${fBad.path}.download').existsSync(), isFalse);
    });
  });

  group('Review #2: FileDownloader status file write throttling & speed', () {
    test(
        'throttles .download status writes instead of flushing every 16KB and still resumes cleanly',
        () async {
      // 4 MB payload over localhost (256 x 16KB chunks).
      final data = Uint8List(4 * 1024 * 1024);
      for (int i = 0; i < data.length; i++) {
        data[i] = (i * 17 + 3) & 0xff;
      }
      var dropOnce = false;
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
        final slice = Uint8List.sublistView(data, start, end + 1);
        if (dropOnce) {
          dropOnce = false;
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 206 Partial Content\r\n'
              'content-range: bytes $start-$end/${data.length}\r\n'
              'content-length: ${slice.length}\r\n\r\n');
          socket.add(Uint8List.sublistView(slice, 0, slice.length ~/ 2));
          await socket.flush();
          socket.destroy();
          return;
        }
        response.statusCode = 206;
        response.headers.set('content-range', 'bytes $start-$end/${data.length}');
        response.contentLength = slice.length;
        // Stream in 16KB slices to trigger per-chunk flush path.
        const step = 16 * 1024;
        for (int off = 0; off < slice.length; off += step) {
          final stop = (off + step > slice.length) ? slice.length : off + step;
          response.add(Uint8List.sublistView(slice, off, stop));
        }
        await response.close();
      });

      final dir = Directory('${manager.path}/r2-throttle')..createSync(recursive: true);
      final file = File('${dir.path}/payload.bin');
      var tmpEvents = 0;
      final sub = dir.watch().listen((event) {
        if (event.path.endsWith('.download.tmp')) {
          tmpEvents++;
        }
      });
      addTearDown(sub.cancel);

      await FileDownloader(
              'http://127.0.0.1:${server.port}/payload.bin', file.path, null)
          .start()
          .drain<void>();
      await Future.delayed(const Duration(milliseconds: 50));

      expect(file.readAsBytesSync(), data);
      // Old code writes .download.tmp ~256 times for 4MB (generating hundreds of events).
      // Throttled code writes at most a handful of times per second.
      expect(
        tmpEvents,
        lessThan(30),
        reason: 'Status file was rewritten too frequently ($tmpEvents events for 4MB)',
      );

      // Interrupt mid-transfer -> status file must be flushed on error so resume works
      // without corrupting offsets.
      dropOnce = true;
      final resumeFile = File('${manager.path}/r2-resume/payload.bin');
      await expectLater(
        FileDownloader('http://127.0.0.1:${server.port}/payload.bin',
                resumeFile.path, null)
            .start()
            .drain<void>(),
        throwsA(anything),
      );
      expect(File('${resumeFile.path}.download').existsSync(), isTrue);
      await FileDownloader('http://127.0.0.1:${server.port}/payload.bin',
              resumeFile.path, null)
          .start()
          .drain<void>();
      expect(resumeFile.readAsBytesSync(), data);
      expect(File('${resumeFile.path}.download').existsSync(), isFalse);
    });
  });

  group('Review #3: importBackup does not hold SQLite transactions across awaits',
      skip: zipMissing, () {
    test(
        'concurrent history and favorite transactions during importBackup are not rolled back or blocked',
        () async {
      final prevLib = manager.path!;
      final tempLib = createLibrary();
      manager.dispose();
      appdata.settings[22] = tempLib.path;
      await manager.init();
      insertComic(tempLib.path, 'impbook', 'impbook', pages: 1);
      HistoryManager().addHistory(makeHistory('from-backup-h', page: 3));
      LocalFavoritesManager().createFolder('BackupShelf');
      LocalFavoritesManager()
          .addComic('BackupShelf', makeFavorite('from-backup-f'));
      final backupPath = await exportDataToFile(
          true, '${root.path}/review3.picadata',
          version: 50);
      addTearDown(() {
        if (File(backupPath).existsSync()) File(backupPath).deleteSync();
      });

      HistoryManager().remove('from-backup-h');
      LocalFavoritesManager().deleteFolder('BackupShelf');
      manager.dispose();
      appdata.settings[22] = prevLib;
      await manager.init();

      insertComic(prevLib, 'localbook', 'localbook', pages: 1);
      LocalFavoritesManager().createFolder('LiveShelf');
      final f1 = makeFavorite('live-1');
      final f2 = makeFavorite('live-2');
      LocalFavoritesManager().addComic('LiveShelf', f1);
      LocalFavoritesManager().addComic('LiveShelf', f2);
      addTearDown(() {
        HistoryManager().remove('live-during-import');
        if (LocalFavoritesManager().folderNames.contains('LiveShelf')) {
          LocalFavoritesManager().deleteFolder('LiveShelf');
        }
        if (LocalFavoritesManager().folderNames.contains('BackupShelf')) {
          LocalFavoritesManager().deleteFolder('BackupShelf');
        }
      });

      // Block settings write so importBackup fails AFTER replaceLibrary completes.
      final settingsFile = File('${root.path}/settings');
      if (settingsFile.existsSync()) settingsFile.deleteSync();
      final blocker = Directory(settingsFile.path)..createSync();
      addTearDown(() {
        if (blocker.existsSync()) blocker.deleteSync(recursive: true);
      });

      // Hook into DownloadManager listener fired mid-import (inside replaceLibrary).
      // Simulate a reader saving history AND a favorite reorder (which starts a SQLite txn).
      var ranDuringImport = false;
      Object? concurrentError;
      void onLibChange() {
        if (ranDuringImport) return;
        ranDuringImport = true;
        try {
          HistoryManager()
              .addHistory(makeHistory('live-during-import', page: 9));
          LocalFavoritesManager().reorder([f2, f1], 'LiveShelf');
        } catch (e) {
          concurrentError = e;
        }
      }

      manager.addListener(onLibChange);
      addTearDown(() => manager.removeListener(onLibChange));

      FileSelectorPlatform.instance = TestFilePicker(backupPath);
      expect(await importData(), isFalse);
      blocker.deleteSync();

      expect(ranDuringImport, isTrue);
      // Old code held BEGIN IMMEDIATE on both DBs across replaceLibrary ->
      // reorder() failed with "cannot start a transaction within a transaction"
      // and addHistory() was rolled back when importData failed!
      expect(
        concurrentError,
        isNull,
        reason: 'Concurrent DB transaction during importBackup threw: $concurrentError',
      );
      expect(
        HistoryManager().findSync('live-during-import')?.page,
        9,
        reason: 'Concurrent history write during failed import must not be rolled back',
      );
      expect(
        LocalFavoritesManager().getAllComics('LiveShelf').map((c) => c.target),
        ['live-2', 'live-1'],
      );
      expect(HistoryManager().findSync('from-backup-h'), isNull);
      expect(LocalFavoritesManager().folderNames.contains('BackupShelf'), isFalse);

      // Control: once unblocked, import succeeds cleanly.
      manager.removeListener(onLibChange);
      expect(await importData(), isTrue);
      expect(HistoryManager().findSync('from-backup-h')?.page, 3);
      expect(LocalFavoritesManager().folderNames.contains('BackupShelf'), isTrue);
      HistoryManager().remove('from-backup-h');
    });
  });

  group('Review #4: .pica-del-* crash recovery & backup export exclusion', () {
    test(
        'startup restores .pica-del-* when DB record still exists, deletes orphan .pica-del-*, and export skips .pica-del-*',
        () async {
      final libPath = manager.path!;
      insertComic(libPath, 'alive', 'alive', pages: 2);
      final beforeAlive = snapshotDir(Directory('$libPath/alive'));

      // 1. Simulate crash after renaming 'alive' to .pica-del-* while DB row still exists
      insertComic(libPath, 'tracked', 'tracked', pages: 1);
      final beforeTracked = snapshotDir(Directory('$libPath/tracked'));
      Directory('$libPath/alive').renameSync('$libPath/.pica-del-token-41');
      Directory('$libPath/tracked').renameSync('$libPath/.pica-del-token-42');
      final db = sqlite3.open('$libPath/download.db');
      try {
        for (final row in [
          ['.pica-del-token-41', 'alive', 'src-alive', null],
          ['.pica-del-token-42', 'tracked', 'src-tracked', null],
          ['.pica-del-orphan-123', 'gone', 'src-gone', null],
        ]) {
          db.execute(
            'INSERT INTO pending_delete (staged, target, id, ep) VALUES (?, ?, ?, ?)',
            row,
          );
        }
      } finally {
        db.dispose();
      }
      // 2. Also plant an orphan .pica-del-* whose DB row is already gone.
      final orphan = Directory('$libPath/.pica-del-orphan-123')..createSync();
      File('${orphan.path}/0.png').writeAsBytesSync(png);

      // Restart DownloadManager -> should restore both live comics and remove orphan.
      manager.dispose();
      await manager.init();

      expect(Directory('$libPath/alive').existsSync(), isTrue,
          reason: 'Startup must restore .pica-del-* back when DB record still exists');
      expectDirBytesEqual(Directory('$libPath/alive'), beforeAlive);
      expect(Directory('$libPath/.pica-del-token-41').existsSync(), isFalse);
      expect(Directory('$libPath/tracked').existsSync(), isTrue,
          reason: 'Startup must restore tracked pending_delete folder when DB record exists');
      expectDirBytesEqual(Directory('$libPath/tracked'), beforeTracked);
      expect(Directory('$libPath/.pica-del-token-42').existsSync(), isFalse);
      expect(orphan.existsSync(), isFalse,
          reason: 'Startup must delete orphan .pica-del-* when DB record is gone');

      // 3. Export backup while a lingering .pica-del-* exists -> must NOT pack it into zip.
      if (zipMissing == null) {
        final lingering = Directory('$libPath/.pica-del-lingering')..createSync();
        File('${lingering.path}/0.png').writeAsBytesSync(png);
        final outPath = '${root.path}/review4-export.picadata';
        await exportDataToFile(true, outPath);
        addTearDown(() {
          if (File(outPath).existsSync()) File(outPath).deleteSync();
        });

        final unpacked = root.createTempSync('review4-unpacked-');
        addTearDown(() => unpacked.deleteSync(recursive: true));
        await _unpackZip(outPath, unpacked.path);
        final entries = unpacked
            .listSync(recursive: true)
            .map((e) => e.path.replaceAll('\\', '/'))
            .toList();
        expect(
          entries.any((p) => p.contains('.pica-del-')),
          isFalse,
          reason: 'exportDataToFile must skip .pica-del-* folders: $entries',
        );
        expect(entries.any((p) => p.endsWith('/alive/0.png')), isTrue);
      }
    });
  });
}
