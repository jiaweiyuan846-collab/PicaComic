// A slow computer may take longer than the usual 30 seconds.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

/// Runs [onUnpack] when a backup starts to be unpacked. Watching the files
/// instead would depend on how fast they are created and removed.
final class _UnpackHook extends IOOverrides {
  _UnpackHook(this.onUnpack);

  final void Function() onUnpack;
  var called = false;

  @override
  Directory createDirectory(String path) {
    // The folder for the unpacked downloads, named right before the unpacking.
    if (!called && RegExp(r'import_staging.+download$').hasMatch(path)) {
      called = true;
      scheduleMicrotask(onUnpack);
    }
    return super.createDirectory(path);
  }
}

/// What the last review found. Every fault is next to the same steps without
/// the fault, which have to pass.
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
    appdata.settings[8] = '';
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.favoriteTags = {};
    appdata.blockingKeyword = [];
    appdata.searchHistory = [];
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    HistoryManager().clearHistory();
    for (final folder in LocalFavoritesManager().folderNames.toList()) {
      LocalFavoritesManager().deleteFolder(folder);
    }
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

  Future<String> export(String name, {bool library = false}) async {
    final path = '${root.path}/$name.picadata';
    addTearDown(() {
      if (File(path).existsSync()) File(path).deleteSync();
    });
    return exportDataToFile(library, path, version: 50);
  }

  /// A new device: an empty library, no history and no favorites.
  Future<void> resetDevice() async {
    HistoryManager().clearHistory();
    for (final folder in LocalFavoritesManager().folderNames.toList()) {
      LocalFavoritesManager().deleteFolder(folder);
    }
    manager.dispose();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  }

  group('what the user changes while a backup is merged', skip: zipMissing, () {
    /// Merges [file] like a sync does. The user searches, blocks a word, adds a
    /// tag and changes a setting while it is unpacked.
    Future<Object?> syncWhileUsing(String file) async {
      appdata.searchHistory = ['before'];
      appdata.settings[33] = '5';
      final hook = _UnpackHook(() {
        appdata.searchHistory.add('while syncing');
        appdata.blockingKeyword.add('blocked while syncing');
        appdata.favoriteTags.add('tag while syncing');
        appdata.settings[33] = '9';
      });
      final result = await IOOverrides.runWithIOOverrides(
          () => importBackup(file, keepSettings: true)
              .then<Object?>((_) => null, onError: (Object e) => e),
          hook);
      expect(hook.called, isTrue);
      return result;
    }

    void expectKept() {
      expect(
        [
          appdata.searchHistory,
          appdata.blockingKeyword,
          appdata.favoriteTags,
          appdata.settings[33]
        ],
        [
          ['before', 'while syncing'],
          contains('blocked while syncing'),
          contains('tag while syncing'),
          '9'
        ],
      );
    }

    test('stays when the backup is fine', () async {
      expect(await syncWhileUsing(await export('fine')), isNull);
      expectKept();
    });

    test('stays when the backup is damaged', () async {
      final file = File(await export('damaged'));
      final data = file.readAsBytesSync();
      file.writeAsBytesSync(data.sublist(0, data.length ~/ 2));
      expect(await syncWhileUsing(file.path), isNotNull);
      expectKept();
    });
  });

  group('a merge that fails at the favorites', skip: zipMissing, () {
    test('leaves no history of the backup behind', () async {
      HistoryManager().addHistory(makeHistory('from-backup'));
      LocalFavoritesManager().createFolder('BackupShelf');
      LocalFavoritesManager().addComic('BackupShelf', makeFavorite('fav'));
      final file = await export('favorites');
      await resetDevice();

      // Same effect as a full disk: the favorites can not be written.
      final other = sqlite3.open('${root.path}/local_favorite.db');
      addTearDown(other.dispose);
      other.execute('BEGIN IMMEDIATE;');
      await expectLater(importBackup(file), throwsA(anything));
      other.execute('ROLLBACK;');
      final left = HistoryManager().findSync('from-backup');

      // The same backup works once they can be written.
      await importBackup(file);
      expect(HistoryManager().findSync('from-backup'), isNotNull);
      expect(LocalFavoritesManager().folderNames, contains('BackupShelf'));

      expect(left, isNull,
          reason: 'The import failed, but its history was already saved');
    });
  });

  group('a backup with incomplete comics', skip: zipMissing, () {
    final half = png.sublist(0, png.length - 12);
    List<String>? asked;

    void insertComic(String id, Map<String, List<int>> pages,
        {String? folder}) {
      final directory = Directory('${manager.path}/${folder ?? id}')
        ..createSync();
      File('${directory.path}/cover.jpg').writeAsBytesSync(png);
      pages.forEach((name, data) =>
          File('${directory.path}/$name.png').writeAsBytesSync(data));
      final db = sqlite3.open('${manager.path}/download.db');
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
        'src-$id',
        id,
        'author',
        1700000000000,
        folder ?? id,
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
      db.dispose();
    }

    /// Exports one good comic together with [others], a history entry and a
    /// favorite, then goes on with a new device.
    Future<void> prepare(Map<String, Map<String, List<int>>> others,
        {bool good = true, String? folder}) async {
      asked = null;
      if (good) {
        insertComic('good', {'0': png, '1': png}, folder: folder);
      }
      // Build a valid snapshot first. Only a legacy backup can contain the
      // incomplete copies this import test needs.
      for (final id in others.keys) {
        insertComic(id, {'0': png});
      }
      HistoryManager().addHistory(makeHistory('theirs'));
      LocalFavoritesManager().createFolder('Theirs');
      LocalFavoritesManager().addComic('Theirs', makeFavorite('fav'));
      appdata.settings[33] = '9';
      final file = await export('comics', library: true);
      final archive = File(file);
      archive.writeAsBytesSync(await repackZip(root, archive.readAsBytesSync(),
          (dir) {
        for (final book in others.entries) {
          for (final page in book.value.entries) {
            File('${dir.path}/download/${book.key}/${page.key}.png')
                .writeAsBytesSync(page.value);
          }
        }
      }));
      appdata.settings[33] = '5';
      await resetDevice();
      FileSelectorPlatform.instance = TestFilePicker(file);
    }

    Future<bool> import({required bool skip}) =>
        importData(null, false, (names) async {
          asked = names;
          return skip;
        });

    void expectOthersImported() {
      expect(importMessage, contains('已跳过'));
      expect(HistoryManager().findSync('theirs'), isNotNull);
      expect(LocalFavoritesManager().getAllComics('Theirs'), hasLength(1));
      expect(appdata.settings[33], '9');
    }

    /// The files without the index, which changes when it is opened.
    Map<String, Uint8List> files() => snapshotDir(Directory(manager.path!))
      ..removeWhere((name, _) => !name.contains('/'));

    List<List<Object?>> records() {
      final db = sqlite3.open('${manager.path}/download.db');
      final rows = [
        for (final row in db.select('SELECT * FROM download ORDER BY id'))
          row.values
      ];
      db.dispose();
      return rows;
    }

    test('a whole one is imported without a question', () async {
      await prepare({
        'other': {'0': png}
      });
      expect(await import(skip: false), isTrue);
      expect(asked, isNull);
      expect(importMessage, isNull);
      expect(manager.isExists('src-good'), isTrue);
      expect(manager.isExists('src-other'), isTrue);
    });

    test('everything else is imported when these are skipped', () async {
      await prepare({
        // An old version saved half a page.
        'half': {'0': png, '1': half},
        'empty': {'0': png, '1': []},
        'gap': {'0': png, '2': png},
      });
      insertComic('mine', {'0': png});
      expect(await import(skip: true), isTrue, reason: importMessage);
      expect(asked, unorderedEquals(['half', 'empty', 'gap']));
      expectOthersImported();
      expect(importMessage, contains('3'));
      expect(manager.getAll().map((e) => e.id), ['src-good']);
      expect(manager.getImage('src-good', 0, 1).readAsBytesSync(), png);
      expect(Directory('${manager.path}/half').existsSync(), isFalse);
    });

    for (final ask in [true, false]) {
      test(
          'nothing changes ${ask ? 'when it is cancelled' : 'when nobody is asked'}',
          () async {
        await prepare({
          'other': {'0': png, '1': half}
        });
        insertComic('other', {'0': png, '1': png});
        insertComic('mine', {'0': png});
        HistoryManager().addHistory(makeHistory('ours'));
        final before = (files(), records());
        expect(await (ask ? import(skip: false) : importData()), isFalse);
        expect(asked, ask ? ['other'] : null);
        expect(importMessage, contains('缺少图片: other (2)'));
        expect(importMessage, contains('当前的数据未改动'));
        expect(files(), before.$1);
        expect(records(), before.$2);
        expect(HistoryManager().findSync('ours'), isNotNull);
        expect(HistoryManager().findSync('theirs'), isNull);
        expect(LocalFavoritesManager().folderNames, isEmpty);
        expect(appdata.settings[33], '5');
      });
    }

    /// The copy on this device is in the folder that the backup uses for
    /// another comic.
    Future<Map<String, Uint8List>> prepareOwnCopy() async {
      await prepare({
        'other': {'0': png, '1': half}
      }, folder: 'shelf');
      insertComic(
          'other',
          {
            '0': [...png, 1],
            '1': [...png, 2]
          },
          folder: 'shelf');
      insertComic('mine', {'0': png});
      manager.setSeries(['src-other'], 'my series');
      manager.markHdPage('digest');
      return snapshotDir(Directory('${manager.path}/shelf'));
    }

    test('the copy on this device stays when it is skipped', () async {
      final own = await prepareOwnCopy();
      expect(await import(skip: true), isTrue, reason: importMessage);
      expectOthersImported();
      expect(manager.getAll().map((e) => e.id),
          unorderedEquals(['src-good', 'src-other']));
      expectDirBytesEqual(
          Directory('${manager.path}/${manager.getDirectory('src-other')}'),
          own);
      expect(
          manager.getImage('src-other', 0, 1).readAsBytesSync(), [...png, 2]);
      expect(manager.getImage('src-good', 0, 1).readAsBytesSync(), png);
      expect(manager.seriesNames, {'src-other': 'my series'});
      expect(manager.isHdPage('digest'), isTrue);
      expect(
          Directory(manager.path!)
              .listSync()
              .where((e) => e.path.contains('.pica-')),
          isEmpty);
      // It is still there after a restart.
      manager.dispose();
      await manager.init();
      expect(manager.getImage('src-other', 0, 1).existsSync(), isTrue);
    });

    test('everything is put back when skipping them fails later', () async {
      await prepareOwnCopy();
      final before = (files(), records());
      final settings = File('${root.path}/settings');
      if (settings.existsSync()) settings.deleteSync();
      Directory(settings.path).createSync();
      try {
        expect(await import(skip: true), isFalse);
      } finally {
        Directory(settings.path).deleteSync();
      }
      expect(files(), before.$1);
      expect(records(), before.$2);
      expect(manager.seriesNames, {'src-other': 'my series'});
      expect(HistoryManager().findSync('theirs'), isNull);
      // Nothing is in the way of trying it again.
      expect(await import(skip: true), isTrue, reason: importMessage);
    });

    for (final skip in [true, false]) {
      testWidgets('the user is asked and ${skip ? 'skips' : 'cancels'}',
          (tester) async {
        await tester.runAsync(() => prepare({
              for (int i = 1; i <= 7; i++) 'broken$i': {'0': half}
            }));
        await tester.pumpWidget(MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Builder(
                builder: (context) => TextButton(
                    onPressed: () => importDataSetting(context),
                    child: const Text('open')))));
        Future<void> waitFor(Finder finder) async {
          final watch = Stopwatch()..start();
          while (finder.evaluate().isEmpty &&
              watch.elapsed < const Duration(minutes: 1)) {
            await tester.runAsync(
                () => Future.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 20));
          }
          await tester.pump(const Duration(seconds: 1));
          expect(finder, findsOneWidget);
        }

        await tester.tap(find.text('open'));
        await waitFor(find.text('继续'));
        await tester.tap(find.text('继续'));
        await waitFor(find.text('备份里有不完整的漫画'));
        expect(find.textContaining('broken5\n等 7 本'), findsOneWidget);
        expect(find.textContaining('broken6'), findsNothing);
        await tester.tap(find.text(skip ? '跳过并导入' : '取消'));
        await waitFor(find.text(skip ? '成功导入' : '导入失败'));
        expect(
            find.textContaining(skip ? '已跳过 7 本' : '当前的数据未改动'), findsOneWidget);
        expect(manager.isExists('src-good'), skip);
        // The loading indicator is gone as well.
        await tester.tap(find.text('了解'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);
        // What was started here only goes on while the test pumps.
        manager.dispose();
        var idle = false;
        manager.idle.then((_) => idle = true);
        while (!idle) {
          await tester.runAsync(() => Future.delayed(Duration.zero));
          await tester.pump();
        }
      });
    }

    test('the downloads stay when there is no whole one', () async {
      await prepare({
        'other': {'0': half}
      }, good: false);
      insertComic('mine', {'0': png});
      expect(await import(skip: true), isTrue, reason: importMessage);
      expectOthersImported();
      expect(manager.getAll().map((e) => e.id), ['src-mine']);
    });
  });

  group('gallery archives', () {
    late HttpServer server;
    late Uint8List archive;
    late Completer<bool> result;
    late EhDownloadingItem item;
    var downloads = 0; // each one starts with a HEAD request
    var sent = 0;
    late Completer<void> covers; // they are only sent after this
    var coverRequests = 0;
    var delay = Duration.zero;

    setUp(() async {
      downloads = sent = coverRequests = 0;
      covers = Completer()..complete();
      delay = const Duration(milliseconds: 50);
      archive = Uint8List(24 * 1024 * 1024)..fillRange(0, 24 * 1024 * 1024, 7);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final response = request.response;
        try {
          if (request.uri.path == '/cover.jpg') {
            coverRequests++;
            await covers.future;
            response.add(png);
            await response.close();
            return;
          }
          if (request.method == 'HEAD') {
            downloads++;
            response.contentLength = archive.length;
            await response.close();
            return;
          }
          final range = RegExp(r'bytes=(\d+)-(\d+)')
              .firstMatch(request.headers.value('range')!)!;
          final start = int.parse(range[1]!), end = int.parse(range[2]!) + 1;
          response.statusCode = 206;
          response.contentLength = end - start;
          response.bufferOutput = false;
          for (int i = start; i < end; i += 65536) {
            response
                .add(Uint8List.sublistView(archive, i, min(i + 65536, end)));
            await response.flush();
            sent += 65536;
            await Future.delayed(delay);
          }
          await response.close();
        } catch (_) {
          // The client is gone.
        }
      });
    });
    tearDown(() => server.close(force: true));

    EhDownloadingItem createItem(String id, {void Function(bool)? onEnd}) =>
        EhDownloadingItem.fromMap({
          'gallery': {
            'title': 'book',
            'type': '',
            'time': '',
            'uploader': '',
            'subTitle': '',
            'stars': 1.0,
            'rating': '',
            'coverPath': 'http://127.0.0.1:${server.port}/cover.jpg',
            'favorite': false,
            'link': 'https://e-hentai.org/g/1/2/',
            'maxPage': '5',
            'auth': {'archiveDownload': 'unused'},
            'tags': <String, dynamic>{},
          },
          'downloadType': 1,
          '_currentBytes': 0,
          '_totalBytes': 0,
          '_downloadLink': 'http://127.0.0.1:${server.port}/archive.zip',
          'id': id,
          'type': 1,
          'directory': 'book$id',
          '_downloadedNum': 0,
          '_downloadingEp': 0,
          'index': 0,
          'links': null,
        }, () => onEnd?.call(true), () => onEnd?.call(false), () async {}, id);

    /// Until some of it has arrived.
    Future<Directory> startArchive() async {
      final folder = Directory('${manager.path}/book1')..createSync();
      final cover = File('${folder.path}/cover.jpg')..writeAsBytesSync(png);
      result = Completer<bool>();
      item = createItem('1', onEnd: (value) {
        if (!result.isCompleted) result.complete(value);
      });
      item.trackCreatedFile(cover);
      manager.downloading.add(item);
      manager.start();
      await until(() => item.downloadedPages > 0);
      return folder;
    }

    /// The error of removing the files, and whether they are still there.
    Future<(Object?, bool)> cancel(Directory folder, [String id = '1']) async {
      Object? error;
      runZonedGuarded(() => manager.cancel(id), (e, _) => error ??= e);
      await until(() => error != null || !folder.existsSync());
      return (error, folder.existsSync());
    }

    test('R03 paused EH archive can be cancelled after reopening the queue', () async {
      final folder = await startArchive();
      manager.pause();
      await manager.idle;
      manager.dispose();
      await manager.init();
      expect(manager.isQueued(item.id), isTrue);
      manager.cancel(item.id);
      await manager.idle;
      expect(folder.existsSync(), isFalse);
    });

    test('R03 cancelling an EH archive removes only its own files', () async {
      final folder = await startArchive();
      final other = File('${folder.path}/note.txt')..writeAsStringSync('keep');
      manager.cancel(item.id);
      await manager.idle;
      expect(other.readAsStringSync(), 'keep');
      expect(folder.listSync(), hasLength(1));
    });

    test('nothing is left when one is cancelled after it has failed', () async {
      final folder = await startArchive();
      await server.close(force: true); // fails, which closes everything
      expect(await result.future, isFalse);
      expect(await cancel(folder), (null, false));
    });

    test('nothing is left when one is cancelled while it is paused', () async {
      final folder = await startArchive();
      await Future.delayed(const Duration(milliseconds: 1500));
      manager.pause();
      await Future.delayed(const Duration(seconds: 2));
      expect(await cancel(folder), (null, false),
          reason: 'The whole space of the archive stays used');
    });

    test('nothing is left when one is cancelled while it is running', () async {
      final folder = await startArchive();
      expect(await cancel(folder), (null, false),
          reason: 'The whole space of the archive stays used');
    });

    test('one that is paused and continued while it starts is loaded once',
        () async {
      final folder = Directory('${manager.path}/book1')..createSync();
      item = createItem('1');
      manager.downloading.add(item);
      covers = Completer();
      manager.start();
      await until(() => coverRequests == 1);
      manager.pause();
      manager.start();
      await until(() => coverRequests == 2);
      covers.complete();
      await until(() => item.downloadedPages > 0);
      // Time for a second one, which must not come.
      await Future.delayed(const Duration(seconds: 1));
      expect(downloads, 1);
      expect(await cancel(folder), (null, false));
    });

    test('a paused queue stays paused when its first one is cancelled',
        () async {
      final folder = await startArchive();
      manager.downloading.add(createItem('2'));
      manager.pause();
      expect(await cancel(folder), (null, false));
      await Future.delayed(const Duration(seconds: 1));
      expect((manager.isDownloading, downloads), (false, 1));
      // Continuing starts the next one, and only once.
      manager.start();
      await until(() => downloads >= 2);
      await Future.delayed(const Duration(seconds: 1));
      expect((manager.isDownloading, downloads), (true, 2));
      expect(
          await cancel(Directory('${manager.path}/book2'), '2'), (null, false));
    });

    test('the next one starts when the running one is cancelled', () async {
      final folder = await startArchive();
      manager.downloading.add(createItem('2'));
      expect(await cancel(folder), (null, false));
      await until(() => downloads >= 2);
      expect((manager.isDownloading, downloads), (true, 2));
      expect(
          await cancel(Directory('${manager.path}/book2'), '2'), (null, false));
    });

    group('with pages', skip: zipMissing, () {
      setUp(() {
        delay = const Duration(milliseconds: 20);
        final random = Random(1);
        final file = File('${root.path}/pages.zip');
        final zip = ZipFile.open(file.path);
        for (int i = 0; i < 5; i++) {
          zip.addFileFromBytes(
              '$i.png',
              Uint8List.fromList([
                ...png,
                for (int n = 0; n < 4 << 20; n++) random.nextInt(256)
              ]));
        }
        zip.close();
        archive = file.readAsBytesSync();
        file.deleteSync();
      });

      for (final pause in [false, true]) {
        test('one is finished ${pause ? 'after a pause' : 'without a pause'}',
            () async {
          final folder = await startArchive();
          if (pause) {
            await until(() => sent > archive.length ~/ 4);
            expect(result.isCompleted, isFalse);
            manager.pause();
            await Future.delayed(const Duration(milliseconds: 500));
            manager.start();
          }
          expect(await result.future, isTrue);
          expect(File('${folder.path}/4.png').existsSync(), isTrue);
          expect(File('${folder.path}/temp.zip').existsSync(), isFalse);
        });
      }

      test('one is finished although a later one is cancelled', () async {
        final folder = await startArchive();
        manager.downloading.add(createItem('2'));
        await until(() => sent > archive.length ~/ 4);
        expect(result.isCompleted, isFalse);
        manager.cancel('2');
        expect(await result.future, isTrue);
        expect(downloads, 1);
        expect(File('${folder.path}/4.png').existsSync(), isTrue);
      });
    });
  });
}
