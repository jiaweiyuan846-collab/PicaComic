import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart';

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
    manager.downloading.clear();
    manager.dispose();
    try {
      await deleteLibraries();
    } on FileSystemException {
      // Reported by the test whose download still holds a file.
    }
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Open SQLite handles may remain in root.
    }
  });

  Future<String> export(String name) async {
    final path = '${root.path}/$name.picadata';
    addTearDown(() {
      if (File(path).existsSync()) File(path).deleteSync();
    });
    return exportDataToFile(false, path, version: 50);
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
      final staging = Directory('${root.path}/import_staging');
      var done = false;
      final result = importBackup(file, keepSettings: true)
          .then<Object?>((_) => null, onError: (Object e) => e)
          .whenComplete(() => done = true);
      while (!staging.existsSync() || staging.listSync().isEmpty) {
        await Future.delayed(Duration.zero);
      }
      expect(done, isFalse);
      appdata.searchHistory.add('while syncing');
      appdata.blockingKeyword.add('blocked while syncing');
      appdata.favoriteTags.add('tag while syncing');
      appdata.settings[33] = '9';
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

  group('gallery archives', () {
    late HttpServer server;
    late Uint8List archive;
    late Completer<bool> result;
    late EhDownloadingItem item;
    var downloads = 0; // each one starts with a HEAD request
    var delay = Duration.zero;

    setUp(() async {
      downloads = 0;
      delay = const Duration(milliseconds: 50);
      archive = Uint8List(24 * 1024 * 1024)..fillRange(0, 24 * 1024 * 1024, 7);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final response = request.response;
        try {
          if (request.uri.path == '/cover.jpg') {
            await Future.delayed(const Duration(milliseconds: 500));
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
      File('${folder.path}/cover.jpg').writeAsBytesSync(png);
      result = Completer<bool>();
      item = createItem('1', onEnd: (value) {
        if (!result.isCompleted) result.complete(value);
      });
      manager.downloading.add(item);
      manager.start();
      final watch = Stopwatch()..start();
      while (item.downloadedPages == 0) {
        expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
        await Future.delayed(const Duration(milliseconds: 20));
      }
      return folder;
    }

    /// Waits up to 5 seconds, the test then finds out what is wrong.
    Future<void> until(bool Function() done) async {
      for (int i = 0; i < 100 && !done(); i++) {
        await Future.delayed(const Duration(milliseconds: 50));
      }
    }

    /// The error of removing the files, and whether they are still there.
    Future<(Object?, bool)> cancel(Directory folder, [String id = '1']) async {
      Object? error;
      runZonedGuarded(() => manager.cancel(id), (e, _) => error ??= e);
      await until(() => error != null || !folder.existsSync());
      return (error, folder.existsSync());
    }

    test('nothing is left when one is cancelled after it has failed', () async {
      final folder = await startArchive();
      await server.close(force: true); // fails, which closes everything
      expect(await result.future.timeout(const Duration(seconds: 20)), isFalse);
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
      manager.start(); // now waits for the cover
      await Future.delayed(const Duration(milliseconds: 100));
      manager.pause();
      manager.start();
      await Future.delayed(const Duration(seconds: 2));
      expect(item.downloadedPages, greaterThan(0));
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
      await Future.delayed(const Duration(seconds: 2));
      expect((manager.isDownloading, downloads), (true, 2));
      expect(
          await cancel(Directory('${manager.path}/book2'), '2'), (null, false));
    });

    test('the next one starts when the running one is cancelled', () async {
      final folder = await startArchive();
      manager.downloading.add(createItem('2'));
      expect(await cancel(folder), (null, false));
      await until(() => downloads == 2);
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
            await Future.delayed(const Duration(milliseconds: 1500));
            expect(result.isCompleted, isFalse);
            manager.pause();
            await Future.delayed(const Duration(milliseconds: 500));
            manager.start();
          }
          expect(
              await result.future.timeout(const Duration(seconds: 60)), isTrue);
          expect(File('${folder.path}/4.png').existsSync(), isTrue);
          expect(File('${folder.path}/temp.zip').existsSync(), isFalse);
        });
      }

      test('one is finished although a later one is cancelled', () async {
        final folder = await startArchive();
        manager.downloading.add(createItem('2'));
        await Future.delayed(const Duration(milliseconds: 1000));
        expect(result.isCompleted, isFalse);
        manager.cancel('2');
        expect(
            await result.future.timeout(const Duration(seconds: 60)), isTrue);
        expect(downloads, 1);
        expect(File('${folder.path}/4.png').existsSync(), isTrue);
      });
    });
  });
}
