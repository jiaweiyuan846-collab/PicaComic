import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/ios_files_backup.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

void main() {
  late Directory root;
  late ExtendedFakeWebdav server;
  final manager = DownloadManager();
  final site = Uri.parse('https://login.example/');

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
    server = ExtendedFakeWebdav();
    await server.start();
    resetSync();
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.favoriteTags = {};
    appdata.blockingKeyword = [];
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    await server.stop();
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

  void setCookie(String v) => SingleInstanceCookieJar.instance!
      .saveFromResponse(site, [Cookie('sid', v)]);

  String? getCookie() => SingleInstanceCookieJar.instance!
      .loadForRequest(site)
      .firstOrNull
      ?.value;

  String downloadRecord(String name) => jsonEncode({
        'comicSize': 1.0,
        'downloadedEps': [0],
        'chapters': null,
        'id': 'src-$name',
        'name': name,
        'subTitle': '',
        'tags': <String>[],
        'sourceKey': 'src',
        'sourceName': 'Source',
        'cover': '',
        'comicId': name,
      });

  void seedDownloadedComic(String libPath, String name, {int pages = 2}) {
    final dir = Directory('$libPath/$name')..createSync(recursive: true);
    File('${dir.path}/cover.jpg').writeAsBytesSync(png);
    for (int i = 0; i < pages; i++) {
      File('${dir.path}/$i.png').writeAsBytesSync([...png, i]);
    }
    final db = sqlite3.open('$libPath/download.db');
    try {
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
        'src-$name',
        name,
        '',
        1700000000000,
        name,
        1.0,
        downloadRecord(name),
      ]);
    } finally {
      db.dispose();
    }
  }

  /// Exports a real backup containing one comic `new` plus distinct remote
  /// history/favorite/tag/cookie data, then restores local state to clean.
  Future<String> buildFullBackup({
    required String tag,
    required String historyTarget,
    required String favTarget,
    String cookieVal = 'remote-cookie',
    int version = 105,
  }) async {
    final prevLib = manager.path!;
    final prevTags = Set<String>.from(appdata.favoriteTags);
    final prevBlock = List<String>.from(appdata.blockingKeyword);
    final prevCookie = getCookie();

    final tempLib = createLibrary();
    manager.dispose();
    appdata.settings[22] = tempLib.path;
    await manager.init();
    seedDownloadedComic(tempLib.path, 'new', pages: 2);

    HistoryManager().addHistory(makeHistory(historyTarget, page: 4));
    if (!LocalFavoritesManager().folderNames.contains('RemoteShelf')) {
      LocalFavoritesManager().createFolder('RemoteShelf');
    }
    LocalFavoritesManager().addComic('RemoteShelf', makeFavorite(favTarget));
    appdata.favoriteTags = {tag};
    appdata.blockingKeyword = ['block-$tag'];
    setCookie(cookieVal);

    final outPath = '${root.path}/backup-$tag-$version.picadata';
    await exportDataToFile(true, outPath, version: version);

    // Clean temporary remote entries from live DBs.
    HistoryManager().remove(historyTarget);
    LocalFavoritesManager().deleteFolder('RemoteShelf');
    appdata.favoriteTags = prevTags;
    appdata.blockingKeyword = prevBlock;
    SingleInstanceCookieJar.instance!.deleteAll();
    if (prevCookie != null) setCookie(prevCookie);

    manager.dispose();
    appdata.settings[22] = prevLib;
    await manager.init();
    return outPath;
  }

  group('Manual import & full library restore acceptance', skip: zipMissing, () {
    test(
        'N7: locked file in current library aborts import and leaves ALL data untouched',
        () async {
      final libPath = manager.path!;
      final backupPath = await buildFullBackup(
        tag: 'n7-remote',
        historyTarget: 'n7-hist',
        favTarget: 'n7-fav',
      );
      addTearDown(() => File(backupPath).deleteSync());

      seedDownloadedComic(libPath, 'oldA', pages: 1);
      seedDownloadedComic(libPath, 'oldZ', pages: 1);
      final beforeOldA = snapshotDir(Directory('$libPath/oldA'));
      final beforeOldZ = snapshotDir(Directory('$libPath/oldZ'));
      appdata.favoriteTags = {'local-only'};
      appdata.blockingKeyword = ['local-block'];
      setCookie('local-cookie');
      appdata.settings[46] = '10';

      // Lock a file in oldZ so replaceLibrary fails midway after moving oldA.
      final lock = File('$libPath/oldZ/0.png').openSync();
      addTearDown(() {
        try {
          lock.closeSync();
        } catch (_) {}
      });

      FileSelectorPlatform.instance = TestFilePicker(backupPath);
      expect(await importData(), isFalse);

      // Both comics must survive byte-for-byte; no new comic installed.
      expectDirBytesEqual(Directory('$libPath/oldA'), beforeOldA);
      expectDirBytesEqual(Directory('$libPath/oldZ'), beforeOldZ);
      expect(manager.isExists('src-oldA'), isTrue);
      expect(manager.isExists('src-oldZ'), isTrue);
      expect(manager.isExists('src-new'), isFalse);
      expect(Directory('$libPath/new').existsSync(), isFalse);
      expect(getCookie(), 'local-cookie');
      expect(appdata.settings[46], '10');
      // Rule 2: a failed import must NOT leave history/favorites/tags half-merged!
      expect(
        HistoryManager().findSync('n7-hist'),
        isNull,
        reason: 'Failed import must not leave remote history committed',
      );
      expect(
        LocalFavoritesManager().folderNames.contains('RemoteShelf'),
        isFalse,
        reason: 'Failed import must not leave remote favorites committed',
      );
      expect(appdata.favoriteTags, {'local-only'});
      expect(appdata.blockingKeyword, ['local-block']);
    }, skip: !Platform.isWindows || zipMissing != null);

    test(
        'settings write failure during manual import rolls back history, favorites, tags and downloads',
        () async {
      final libPath = manager.path!;
      final backupPath = await buildFullBackup(
        tag: 'writefail',
        historyTarget: 'wf-hist',
        favTarget: 'wf-fav',
      );
      addTearDown(() => File(backupPath).deleteSync());

      seedDownloadedComic(libPath, 'keep', pages: 1);
      final beforeKeep = snapshotDir(Directory('$libPath/keep'));
      appdata.favoriteTags = {'stay-tag'};
      appdata.blockingKeyword = ['stay-block'];
      setCookie('stay-cookie');
      appdata.settings[46] = '7';

      final settingsFile = File('${root.path}/settings');
      if (settingsFile.existsSync()) settingsFile.deleteSync();
      final blocker = Directory(settingsFile.path)..createSync();
      addTearDown(() {
        if (blocker.existsSync()) blocker.deleteSync(recursive: true);
      });

      FileSelectorPlatform.instance = TestFilePicker(backupPath);
      expect(await importData(), isFalse);
      blocker.deleteSync();

      expectDirBytesEqual(Directory('$libPath/keep'), beforeKeep);
      expect(manager.isExists('src-keep'), isTrue);
      expect(manager.isExists('src-new'), isFalse);
      expect(getCookie(), 'stay-cookie');
      expect(appdata.settings[46], '7');
      // Rule 2: in-memory tags/blockingKeyword AND DBs must also stay intact!
      expect(
        appdata.favoriteTags,
        {'stay-tag'},
        reason: 'favoriteTags must roll back when importData fails',
      );
      expect(
        appdata.blockingKeyword,
        ['stay-block'],
        reason: 'blockingKeyword must roll back when importData fails',
      );
      expect(
        HistoryManager().findSync('wf-hist'),
        isNull,
        reason: 'history.db must not stay half-merged when importData fails',
      );
      expect(
        LocalFavoritesManager().folderNames.contains('RemoteShelf'),
        isFalse,
        reason:
            'local_favorite.db must not stay half-merged when importData fails',
      );

      // Recovery: next attempt succeeds cleanly.
      expect(await importData(), isTrue);
      expect(manager.isExists('src-new'), isTrue);
      expect(getCookie(), 'remote-cookie');
      HistoryManager().remove('wf-hist');
      LocalFavoritesManager().deleteFolder('RemoteShelf');
    });

    test(
        'backup with truncated image (only first 12 bytes of PNG) must not replace healthy library',
        () async {
      final libPath = manager.path!;
      final goodBackupPath = await buildFullBackup(
        tag: 'truncimg',
        historyTarget: 'ti-hist',
        favTarget: 'ti-fav',
      );
      addTearDown(() => File(goodBackupPath).deleteSync());

      final goodBytes = File(goodBackupPath).readAsBytesSync();
      final badBytes = await repackZip(root, goodBytes, (unpacked) {
        final libDir = unpacked
            .listSync()
            .whereType<Directory>()
            .singleWhere((d) => !d.path.endsWith('comic_source'));
        // Replace page 0 with only the first 12 bytes of a PNG (non-empty!).
        File('${libDir.path}/new/0.png')
            .writeAsBytesSync(Uint8List.sublistView(png, 0, 12));
      });
      final badPath = '${root.path}/trunc-page.picadata';
      File(badPath).writeAsBytesSync(badBytes);
      addTearDown(() => File(badPath).deleteSync());

      seedDownloadedComic(libPath, 'healthy', pages: 2);
      final beforeHealthy = snapshotDir(Directory('$libPath/healthy'));

      FileSelectorPlatform.instance = TestFilePicker(badPath);
      expect(
        await importData(),
        isFalse,
        reason:
            'Backup with truncated 12-byte PNG must be rejected by checkLibrary',
      );
      expectDirBytesEqual(Directory('$libPath/healthy'), beforeHealthy);
      expect(manager.isExists('src-healthy'), isTrue);
      expect(manager.isExists('src-new'), isFalse);

      // Control: the valid backup succeeds.
      FileSelectorPlatform.instance = TestFilePicker(goodBackupPath);
      expect(await importData(), isTrue);
      expect(manager.isExists('src-new'), isTrue);
      HistoryManager().remove('ti-hist');
      LocalFavoritesManager().deleteFolder('RemoteShelf');
    });

    test('backup whose download.db is missing the download table is rejected',
        () async {
      final libPath = manager.path!;
      final goodPath = await buildFullBackup(
        tag: 'notable',
        historyTarget: 'nt-hist',
        favTarget: 'nt-fav',
      );
      addTearDown(() => File(goodPath).deleteSync());

      final badBytes = await repackZip(
        root,
        File(goodPath).readAsBytesSync(),
        (unpacked) {
          final libDir = unpacked
              .listSync()
              .whereType<Directory>()
              .singleWhere((d) => !d.path.endsWith('comic_source'));
          File('${libDir.path}/download.db')
              .writeAsBytesSync(otherDatabaseBytes(root, 'bad-dl.db'));
        },
      );
      final badPath = '${root.path}/bad-dl-table.picadata';
      File(badPath).writeAsBytesSync(badBytes);
      addTearDown(() => File(badPath).deleteSync());

      seedDownloadedComic(libPath, 'stay', pages: 1);
      final beforeStay = snapshotDir(Directory('$libPath/stay'));

      FileSelectorPlatform.instance = TestFilePicker(badPath);
      expect(await importData(), isFalse);
      expect(importMessage, contains('当前的数据未改动'));
      expectDirBytesEqual(Directory('$libPath/stay'), beforeStay);
      expect(manager.isExists('src-stay'), isTrue);
      expect(manager.isExists('src-new'), isFalse);
    });

    test(
        'N5: readable emptyZip (missing appdata) falls back to older good backup or fails cleanly',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      appdata.favoriteTags = {'older-tag'};
      final olderPath = await exportDataToFile(
          false, '${root.path}/n5-older.picadata',
          version: now - 10);
      addTearDown(() => File(olderPath).deleteSync());
      final olderBytes = File(olderPath).readAsBytesSync();
      appdata.favoriteTags = {};

      // Case A: emptyZip is newest, older good backup exists -> fallback with notice.
      server.files['/${now - 10}.picadata'] = olderBytes;
      server.files['/$now.picadata'] = emptyZip;
      appdata.settings[45] = server.config;

      expect(await Webdav.downloadData(), isTrue);
      expect(syncProblem, contains('较早的一份'));
      expect(appdata.favoriteTags, contains('older-tag'));
      expect(server.files['/$now.picadata'], emptyZip);
      expect(server.writes, isEmpty);

      // Case B: ONLY emptyZip exists -> both auto and manual fail cleanly.
      resetSync();
      appdata.settings[46] = '0';
      appdata.favoriteTags = {'keep-local'};
      server.files
        ..clear()
        ..['/$now.picadata'] = emptyZip;
      server.requests.clear();

      expect(await Webdav.downloadData(), isFalse);
      expect(syncProblem, contains('已损坏'));
      expect(await Webdav.downloadData(server.config), isFalse);
      expect(appdata.favoriteTags, {'keep-local'});
      expect(server.files['/$now.picadata'], emptyZip);
      expect(server.writes, isEmpty);
    });

    test(
        'N8: CRC error in history.db after intact appdata fails cleanly and keeps local & remote',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      HistoryManager().addHistory(makeHistory('n8-remote', page: 5));
      appdata.favoriteTags = {'n8-tag'};
      final goodPath = await exportDataToFile(
          false, '${root.path}/n8-good.picadata',
          version: now);
      addTearDown(() => File(goodPath).deleteSync());
      final goodBytes = File(goodPath).readAsBytesSync();
      HistoryManager().remove('n8-remote');
      appdata.favoriteTags = {'n8-local'};

      final damagedBytes = corruptZipEntryPayload(goodBytes, 'history.db');
      final key = '/$now.picadata';
      server.files[key] = damagedBytes;
      appdata.settings[45] = server.config;

      expect(await Webdav.downloadData(), isFalse);
      expect(syncProblem, contains('已损坏'));
      expect(await Webdav.downloadData(server.config), isFalse);
      expect(HistoryManager().findSync('n8-remote'), isNull);
      expect(appdata.favoriteTags, {'n8-local'});
      expect(server.files[key], damagedBytes);
      expect(server.writes, isEmpty);

      // Recovery once a good backup replaces it.
      server.files[key] = goodBytes;
      expect(await Webdav.downloadData(server.config), isTrue);
      expect(HistoryManager().findSync('n8-remote')?.page, 5);
      HistoryManager().remove('n8-remote');
    });

    test('X5: legacy unversioned /picadata and legacy JSON backup restore cleanly',
        () async {
      // Subcase A: unversioned /picadata on WebDAV.
      appdata.favoriteTags = {'legacy-cloud'};
      final oldCloudPath =
          await exportDataToFile(false, '${root.path}/x5-old.picadata');
      addTearDown(() => File(oldCloudPath).deleteSync());
      server.files['/picadata'] = File(oldCloudPath).readAsBytesSync();
      appdata.favoriteTags = {'local-before'};
      appdata.settings[45] = server.config;

      expect(await Webdav.downloadData(), isTrue);
      expect(appdata.favoriteTags, containsAll(['legacy-cloud', 'local-before']));

      // Subcase B: legacy JSON backup (appdata.history + localFavorite, no .db).
      final legacyZipPath = '${root.path}/x5-json.picadata';
      final z = ZipFile.open(legacyZipPath);
      final data = appdata.toJson();
      data['history'] = [makeHistory('legacy-json-h', page: 7).toMap()];
      z.addFileFromBytes(
          'appdata', Uint8List.fromList(utf8.encode(jsonEncode(data))));
      z.addFileFromBytes(
        'localFavorite',
        Uint8List.fromList(utf8.encode(jsonEncode({
          'LegacyFolder': [makeFavorite('legacy-json-f').toJson()],
        }))),
      );
      z.close();
      addTearDown(() => File(legacyZipPath).deleteSync());

      expect(await importData(legacyZipPath), isTrue);
      expect(HistoryManager().findSync('legacy-json-h')?.page, 7);
      expect(
        LocalFavoritesManager().comicExists('LegacyFolder', 'legacy-json-f', 0),
        isTrue,
      );
      HistoryManager().remove('legacy-json-h');
      LocalFavoritesManager().deleteFolder('LegacyFolder');
    });

    test(
        'cookie replace failure before modifying live cookies does not falsely report rollback failure',
        () async {
      final srcDir = Directory('${App.dataPath}/comic_source');
      if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
      srcDir.createSync(recursive: true);
      final recoveryDir = Directory('${App.dataPath}/import_recovery');
      if (recoveryDir.existsSync()) recoveryDir.deleteSync(recursive: true);

      // Export a backup carrying cookies and a comic source.
      setCookie('backup-session');
      File('${srcDir.path}/from_backup.data').writeAsStringSync('{"k":"b"}');
      final backupPath = '${root.path}/cookie-replace-fail.picadata';
      await exportDataToFile(false, backupPath);
      addTearDown(() {
        if (File(backupPath).existsSync()) File(backupPath).deleteSync();
      });

      // Restore distinct local state before attempting import.
      File('${srcDir.path}/from_backup.data').deleteSync();
      File('${srcDir.path}/local.data').writeAsStringSync('{"k":"local"}');
      setCookie('keep-session');

      final ok = await IOOverrides.runWithIOOverrides(
        () => importData(backupPath, true),
        _FailStagedCookieRenameOverrides(),
      );

      expect(ok, isFalse);
      expect(importMessage, isNull,
          reason:
              'failing before cookies.db is replaced must not falsely claim rollback failed');
      expect(recoveryDir.existsSync(), isFalse,
          reason:
              'previous_cookies.db copy must not be moved to import_recovery when live cookies were untouched');
      expect(getCookie(), 'keep-session');
      expect(File('${srcDir.path}/local.data').readAsStringSync(),
          '{"k":"local"}');
      expect(Directory('${App.dataPath}/import_staging').listSync(), isEmpty);
    });
  });

  group('Cleanup, rename and reorder safety acceptance', () {
    test(
        'clearAppdata never uploads an empty backup to WebDAV and keeps downloads',
        () async {
      final libPath = manager.path!;
      seedDownloadedComic(libPath, 'precious', pages: 2);
      final beforePrecious = snapshotDir(Directory('$libPath/precious'));

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      server.files['/$now.picadata'] = emptyZip;
      appdata.settings[45] = server.config;
      HistoryManager().addHistory(makeHistory('clear-me'));
      if (!LocalFavoritesManager().folderNames.contains('ClearFolder')) {
        LocalFavoritesManager().createFolder('ClearFolder');
      }
      LocalFavoritesManager().addComic('ClearFolder', makeFavorite('c1'));
      // The changes are uploaded, which is not what this is about.
      await Webdav.idle;
      server.requests.clear();

      // Clear local app data.
      await clearAppdata();
      await Webdav.idle;

      expect(server.writes, isEmpty,
          reason: 'clearAppdata must never upload empty state to WebDAV');
      expect(server.files['/$now.picadata'], emptyZip);
      expectDirBytesEqual(Directory('$libPath/precious'), beforePrecious);
      expect(HistoryManager().count(), 0);
      expect(appdata.settings[45], '');
      // Restore settings[50] & settings[22] for subsequent tests.
      appdata.settings[50] = 'cn';
      appdata.settings[22] = libPath;
    });

    test('eraseCache removes only cache and keeps downloads, history & cookies',
        () async {
      final libPath = manager.path!;
      seedDownloadedComic(libPath, 'cached-book', pages: 1);
      final beforeBook = snapshotDir(Directory('$libPath/cached-book'));
      HistoryManager().addHistory(makeHistory('keep-h', page: 3));
      setCookie('keep-session');
      await CacheManager().writeCache('k1', Uint8List.fromList([1, 2, 3]), 999);

      await eraseCache();

      expect(await CacheManager().findCache('k1'), isNull);
      expectDirBytesEqual(Directory('$libPath/cached-book'), beforeBook);
      expect(HistoryManager().findSync('keep-h')?.page, 3);
      expect(getCookie(), 'keep-session');
      HistoryManager().remove('keep-h');
    });

    test('clearing iOS backups refuses a nested download library', () async {
      final backup = await getIosFilesBackupRoot();
      final old = manager.path!;
      manager.dispose();
      try {
        appdata.settings[22] = '${backup.path}/active';
        await manager.init();
        seedDownloadedComic(manager.path!, 'guard');
        await expectLater(clearIosFilesBackup(), throwsStateError);
        expect(manager.getImage('src-guard', 0, 0).readAsBytesSync(), [...png, 0]);
      } finally {
        manager.dispose();
        appdata.settings[22] = old;
        await manager.init();
        if (backup.existsSync()) backup.deleteSync(recursive: true);
      }
    });

    test('iOS backup repairs a changed page of the same size', () async {
      final backup = await getIosFilesBackupRoot();
      addTearDown(() async {
        if (backup.existsSync()) await backup.delete(recursive: true);
      });
      seedDownloadedComic(manager.path!, 'fresh', pages: 1);
      Future<IosBackupProgress> copy() => runIosFilesBackup(
          comics: manager.getAll(),
          cancelToken: IosBackupCancelToken(),
          onProgress: (_) {});
      expect((await copy()).copiedComics, 1);
      expect((await copy()).skippedComics, 1);
      final page = File('${backup.path}/fresh/0.png');
      page.writeAsBytesSync([...png, 8]);
      expect((await copy()).copiedComics, 1);
      expect(page.readAsBytesSync(), [...png, 0]);
    });

    test('an unavailable iOS backup root ends the progress dialog', () async {
      final backup = await getIosFilesBackupRoot();
      final blocked = File(backup.path)..createSync();
      addTearDown(() => blocked.deleteSync());
      seedDownloadedComic(manager.path!, 'unavailable');
      final updates = <IosBackupProgress>[];
      final result = await runIosFilesBackup(
          comics: manager.getAll(),
          cancelToken: IosBackupCancelToken(),
          onProgress: updates.add);
      expect(updates.last.isDone, isTrue);
      expect(result.failedComics, 1);
      expect(result.errorMessage, isNotEmpty);
    });

    test('R12 tag edits and additions affect only the selected source', () {
      final fav = LocalFavoritesManager();
      final folder = fav.createFolderWith('Tag isolation', [
        makeFavorite('same'),
        makeFavorite('same', type: 2),
      ]);
      expect(() => fav.editTags('same', folder, ['all']), throwsStateError);
      expect(() => fav.addTagTo(folder, 'same', 'all'), throwsStateError);
      fav.editTags('same', folder, ['mine'], type: FavoriteType.picacg);
      fav.addTagTo(folder, 'same', 'added', type: FavoriteType.picacg);
      expect(fav.getComic(folder, 'same', FavoriteType.picacg).tags, ['added', 'mine']);
      expect(fav.getComic(folder, 'same', FavoriteType.jm).tags, ['tag']);
    });

    test('reading a favorite changes only that source with the same id', () {
      final fav = LocalFavoritesManager();
      final folder = fav.createFolderWith('Read order', [
        makeFavorite('same'),
        makeFavorite('same', type: 2),
      ]);
      fav.onReadEnd('same', FavoriteType.picacg);
      expect(fav.getComic(folder, 'same', FavoriteType.jm).time, '2024-01-01 00:00:00');
      expect(fav.getComic(folder, 'same', FavoriteType.picacg).time,
          isNot('2024-01-01 00:00:00'));
    });

    test('favorite tags and sync data preserve punctuation', () {
      final fav = LocalFavoritesManager();
      final folder = fav.createFolderWith("Owner's", [makeFavorite('tagged')]);
      fav.editTags('tagged', folder, ["author's"]);
      fav.addTagTo(folder, 'tagged', "reader's");
      expect(fav.getComic(folder, 'tagged', FavoriteType.picacg).tags,
          ["reader's", "author's"]);
      final data = jsonEncode({'name': "author's"});
      fav.insertFolderSync(FolderSync(folder, 'src', data));
      expect(fav.folderSync.singleWhere((item) => item.folderName == folder).syncData, data);
    });

    test('iOS backup does not mark a book with missing pages as complete', () async {
      final backup = await getIosFilesBackupRoot();
      addTearDown(() async {
        if (backup.existsSync()) await backup.delete(recursive: true);
      });
      seedDownloadedComic(manager.path!, 'gap');
      manager.getImage('src-gap', 0, 0).deleteSync();
      final result = await runIosFilesBackup(
          comics: manager.getAll(),
          cancelToken: IosBackupCancelToken(),
          onProgress: (_) {});
      expect(result.failedComics, 1);
      expect(result.copiedComics, 0);
      expect(File('${backup.path}/gap/$kIosFilesMetadataFileName').existsSync(),
          isFalse);
    });

    test('clearIosFilesBackup refuses active download directory and keeps downloads',
        () async {
      final backupRoot = await getIosFilesBackupRoot();
      final backupFile = File('${backupRoot.path}/book/0.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync(png);
      final libPath = manager.path!;
      seedDownloadedComic(libPath, 'dl-book', pages: 1);
      final beforeDl = snapshotDir(Directory('$libPath/dl-book'));

      // Normal clear deletes only PicaComic_Backup.
      expect(await clearIosFilesBackup(), isTrue);
      expect(backupFile.existsSync(), isFalse);
      expectDirBytesEqual(Directory('$libPath/dl-book'), beforeDl);

      // Guard: if DownloadManager.path points to backupRoot, refuse to delete.
      backupRoot.createSync(recursive: true);
      final guarded = File('${backupRoot.path}/keep.png')
        ..writeAsBytesSync(png);
      manager.dispose();
      appdata.settings[22] = backupRoot.path;
      await manager.init();
      await expectLater(clearIosFilesBackup(), throwsStateError);
      expect(guarded.readAsBytesSync(), png);
      manager.dispose();
      appdata.settings[22] = libPath;
      await manager.init();
      backupRoot.deleteSync(recursive: true);
    });

    test(
        'LocalFavoritesManager.rename rejects case-only conflict and preserves folder_order',
        () {
      final fav = LocalFavoritesManager();
      fav.createFolder('Other');
      fav.createFolder('Art');
      fav.addComic('Other', makeFavorite('o1'));
      fav.addComic('Art', makeFavorite('a1'));
      fav.updateOrder({'Other': 10, 'Art': 20});
      expect(fav.folderNames.indexOf('Art'),
          greaterThan(fav.folderNames.indexOf('Other')));

      // Renaming 'Art' to 'other' collides case-insensitively with 'Other'.
      expect(() => fav.rename('Art', 'other'), throwsA(anything));
      expect(fav.comicExists('Art', 'a1', 0), isTrue);
      expect(fav.comicExists('Other', 'o1', 0), isTrue);

      // Renaming 'Art' to a fresh name must keep its comics and relative order.
      fav.rename('Art', 'Gallery');
      expect(fav.comicExists('Gallery', 'a1', 0), isTrue);
      expect(
        fav.folderNames.indexOf('Gallery'),
        greaterThan(fav.folderNames.indexOf('Other')),
        reason: 'rename must preserve folder_order entry instead of resetting to 0',
      );

      fav.deleteFolder('Gallery');
      fav.deleteFolder('Other');
    });

    test('LocalFavoritesManager.reorder preserves folder_sync metadata and comics',
        () async {
      final fav = LocalFavoritesManager();
      fav.createFolder('SyncedFav');
      final c1 = makeFavorite('c1');
      final c2 = makeFavorite('c2');
      fav.addComic('SyncedFav', c1);
      fav.addComic('SyncedFav', c2);
      fav.insertFolderSync(FolderSync('SyncedFav', 'picacg', '{"id":"1"}'));
      expect(fav.folderSync.any((s) => s.folderName == 'SyncedFav'), isTrue);

      fav.reorder([c2, c1], 'SyncedFav');
      await Future.delayed(const Duration(milliseconds: 100));

      expect(fav.getAllComics('SyncedFav').map((c) => c.target), ['c2', 'c1']);
      expect(
        fav.folderSync.any((s) => s.folderName == 'SyncedFav'),
        isTrue,
        reason: 'reorder must not wipe folder_sync metadata by dropping the folder',
      );
      fav.deleteFolder('SyncedFav');
    });
  });
}

final class _FailStagedCookieRenameOverrides extends IOOverrides {
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    final norm = path.replaceAll('\\', '/');
    if (norm.contains('/import_staging/') && norm.endsWith('/cookies.db')) {
      return _FailRenameFile(file);
    }
    return file;
  }
}

class _FailRenameFile implements File {
  _FailRenameFile(this._inner);

  final File _inner;

  @override
  String get path => _inner.path;

  @override
  bool existsSync() => _inner.existsSync();

  @override
  int lengthSync() => _inner.lengthSync();

  @override
  File renameSync(String newPath) {
    throw FileSystemException('Simulated locked cookies.db', newPath);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
