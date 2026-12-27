import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:isolate';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/net_fav_to_local.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'reader_test_harness.dart' show FakeReadingData;
import 'sync_harness.dart' hide png, emptyZip;

/// Another program that uses a database for a moment.
Future<void> lockShortly(String path, SendPort locked) => Isolate.run(() {
      if (Platform.isWindows) {
        open.overrideFor(OperatingSystem.windows,
            () => DynamicLibrary.open('winsqlite3.dll'));
      }
      final db = sqlite3.open(path);
      db.execute('BEGIN IMMEDIATE;');
      locked.send(null);
      sleep(const Duration(milliseconds: 400));
      db.execute('ROLLBACK;');
      db.dispose();
    });

/// What the final review of "continue on another device" found.
void main() {
  late Directory root;
  late ExtendedFakeWebdav server;
  late TwoDeviceCluster cluster;

  final favorites = LocalFavoritesManager();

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
    await favorites.init();
  });

  setUp(() async {
    server = ExtendedFakeWebdav();
    await server.start();
    cluster = await TwoDeviceCluster.create();
    Webdav.importer = null;
    Webdav.exporter = (version) => exportDataToFile(
        false, '${cluster.workspace.path}/sync-$version.picadata',
        version: version, merged: {...Webdav.state.seen, ...Webdav.state.own});
  });

  tearDown(() async {
    FavoriteClock.maxDeleted = 20000;
    await cluster.dispose();
    await server.stop();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The databases of the app stay open.
    }
  });

  Future<T> onA<T>(Future<T> Function() run) => cluster.on(cluster.deviceA, () {
        appdata.settings[45] = server.config;
        return run();
      });
  Future<T> onB<T>(Future<T> Function() run) => cluster.on(cluster.deviceB, () {
        appdata.settings[45] = server.config;
        return run();
      });

  Future<void> upload() async =>
      expect(await Webdav.uploadData(), isTrue, reason: '${Webdav.problem}');
  Future<void> download() async =>
      expect(await Webdav.downloadData(), isTrue, reason: '${Webdav.problem}');

  Future<void> read(String target, int page,
      {int ep = 1, Set<int> episodes = const {1}, DateTime? at}) async {
    var history = HistoryManager().findSync(target);
    if (history == null) {
      history = makeHistory(target, ep: 0, page: 0, readEpisode: {});
      await HistoryManager().addHistory(history);
    }
    history
      ..ep = ep
      ..page = page
      ..readEpisode = {...history.readEpisode, ...episodes};
    await HistoryManager().saveReadHistory(history, false, at);
  }

  int? page(String target) => HistoryManager().findSync(target)?.page;

  /// Changes the database of the app through another connection.
  void edit(String name, String sql) {
    final db = sqlite3.open('${root.path}/$name');
    db.execute(sql);
    db.dispose();
    HistoryManager().updateCache();
  }

  int count(String table, [String where = '1']) {
    final db = sqlite3.open('${root.path}/history.db');
    try {
      return db.select('select count(*) from $table where $where').first[0];
    } finally {
      db.dispose();
    }
  }

  void addFavorites(String folder, Iterable<String> targets) {
    if (!favorites.folderNames.contains(folder)) favorites.createFolder(folder);
    for (final target in targets) {
      favorites.addComic(folder, makeFavorite(target));
    }
  }

  void delete(String folder, String target) =>
      favorites.deleteComicWithTarget(folder, target, FavoriteType.picacg);

  Set<String> inFolder(String folder) => {
        if (favorites.folderNames.contains(folder))
          for (final comic in favorites.getAllComics(folder)) comic.target
      };

  // Not while an automatic upload runs.
  Future<String> export(String name) => Webdav.exclusive(() =>
      exportDataToFile(false, '${cluster.workspace.path}/$name.picadata'));

  Future<void> merge(String file) =>
      Webdav.exclusive(() => importBackup(file));

  /// What the released versions store: no clocks at all.
  void forgetClocks() => edit('history.db', '''
        drop trigger if exists remove_read_clock;
        drop table if exists read_clock;
        drop table if exists favorite_clock;
      ''');

  /// All devices are 6 hours ahead, they learn it with the first request.
  void clocksAreFast() =>
      server.serverDate = DateTime.now().subtract(const Duration(hours: 6));

  Future<void> settle() async {
    server.failure = '';
    await onB(upload);
    await onA(upload);
    await onB(download);
  }

  group('a wrong time stays with its own entry', skip: zipMissing, () {
    test('other comics from before the first sync do not matter', () async {
      clocksAreFast();
      await onB(() async {
        await download();
        addFavorites('Shelf', ['wanted', 'moved', 'renamed']);
        await read('book', 3);
        await upload();
      });
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        addFavorites('Private', ['elsewhere']);
        await read('unrelated', 2);
        appdata.settings[45] = server.config;
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
        server.failure = 'offline';
        delete('Shelf', 'wanted');
        favorites.moveComic('Shelf', 'Private', 'moved', FavoriteType.picacg);
        favorites.rename('Shelf', 'Other');
        await read('book', 4);
        await Webdav.idle;
        for (final (folder, target) in [
          ('shelf', 'wanted'),
          ('shelf', 'moved'),
          ('private', 'moved'),
          ('shelf', 'renamed'),
          ('other', 'renamed'),
        ]) {
          final clock = FavoriteClock.readBackup(
              File('${root.path}/history.db'))[(folder, target, 0)]!;
          expect(clock.$1 - Webdav.now(), lessThan(1000),
              reason: '$folder $target');
        }
      });
      await onB(() async {
        delete('Shelf', 'wanted');
        addFavorites('Shelf', ['wanted']);
        await read('book', 8);
        await Webdav.idle;
      });
      await settle();
      for (final device in [cluster.deviceA, cluster.deviceB]) {
        expect(device.listFavoritesInDb('Shelf'), contains('wanted'),
            reason: device.name);
        expect(device.readHistoryRow('book')?['page'], 8, reason: device.name);
      }
    });

    test('the same comic before and after the first sync stays in order',
        () async {
      clocksAreFast();
      late String early;
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        addFavorites('Shelf', ['again', 'gone']);
        await read('book', 12);
        await read('removed', 12);
        early = await export('early');
      });
      await onB(() => merge(early));
      await onA(() async {
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
        delete('Shelf', 'gone');
        delete('Shelf', 'again');
        addFavorites('Shelf', ['again']);
        await read('book', 2);
        HistoryManager().remove('removed');
        await read('removed', 3);
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('Shelf'), {'again'});
        expect((page('book'), page('removed')), (2, 3));
        delete('Shelf', 'again');
        await read('book', 1);
        await upload();
      });
      await onA(() async {
        await download();
        expect(inFolder('Shelf'), isEmpty);
        expect(page('book'), 1);
      });
    });

    test('a series continues with the volume that was read last', () async {
      SeriesReadingData series() => SeriesReadingData('Series', [
        for (final id in ['1', '2', '3'])
          SeriesChapter(FakeReadingData(id, [20]), 1, id)
      ]);
      Future<void> readVolume(String target, int page) =>
          HistoryManager().saveReadHistory(
              makeHistory(target, page: page), false, null, series().comicIds);
      clocksAreFast();
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        await readVolume('3', 9);
        await read('other', 2);
        appdata.settings[45] = server.config;
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
        await readVolume('1', 4);
        expect(series().resume, (1, 4));
        await readVolume('2', 5);
        expect(series().resume, (2, 5));
        await upload();
      });
      await onB(() async {
        await download();
        expect(series().resume, (2, 5));
        await readVolume('3', 1);
        await upload();
      });
      await onA(() async {
        await download();
        expect(series().resume, (3, 1));
      });
    });

    for (final collision in [false, true]) {
      test(
          'a fast clock of another source does not enter a series '
          '(collision=$collision)', () async {
        clocksAreFast();
        const target = '423112';
        History nh(String id, int page) =>
            makeHistory(id, page: page)..type = HistoryType.nhentai;
        final series = SeriesReadingData('NH series', [
          for (final id in ['423111', target])
            SeriesChapter(NhentaiReadingData('NH $id', id), 1, id)
        ]);
        await onB(() async {
          await download();
          expect(Webdav.state.clockOffset, lessThan(-21000000));
          await HistoryManager().saveReadHistory(nh(target, 3), false);
          await upload();
        });
        await cluster.on(cluster.deviceA, () async {
          appdata.settings[45] = '';
          final jm = makeHistory(collision ? '423111' : '423110', page: 7)
            ..type = HistoryType.jmComic;
          await HistoryManager().saveReadHistory(jm, false);
          appdata.settings[45] = server.config;
          await download();
          expect(Webdav.state.clockOffset, lessThan(-21000000));
          expect(series.chapters.first.data.history, isNull);
          expect(series.resume, (2, 3));
          server.failure = 'offline';
          await HistoryManager()
              .saveReadHistory(nh(target, 4), false, null, series.comicIds);
          await Webdav.idle;
        });
        await onB(() async {
          await HistoryManager().saveReadHistory(nh(target, 8), false);
          await Webdav.idle;
        });
        await settle();
        expect(
          [
            for (final d in [cluster.deviceA, cluster.deviceB])
              d.readHistoryRow(target)?['page']
          ],
          [8, 8],
        );
      });
    }

    test('a series still stays ahead of an unknown-source volume', () async {
      clocksAreFast();
      const target = '423122';
      History nh(String id, int page) =>
          makeHistory(id, page: page)..type = HistoryType.nhentai;
      final series = SeriesReadingData('NH series', [
        for (final id in ['423121', target])
          SeriesChapter(NhentaiReadingData('NH $id', id), 1, id)
      ]);
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        final unknown = makeHistory('423121', page: 7)
          ..type = const HistoryType(999999);
        await HistoryManager().saveReadHistory(unknown, false);
        appdata.settings[45] = server.config;
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
        await HistoryManager()
            .saveReadHistory(nh(target, 4), false, null, series.comicIds);
        expect(series.resume, (2, 4));
      });
    });

    for (final collision in [false, true]) {
      test(
          'deleting another source does not pass its fast clock '
          '(collision=$collision)', () async {
        clocksAreFast();
        const target = '423112';
        History nh(String id, int page) =>
            makeHistory(id, page: page)..type = HistoryType.nhentai;
        await onB(() async {
          await download();
          expect(Webdav.state.clockOffset, lessThan(-21000000));
          await HistoryManager().saveReadHistory(nh(target, 3), false);
          await upload();
        });
        await cluster.on(cluster.deviceA, () async {
          appdata.settings[45] = '';
          final jm = makeHistory(collision ? target : '423110', page: 7)
            ..type = HistoryType.jmComic;
          await HistoryManager().saveReadHistory(jm, false);
          appdata.settings[45] = server.config;
          await download();
          expect(Webdav.state.clockOffset, lessThan(-21000000));
          HistoryManager().remove(jm.target);
          expect(count('read_removed'), 1);
          server.failure = 'offline';
          await HistoryManager().saveReadHistory(nh(target, 4), false);
          await Webdav.idle;
        });
        await onB(() async {
          await HistoryManager().saveReadHistory(nh(target, 8), false);
          await Webdav.idle;
        });
        await settle();
        expect(
          [
            for (final d in [cluster.deviceA, cluster.deviceB])
              d.readHistoryRow(target)?['page']
          ],
          [8, 8],
        );
      });
    }

    test('deleting an unknown source still keeps its time floor', () async {
      clocksAreFast();
      const target = '423132';
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        final unknown = makeHistory(target, page: 12)
          ..type = const HistoryType(999999);
        await HistoryManager().saveReadHistory(unknown, false);
        final before = unknown.time.millisecondsSinceEpoch;
        appdata.settings[45] = server.config;
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
        HistoryManager().remove(target);
        final nh = makeHistory(target, page: 3)..type = HistoryType.nhentai;
        await HistoryManager().saveReadHistory(nh, false);
        expect(nh.time.millisecondsSinceEpoch, greaterThan(before));
      });
    });

    for (final oldTrigger in [false, true]) {
      test(
          'reading again after deletion works with a replaced trigger '
          '(oldTrigger=$oldTrigger)', () async {
        clocksAreFast();
        await cluster.on(cluster.deviceA, () async {
          appdata.settings[45] = '';
          await read('book', 12);
          appdata.settings[45] = server.config;
          await upload();
        });
        await onB(() async {
          if (oldTrigger) {
            // Exactly the previous trigger, on an existing installation before the first sync.
            edit('history.db', """
              CREATE TABLE IF NOT EXISTS read_clock(target TEXT PRIMARY KEY, tick INTEGER NOT NULL);
              DROP TRIGGER IF EXISTS remove_read_clock;
              CREATE TRIGGER remove_read_clock AFTER DELETE ON history
                BEGIN DELETE FROM read_clock WHERE target = old.target; END;
              INSERT OR REPLACE INTO read_clock VALUES ('',0);
            """);
          }
          await download();
          expect(Webdav.state.clockOffset, lessThan(-21000000));
          expect(page('book'), 12);
          HistoryManager().remove('book');
          expect(page('book'), isNull);
          expect(count('read_removed'), 1);
          await read('book', 3);
          await upload();
        });
        await onA(download);
        await onA(upload);
        await onB(download);
        expect(
          [
            for (final d in [cluster.deviceA, cluster.deviceB])
              d.readHistoryRow('book')?['page']
          ],
          [3, 3],
        );
      });
    }

    test(
        'opening a database replaces the old delete trigger and schema before '
        'the first removal', () async {
      clocksAreFast();
      await onA(() async {
        await download();
        expect(Webdav.state.clockOffset, lessThan(-21000000));
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = '';
        await read('book', 12);
        final before =
            HistoryManager().findSync('book')!.time.millisecondsSinceEpoch;
        // Old trigger plus the pre-release 2-column read_removed table.
        edit('history.db', """
          DROP TABLE IF EXISTS read_removed;
          CREATE TABLE read_removed(target TEXT PRIMARY KEY, tick INTEGER NOT NULL);
          DROP TRIGGER IF EXISTS remove_read_clock;
          CREATE TRIGGER remove_read_clock AFTER DELETE ON history
            BEGIN DELETE FROM read_clock WHERE target = old.target; END;
        """);
        await HistoryManager().init();
        HistoryManager().remove('book');
        expect(count('read_removed'), 1);
        appdata.settings[45] = server.config;
        await download();
        await read('book', 3);
        expect(HistoryManager().findSync('book')!.time.millisecondsSinceEpoch,
            greaterThan(before));
      });
    });

    test('a restored favorite is later than its deletion', () async {
      late String file;
      await onA(() async {
        addFavorites('Shelf', ['a']);
        file = await export('mine');
        await upload();
      });
      await onB(() async {
        // The clock of B is ahead, and it is used after the file was made.
        addFavorites('Shelf', ['far']);
        edit('history.db', 'update favorite_clock set tick = tick + 21600000');
        await download();
        delete('Shelf', 'a');
        edit('history.db', """update favorite_clock set tick = tick + 21600000
            where deleted = 1""");
        await upload();
      });
      await onA(() async {
        await download();
        expect(inFolder('Shelf'), {'far'});
        FileSelectorPlatform.instance = TestFilePicker(file);
        expect(await importData(), isTrue);
        appdata.settings[45] = server.config;
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('Shelf'), {'a', 'far'});
      });
    });
  });

  group('progress of an older version with a time in the future',
      skip: zipMissing, () {
    /// A has page 12 of an older version, its clock was 6 hours ahead.
    Future<void> prepare() async {
      clocksAreFast();
      await onA(() async {
        await download();
        await HistoryManager().addHistory(makeHistory('book',
            ep: 4, page: 12, readEpisode: {4}, time: DateTime.now()));
        forgetClocks();
        await upload();
      });
    }

    Future<void> expectPage(int page) async {
      await onA(() async {
        await download();
        await upload();
      });
      await onB(() async {
        await download();
        await upload();
      });
      await onA(download);
      for (final device in [cluster.deviceA, cluster.deviceB]) {
        expect(device.readHistoryRow('book')?['page'], page,
            reason: device.name);
      }
    }

    test('who continues from it is later', () async {
      await prepare();
      await onB(() async {
        await download();
        expect(page('book'), 12);
        await read('book', 15, ep: 4, episodes: {4});
        await upload();
      });
      await expectPage(15);
    });

    test('also after the comic was opened', () async {
      await prepare();
      await onB(() async {
        await download();
        // What the reader does first.
        await HistoryManager().addHistory(makeHistory('book', page: 1));
        await read('book', 15, ep: 4, episodes: {4});
        await upload();
      });
      await expectPage(15);
    });

    test('also after its history was removed', () async {
      await prepare();
      await onB(() async {
        await download();
        HistoryManager().remove('book');
        await read('book', 3);
        await upload();
      });
      await expectPage(3);
    });
  });

  group('a favorite that can not be stored', () {
    /// Whether the caller gets the error, not only the zone.
    bool fails(void Function() run) => runZonedGuarded(() {
          try {
            run();
            return false;
          } on SqliteException {
            return true;
          }
        }, (_, __) {})!;

    /// Another program uses the database for longer than the app waits.
    T locked<T>(String name, T Function() run) {
      final db = sqlite3.open('${root.path}/$name');
      db.execute('BEGIN IMMEDIATE;');
      final time = Stopwatch()..start();
      try {
        return run();
      } finally {
        db.execute('ROLLBACK;');
        db.dispose();
        expect(time.elapsedMilliseconds, lessThan(3500));
      }
    }

    test('is an error for whoever adds it', () async {
      await cluster.on(cluster.deviceA, () async {
        addFavorites('Shelf', ['previous']);
        for (final name in ['history.db', 'local_favorite.db']) {
          expect(
              locked(
                  name,
                  () => fails(() =>
                      favorites.addComic('Shelf', makeFavorite('new')))),
              isTrue,
              reason: name);
          expect(inFolder('Shelf'), {'previous'});
        }
        favorites.addComic('Shelf', makeFavorite('new'));
        expect(inFolder('Shelf'), {'previous', 'new'});
      });
    });

    test('is not deleted on the other device after a retry', () async {
      await onA(() async {
        addFavorites('Shelf', ['book', 'safe']);
        await upload();
      });
      await onB(download);
      await onA(() async {
        server.failure = 'offline';
        delete('Shelf', 'book');
        await Webdav.idle;
        expect(
            locked(
                'history.db',
                () => fails(
                    () => favorites.addComic('Shelf', makeFavorite('book')))),
            isTrue);
        favorites.addComic('Shelf', makeFavorite('book'));
        await Webdav.idle;
        server.failure = '';
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('Shelf'), {'book', 'safe'});
      });
    }, skip: zipMissing);

    test('leaves nothing of an imported folder behind', () async {
      await cluster.on(cluster.deviceA, () async {
        addFavorites('Shelf', ['safe']);
        final data = jsonEncode({
          'name': 'Incoming',
          'comics': [
            for (final id in ['1', '2', '3']) makeFavorite(id).toJson()
          ]
        });
        void expectNothing((bool, String) result) {
          expect(result.$1, isTrue);
          expect(result.$2, isNotEmpty);
          expect(favorites.folderNames, ['Shelf']);
          expect(inFolder('Shelf'), {'safe'});
          expect(count('favorite_clock'), 1);
        }

        expectNothing(
            locked('history.db', () => favorites.loadFolderData(data)));
        edit('history.db', """
          create trigger fail before insert on favorite_clock
            when new.target = '2'
            begin select raise(abort, 'disk full'); end;""");
        expectNothing(favorites.loadFolderData(data));
        edit('history.db', 'drop trigger fail');
        expectNothing(favorites.loadFolderData(
            jsonEncode({'name': 'Incoming', 'comics': ['odd']})));

        expect(favorites.loadFolderData(data), (false, ''));
        expect(inFolder('Incoming'), {'1', '2', '3'});
      });
    });

    test('a short lock is waited for', () async {
      await cluster.on(cluster.deviceA, () async {
        favorites.createFolder('Shelf');
        for (final name in ['history.db', 'local_favorite.db']) {
          final path = '${root.path}/$name';
          final ready = ReceivePort();
          final other = lockShortly(path, ready.sendPort);
          await ready.first;
          favorites.addComic('Shelf', makeFavorite(name));
          await other;
        }
        expect(inFolder('Shelf'), {'history.db', 'local_favorite.db'});
      });
    });

    test('favorites of the oldest versions are kept until they are stored',
        () async {
      await cluster.on(cluster.deviceA, () async {
        addFavorites('Shelf', ['1']);
        final file = File('${root.path}/localFavorite')
          ..writeAsStringSync(jsonEncode({
            'Shelf': [makeFavorite('1').toJson(), makeFavorite('2').toJson()],
            'Old': [makeFavorite('3').toJson()],
          }));
        final db = sqlite3.open('${root.path}/history.db')
          ..execute('BEGIN IMMEDIATE;');
        await favorites.readData();
        db
          ..execute('ROLLBACK;')
          ..dispose();
        expect(file.existsSync(), isTrue);
        expect(inFolder('Shelf'), {'1'});
        await favorites.readData();
        expect(file.existsSync(), isFalse);
        expect(inFolder('Shelf'), {'1', '2'});
        expect(inFolder('Old'), {'3'});
      });
    });

    Future<void> showPage(WidgetTester tester, Widget page) =>
        tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (context, child) => OverlayWidget(child!),
          home: Scaffold(body: page),
        ));

    testWidgets('network favorites are converted completely or not at all',
        (tester) async {
      await tester.runAsync(() => cluster.on(cluster.deviceA, () async {}));
      await showPage(tester, const SizedBox());
      Future<void> convert() async {
        startConvert<FavoriteItem>(
            (page) async => Res(
                page == 1 ? [makeFavorite('1'), makeFavorite('2')] : [],
                subData: 1),
            null,
            App.globalContext!,
            'Network',
            (comic) => comic,
            'key',
            true,
            {'folderId': '0'});
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      final db = sqlite3.open('${root.path}/history.db')
        ..execute('BEGIN IMMEDIATE;');
      await convert();
      db
        ..execute('ROLLBACK;')
        ..dispose();
      expect(find.text('添加收藏失败'), findsOneWidget);
      expect(favorites.folderNames, isEmpty);
      expect(favorites.folderSync, isEmpty);
      await tester.pump(const Duration(seconds: 3));

      await convert();
      expect(find.text('添加收藏失败'), findsNothing);
      expect([for (final c in favorites.getAllComics('Network')) c.target],
          ['1', '2']);
      expect(favorites.folderSync.single.folderName, 'Network');
      // The covers can not be loaded.
      await tester.pump(const Duration(minutes: 1));
    });

    testWidgets('the panel stays open, and only adds what failed again',
        (tester) async {
      await tester.runAsync(() => cluster.on(cluster.deviceA, () async {
            favorites
              ..createFolder('First')
              ..createFolder('Second');
          }));
      final calls = <String>[];
      var working = false, favorite = false;
      await showPage(
          tester,
          FavoriteComicWidget(
            havePlatformFavorite: false,
            needLoadFolderData: false,
            localFavoriteItem: makeFavorite('book'),
            setFavorite: (value) => favorite = value,
            selectFolderCallback: (folder, _) {
              calls.add(folder);
              return working || folder == 'First'
                  ? const Res(true)
                  : const Res.error('failed');
            },
          ));
      await tester.pumpAndSettle();
      Future<void> add() async {
        await tester.tap(find.text('收藏').last);
        await tester.pump(const Duration(milliseconds: 100));
      }

      await tester.tap(find.text('First'));
      await tester.pump();
      await tester.tap(find.text('Second'));
      await tester.pumpAndSettle();
      await add();
      expect(find.text('failed'), findsOneWidget);
      expect(find.text('添加收藏成功'), findsNothing);
      expect((calls.join(','), favorite), ('First,Second', true));
      await tester.pump(const Duration(seconds: 3));

      working = true;
      await add();
      expect(calls.join(','), 'First,Second,Second');
      expect(find.text('添加收藏成功'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    test('the end of reading reports it as well', () async {
      await cluster.on(cluster.deviceA, () async {
        addFavorites('Shelf', ['1', '2']);
        expect(
            locked(
                'local_favorite.db',
                () => fails(
                    () => favorites.onReadEnd('1', FavoriteType.picacg))),
            isTrue);
      });
    });
  });
}
