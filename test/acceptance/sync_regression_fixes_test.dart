import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

import 'sync_harness.dart';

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

  test('R18 deleting a favorite does not retrieve a missing local cover', () async {
    final favorites = LocalFavoritesManager();
    final item = makeFavorite('gone')..coverPath = 'file://gone';
    favorites.createFolder('Gone');
    addTearDown(() => favorites.deleteFolder('Gone'));
    favorites.addComic('Gone', item);
    expect(favorites.comicExists('Gone', item.target, item.type.key), isTrue);
    favorites.deleteComic('Gone', item);
    await Future<void>.delayed(Duration.zero);
    expect(favorites.comicExists('Gone', item.target, item.type.key), isFalse);
  });

  test('R18 a cover I/O error does not undo a favorite deletion', () async {
    final favorites = LocalFavoritesManager();
    final item = makeFavorite('blocked')..coverPath = 'file://blocked';
    favorites.createFolder('Blocked');
    addTearDown(() => favorites.deleteFolder('Blocked'));
    favorites.addComic('Blocked', item);
    final outer = IOOverrides.current;
    var blocked = false;
    await IOOverrides.runZoned(() async {
      favorites.deleteComic('Blocked', item);
      await Future<void>.delayed(Duration.zero);
    }, createFile: (path) {
      if (path.contains('favoritesCover')) {
        blocked = true;
        throw const FileSystemException('blocked');
      }
      return outer!.createFile(path);
    });
    expect(blocked, isTrue);
    expect(favorites.comicExists('Blocked', item.target, item.type.key), isFalse);
  });

  void insertComic(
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

  group('FileDownloader unknown-size fault handling', () {
    test(
        'unknown-size mid-transfer disconnect fails without leaving partial file and recovers',
        () async {
      final data = List<int>.generate(32 * 1024, (i) => (i * 29 + 5) % 251);
      var mode = 'drop';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.headers.chunkedTransferEncoding = true;
          await response.close();
          return;
        }
        if (mode == 'empty') {
          response.statusCode = 200;
          response.headers.chunkedTransferEncoding = true;
          await response.close();
          return;
        }
        if (mode == 'drop') {
          final socket = await response.detachSocket(writeHeaders: false);
          final half = data.sublist(0, data.length ~/ 2);
          socket.write(
              'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'
              '${half.length.toRadixString(16)}\r\n');
          socket.add(half);
          socket.write('\r\n');
          await socket.flush();
          socket.destroy();
          return;
        }
        response.statusCode = 200;
        response.headers.chunkedTransferEncoding = true;
        response.add(data);
        await response.close();
      });

      final file = File('${manager.path}/unknown-drop/archive.zip');
      // 1. Mid-transfer disconnect in unknown-size mode must fail and leave no target file.
      await expectLater(
        FileDownloader(
                'http://127.0.0.1:${server.port}/a.zip', file.path, null)
            .start()
            .drain<void>(),
        throwsA(anything),
      );
      expect(file.existsSync(), isFalse);
      expect(File('${file.path}.part').existsSync(), isFalse);

      // 2. Empty 0-byte response without Content-Length must also fail.
      mode = 'empty';
      await expectLater(
        FileDownloader(
                'http://127.0.0.1:${server.port}/a.zip', file.path, null)
            .start()
            .drain<void>(),
        throwsA(anything),
      );
      expect(file.existsSync(), isFalse);

      // 3. Subsequent clean chunked response downloads completely byte-for-byte.
      mode = 'ok';
      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', file.path, null)
          .start()
          .drain<void>();
      expect(file.readAsBytesSync(), data);
      expect(File('${file.path}.part').existsSync(), isFalse);
    });
  });

  group('DownloadManager batch delete & deleteEpisode lock safety', () {
    test(
        'batch delete removes unlocked comics even when one comic is locked, keeping locked comic intact',
        () async {
      final libPath = manager.path!;
      insertComic(libPath, 'ok1', 'ok1', pages: 1);
      insertComic(libPath, 'locked', 'locked', pages: 2);
      insertComic(libPath, 'ok2', 'ok2', pages: 1);
      final lockedDir = Directory('$libPath/locked');
      final beforeLocked = snapshotDir(lockedDir);

      final lock = File('$libPath/locked/1.png').openSync();
      addTearDown(() {
        try {
          lock.closeSync();
        } catch (_) {}
      });

      await expectLater(
        manager.delete(['src-ok1', 'src-locked', 'src-ok2']),
        throwsA(anything),
      );

      // Unlocked items before and after the locked one are deleted cleanly.
      expect(manager.isExists('src-ok1'), isFalse);
      expect(Directory('$libPath/ok1').existsSync(), isFalse);
      expect(manager.isExists('src-ok2'), isFalse);
      expect(Directory('$libPath/ok2').existsSync(), isFalse);

      // Locked item stays untouched on disk and in DB.
      expect(manager.isExists('src-locked'), isTrue);
      expectDirBytesEqual(lockedDir, beforeLocked);
    }, skip: !Platform.isWindows);

    test(
        'deleteEpisode leaves episode files byte-intact and DB unchanged when a page is locked',
        () async {
      final libPath = manager.path!;
      insertComic(libPath, 'ep-lock', 'ep-lock', chapters: [1, 2], pages: 2);
      final comic = (await manager.getComicOrNull('src-ep-lock'))!;
      final ep1Dir = Directory('$libPath/ep-lock/1');
      final beforeEp1 = snapshotDir(ep1Dir);

      final lock = File('$libPath/ep-lock/1/1.png').openSync();
      addTearDown(() {
        try {
          lock.closeSync();
        } catch (_) {}
      });

      final err = await manager.deleteEpisode(comic, 0);
      expect(err, isNotNull);
      expectDirBytesEqual(ep1Dir, beforeEp1);
      expect(
        (await manager.getComicOrNull('src-ep-lock'))!.downloadedEps,
        [0, 1],
      );
    }, skip: !Platform.isWindows);
  });

  group('DownloadManager.checkLibrary large library & image check', () {
    test(
        'checkLibrary validates 1200 valid PNGs quickly and still rejects 1 truncated page',
        () async {
      final staged = createLibrary();
      final db = sqlite3.open('${staged.path}/download.db');
      db.execute('''
        create table download (
          id text primary key,
          title text,
          subtitle text,
          time int,
          directory text,
          size int,
          json text
        )
      ''');
      db.dispose();

      // 12 comics x 100 pages = 1200 valid images.
      for (int c = 0; c < 12; c++) {
        insertComic(staged.path, 'big$c', 'big$c', pages: 100);
      }

      final sw = Stopwatch()..start();
      expect(await DownloadManager.checkLibrary(staged), isTrue);
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(10000),
        reason: '1200 images took ${sw.elapsedMilliseconds}ms',
      );

      // Truncate a single image near the end to 12 bytes -> must reject.
      File('${staged.path}/big11/99.png')
          .writeAsBytesSync(Uint8List.sublistView(png, 0, 12));
      await expectLater(
        DownloadManager.checkLibrary(staged),
        throwsA(isA<UnusableLibrary>()),
      );
    });
  });

  group('LocalFavoritesManager related edge cases', () {
    test(
        'deleteFolder removes folder_order atomically and keeps metadata on missing folder',
        () {
      final fav = LocalFavoritesManager();
      fav.createFolder('Alpha');
      fav.createFolder('Beta');
      fav.updateOrder({'Alpha': 50, 'Beta': 10});
      fav.insertFolderSync(FolderSync('Alpha', 'picacg', '{"id":"1"}'));
      expect(fav.folderNames.indexOf('Alpha'),
          greaterThan(fav.folderNames.indexOf('Beta')));

      // Deleting a non-existent folder throws without touching existing syncs.
      expect(() => fav.deleteFolder('NoSuchFolder'), throwsA(anything));
      expect(fav.folderSync.any((s) => s.folderName == 'Alpha'), isTrue);

      // Deleting Alpha clears its folder_sync and folder_order; recreating Alpha
      // gets default order (0) instead of inheriting stale 50.
      fav.deleteFolder('Alpha');
      expect(fav.folderSync.any((s) => s.folderName == 'Alpha'), isFalse);
      fav.createFolder('Alpha');
      expect(
        fav.folderNames.indexOf('Alpha'),
        lessThan(fav.folderNames.indexOf('Beta')),
        reason: 'recreated folder must not inherit stale folder_order',
      );

      fav.deleteFolder('Alpha');
      fav.deleteFolder('Beta');
    });

    test(
        'rename supports case-only self-rename and rejects reserved names without mutation',
        () {
      final fav = LocalFavoritesManager();
      fav.createFolder('First');
      fav.createFolder('MixedCase');
      fav.addComic('MixedCase', makeFavorite('m1'));
      fav.insertFolderSync(FolderSync('MixedCase', 'jm', '{"id":"2"}'));
      fav.updateOrder({'First': 5, 'MixedCase': 15});

      // Reserved table names are rejected without changing state.
      expect(() => fav.rename('MixedCase', 'folder_order'), throwsA(anything));
      expect(() => fav.rename('MixedCase', 'FOLDER_SYNC'), throwsA(anything));
      expect(fav.comicExists('MixedCase', 'm1', 0), isTrue);

      // Case-only self-rename succeeds and preserves comics, sync and order.
      fav.rename('MixedCase', 'mixedcase');
      expect(fav.folderNames.contains('mixedcase'), isTrue);
      expect(fav.comicExists('mixedcase', 'm1', 0), isTrue);
      expect(fav.folderSync.any((s) => s.folderName == 'mixedcase'), isTrue);
      expect(
        fav.folderNames.indexOf('mixedcase'),
        greaterThan(fav.folderNames.indexOf('First')),
      );

      fav.deleteFolder('mixedcase');
      fav.deleteFolder('First');
    });

    test(
        'reorder updates order atomically without dropping comics absent from input list',
        () {
      final fav = LocalFavoritesManager();
      fav.createFolder('Partial');
      final a = makeFavorite('same-id', type: 0);
      final b = makeFavorite('same-id', type: 1);
      final extra = makeFavorite('extra-id', type: 0);
      fav.addComic('Partial', a);
      fav.addComic('Partial', b);
      fav.addComic('Partial', extra);

      // Reorder only a & b (different types, same target): extra must remain.
      fav.reorder([b, a], 'Partial');
      final all = fav.getAllComics('Partial');
      expect(all.length, 3);
      expect(all[0].type, b.type);
      expect(all[1].type, a.type);
      expect(all.any((c) => c.target == 'extra-id'), isTrue);

      fav.deleteFolder('Partial');
    });
  });

  group('importBackup incremental comic_source rollback', skip: zipMissing, () {
    test(
        'failed non-manual import rolls back added comic_source files and in-memory firstUse',
        () async {
      // Export a backup containing a new comic source file.
      final srcDir = Directory('${root.path}/comic_source');
      final remoteJs = File('${srcDir.path}/added_from_backup.js')
        ..writeAsStringSync('// remote source');
      HistoryManager().addHistory(makeHistory('inc-h', page: 2));
      ImageFavoriteManager.add(
          const ImageFavorite('inc-img', 'c', 't', 1, 1, {}));
      appdata.favoriteTags = {'inc-tag'};
      appdata.blockingKeyword = ['inc-block'];
      final backupPath = await exportDataToFile(
        false,
        '${root.path}/inc-backup.picadata',
        version: 1,
      );
      addTearDown(() {
        final f = File(backupPath);
        if (f.existsSync()) f.deleteSync();
      });

      // Reset local state to clean with higher version so useSettings == false.
      remoteJs.deleteSync();
      HistoryManager().remove('inc-h');
      ImageFavoriteManager.delete(
          const ImageFavorite('inc-img', 'c', 't', 1, 1, {}));
      appdata.settings[46] = '999';
      appdata.favoriteTags = {'local-tag'};
      appdata.blockingKeyword = ['local-block'];

      // Block writing settings so importBackup fails right at persistence.
      final settingsFile = File('${root.path}/settings');
      if (settingsFile.existsSync()) settingsFile.deleteSync();
      final blocker = Directory(settingsFile.path)..createSync();
      addTearDown(() {
        if (blocker.existsSync()) blocker.deleteSync(recursive: true);
      });

      expect(await importData(backupPath), isFalse);
      blocker.deleteSync();

      expect(remoteJs.existsSync(), isFalse,
          reason: 'incrementally copied comic_source file must be rolled back');
      expect(HistoryManager().findSync('inc-h'), isNull);
      expect(ImageFavoriteManager.exist('inc-img', 1, 1), isFalse);
      expect(appdata.favoriteTags, {'local-tag'});
      expect(appdata.blockingKeyword, ['local-block']);
    });
  });
}
