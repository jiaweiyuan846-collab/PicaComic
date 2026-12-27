import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';

import 'reader_test_harness.dart' show FakeReadingData;
import 'sync_harness.dart' hide png, emptyZip;

/// What test/next/device_resume_test.dart does not ask for, but would lose
/// progress or favorites.
void main() {
  late Directory root;
  late ExtendedFakeWebdav server;
  late TwoDeviceCluster cluster;

  final favorites = LocalFavoritesManager();
  final start = DateTime.utc(2026, 5, 1, 10);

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

  group('reading progress', skip: zipMissing, () {
    test('devices that did not sync are compared by the time of the server',
        () async {
      // The clock of A is 6 hours ahead.
      final now = DateTime.now();
      server.serverDate = now.subtract(const Duration(hours: 6));
      await onA(download);
      server.serverDate = now;
      await onB(download);
      await onA(() => read('book', 3, at: now.add(const Duration(hours: 6))));
      await onB(() => read('book', 9, at: now.add(const Duration(minutes: 5))));
      server.serverDate = null;
      await onA(upload);
      await onB(upload);
      await onA(download);
      for (final device in [cluster.deviceA, cluster.deviceB]) {
        expect(device.readHistoryRow('book')!['page'], 9, reason: device.name);
      }
    });

    test('a server without a usable clock is ignored', () {
      final state = SyncState(File('${root.path}/clock.json'));
      state.readClock(HttpDate.format(
          DateTime.now().add(const Duration(hours: 5))));
      expect(state.clockOffset / 3600000, closeTo(5, 0.1));
      expect(SyncState(state.file).clockOffset, state.clockOffset);
      for (final date in [null, 'yesterday']) {
        state.readClock(date);
        expect(state.clockOffset / 3600000, closeTo(5, 0.1));
      }
      state.readClock(HttpDate.format(DateTime.utc(1970)));
      expect(state.clockOffset, 0);
    });

    test('merging the same or an older backup again changes nothing', () async {
      late String old, latest;
      await onA(() async {
        await read('book', 3);
        old = await export('old');
        await read('book', 8, episodes: {2});
        latest = await export('latest');
      });
      await onB(() async {
        for (final file in [latest, old, latest, old]) {
          await merge(file);
          expect(page('book'), 8);
          expect(HistoryManager().findSync('book')!.readEpisode, {1, 2});
        }
        await read('book', 5);
        await merge(latest);
        expect(page('book'), 5);
      });
    });

    test('unread entries never win, and removed ones do not reset the clock',
        () async {
      await onA(() async {
        await read('low', 1);
        await read('book', 7, at: DateTime.now().add(const Duration(hours: 6)));
        await upload();
      });
      await onB(() async {
        await HistoryManager()
            .addHistory(makeHistory('book', ep: 0, page: 0, readEpisode: {}));
        await download();
        expect(page('book'), 7);
        HistoryManager().remove('book');
        await read('book', 2);
        await upload();
      });
      await onA(() async {
        await download();
        expect(page('book'), 2);
      });
    });

    test('progress from before the update is compared by its time', () async {
      await onA(() async {
        await read('newer', 3, at: start);
        await read('older', 4, at: start.add(const Duration(hours: 2)));
        await upload();
      });
      await onB(() async {
        for (final target in ['newer', 'older']) {
          await HistoryManager().addHistory(makeHistory(target,
              page: 9,
              readEpisode: {5},
              time: start.add(const Duration(hours: 1))));
        }
        forgetClocks();
        await download();
        expect((page('newer'), page('older')), (9, 4));
        expect(HistoryManager().findSync('newer')!.readEpisode, {1, 5});
        // A series continues with the comic that was read last.
        final history = HistoryManager().findSync('newer')!..page = 10;
        await HistoryManager().saveReadHistory(history, false, start,
            [('newer', HistoryType.picacg), ('older', HistoryType.picacg)]);
        final all = HistoryManager().getAll();
        expect(all.first.target, 'newer');
      });
    });

    test('an app without the clock on the same data is not misread', () async {
      late String touched;
      await onA(() async {
        await read('book', 3);
        // Installed for a while, it only knows the table history.
        edit('history.db',
            "update history set page = 6, time = time + 1000");
        touched = await export('touched');
      });
      await onB(() async {
        await read('book', 8, at: start);
        await merge(touched);
        expect(page('book'), 8);
      });
      await onA(() async {
        await read('other', 1);
        expect(page('book'), 6);
        await read('book', 7);
        await upload();
      });
    });

    test('odd clocks in a backup are ignored, the rest is merged', () async {
      late String file;
      await onA(() async {
        for (final target in ['good', 'far', 'text', 'negative', 'unread']) {
          await read(target, 4, at: DateTime.now().add(const Duration(days: 1)));
        }
        addFavorites('Shelf', ['kept', 'also kept', 'gone']);
        delete('Shelf', 'gone');
        edit('history.db', '''
          update history set time = 8500000000000000 where target = 'far';
          update read_clock set tick = 8500000000000000 where target = 'far';
          update read_clock set tick = 'x' where target = 'text';
          update history set page = -1 where target = 'negative';
          update history set readEpisode = '' where target = 'unread';
          insert into read_clock values ('missing', 5);
          insert into favorite_clock values
            ('shelf', 'kept', 0, 'x', 1), ('shelf', 'kept', 1, 5, 7),
            ('shelf', x'00', 0, 9, 1)
            on conflict do update set tick = 'x', deleted = 1;
        ''');
        file = await export('odd');
      });
      await onB(() async {
        for (final target in ['good', 'far', 'text', 'negative', 'unread']) {
          await read(target, 2);
        }
        await merge(file);
        expect(page('good'), 4);
        for (final target in ['far', 'text', 'negative', 'unread']) {
          expect(page(target), 2, reason: target);
        }
        expect(inFolder('Shelf'), {'kept', 'also kept'});
        await read('good', 5);
        expect(HistoryManager().findSync('good')!.time.year, lessThan(2100));
      });
    });

    test('the comic on the screen keeps its position, others do not', () async {
      await onA(() async {
        final later = DateTime.now().add(const Duration(hours: 6));
        await read('open', 9, at: later);
        await read('other', 9, at: later);
        await upload();
      });
      late ComicReadingPageLogic logic;
      await onB(() async {
        await read('open', 4, episodes: {2});
        await read('other', 4);
        logic = StateController.put(
            ComicReadingPageLogic(1, FakeReadingData('open', [20]), 4, () {}));
        logic.seen = (order: 1, page: 4, length: 20, isLast: false);
        await download();
        expect((page('open'), page('other')), (4, 9));
        expect(HistoryManager().findSync('open')!.readEpisode, {1, 2});
        StateController.remove<ComicReadingPageLogic>();
        await upload();
      });
      await onA(() async {
        await download();
        expect(page('open'), 4);
      });
      // Not shown yet, so there is nothing that could be newer.
      await onB(() async {
        logic = StateController.put(
            ComicReadingPageLogic(1, FakeReadingData('other', [20]), 4, () {}));
        await download();
        StateController.remove<ComicReadingPageLogic>();
      });
      logic.close();
    });

    test('read to the end on one device counts for all of them', () async {
      // Without automatic uploads, only what is merged here counts.
      Future<void> finished(String target, bool? value, int page) async {
        await read(target, page);
        final history = HistoryManager().findSync(target)!;
        history.finished = value;
        await HistoryManager().saveReadHistory(history, false);
      }

      const values = [null, false, true];
      final targets = {
        for (final theirs in values)
          for (final mine in values) '$theirs $mine': (theirs, mine)
      };
      late String file, old;
      await cluster.on(cluster.deviceA, () async {
        for (final MapEntry(:key, value: (theirs, _)) in targets.entries) {
          await finished(key, theirs, 3);
        }
        file = await export('theirs');
        edit('history.db', 'alter table history drop column finished');
        old = await export('old');
        edit('history.db', 'alter table history add column finished int');
      });
      await cluster.on(cluster.deviceB, () async {
        for (final MapEntry(:key, value: (_, mine)) in targets.entries) {
          await finished(key, mine, 5);
        }
        final open = HistoryManager().findSync('true false')!;
        await merge(old);
        for (final MapEntry(:key, value: (_, mine)) in targets.entries) {
          expect(HistoryManager().findSync(key)!.finished, mine, reason: key);
        }
        await merge(file);
        // The reader has loaded it before.
        await HistoryManager().saveReadHistory(open..page = 6, false);
        for (final MapEntry(:key, value: (theirs, mine)) in targets.entries) {
          expect(HistoryManager().findSync(key)!.finished,
              theirs == true ? true : mine,
              reason: key);
          expect(page(key), key == 'true false' ? 6 : 5);
        }
      });
      // Also when neither has a clock yet, and nothing if it is not known.
      await cluster.on(cluster.deviceB, () async {
        for (final target in targets.keys) {
          HistoryManager().remove(target);
        }
        await merge(old);
        expect(HistoryManager().findSync('true true')!.finished, isNull);
        forgetClocks();
        await merge(file);
        expect(HistoryManager().findSync('true true')!.finished, isTrue);
        expect(HistoryManager().findSync('false null')!.finished, isNull);
      });
    });

    test('a comic page that is open continues from the merged position',
        () async {
      await onA(() async {
        await read('book', 9);
        await upload();
      });
      await onB(() async {
        final logic = StateController.put(ComicPageLogic<String>());
        logic.get(() async => const Res('data'), (_) async => false,
            () => 'book');
        await Future.delayed(const Duration(milliseconds: 400));
        expect((logic.loading, logic.history), (false, null));
        await download();
        await Future.delayed(Duration.zero);
        expect(logic.history?.page, 9);
        StateController.remove<ComicPageLogic<String>>();
      });
    });
  });

  group('favorites', skip: zipMissing, () {
    test('older versions see no additional folders', () async {
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        delete('Shelf', 'a');
        await read('book', 2);
      });
      final db = sqlite3.open(cluster.deviceA.favoritesDbFile.path);
      expect(
          db
              .select("select name from sqlite_master where type = 'table'")
              .map((row) => row['name']),
          unorderedEquals(['folder_sync', 'folder_order', 'Shelf']));
      db.dispose();
      final history = sqlite3.open(cluster.deviceA.historyDbFile.path);
      expect(history.select('select * from history').single.keys, [
        'target', 'title', 'subtitle', 'cover', 'time', 'type', 'ep', 'page', //
        'readEpisode', 'max_page', 'finished'
      ]);
      history.dispose();
    });

    test('the latest action wins, not the number of them', () async {
      await onA(() async {
        addFavorites('Shelf', ['toggled', 'added']);
        await upload();
      });
      await onB(download);
      await onA(() async {
        for (int i = 0; i < 3; i++) {
          delete('Shelf', 'toggled');
          addFavorites('Shelf', ['toggled']);
        }
        delete('Shelf', 'toggled');
        addFavorites('Shelf', ['independent']);
        delete('Shelf', 'independent');
      });
      await onB(() async {
        delete('Shelf', 'toggled');
        addFavorites('Shelf', ['toggled', 'independent']);
        await upload();
      });
      await onA(upload);
      await onB(download);
      for (final device in [cluster.deviceA, cluster.deviceB]) {
        expect(device.listFavoritesInDb('Shelf'),
            {'toggled', 'added', 'independent'},
            reason: device.name);
      }
    });

    test('deleting and renaming a folder reaches the other device', () async {
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        addFavorites('Before', ['c']);
        await upload();
      });
      await onB(() async {
        await download();
        addFavorites('Shelf', ['d']);
      });
      await onA(() async {
        favorites.deleteFolder('Shelf');
        favorites.rename('Before', 'After');
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('Shelf'), {'d'});
        expect(inFolder('Before'), isEmpty);
        expect(inFolder('After'), {'c'});
        await upload();
      });
      await onA(() async {
        await download();
        expect(inFolder('Shelf'), {'d'});
        expect(inFolder('After'), {'c'});
      });
    });

    test('moving to another folder reaches the other device', () async {
      await onA(() async {
        addFavorites('From', ['a', 'b']);
        addFavorites('To', ['b', 'c']);
        await upload();
      });
      await onB(download);
      await onA(() async {
        for (final target in ['a', 'b', 'c']) {
          favorites.moveComic('From', 'To', target, FavoriteType.picacg);
        }
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('From'), isEmpty);
        expect(inFolder('To'), {'a', 'b', 'c'});
      });
    });

    test('what was cleaned up while sync is off can be restored', () async {
      late String file;
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        file = await export('mine');
        // What the settings store when the address is removed.
        appdata.settings[45] = ';user;password;/';
        delete('Shelf', 'a');
        favorites.deleteFolder('Shelf');
        expect(count('favorite_clock'), 0);
        await merge(file);
        expect(inFolder('Shelf'), {'a', 'b'});
      });
    });

    test('a file that the user picks brings favorites back, for all devices',
        () async {
      late String file;
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        delete('Shelf', 'b');
        file = await export('mine');
        addFavorites('Shelf', ['b']);
        delete('Shelf', 'a');
        await upload();
      });
      await onB(download);
      await onA(() async {
        FileSelectorPlatform.instance = TestFilePicker(file);
        expect(await importData(), isTrue);
        // The file does not delete anything.
        expect(inFolder('Shelf'), {'a', 'b'});
        appdata.settings[45] = server.config;
        await upload();
      });
      await onB(() async {
        await download();
        expect(inFolder('Shelf'), {'a', 'b'});
      });
    });

    test('restoring from the cloud keeps what is deleted there', () async {
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        await upload();
      });
      await onB(() async {
        await download();
        delete('Shelf', 'b');
        await upload();
      });
      await onA(() async {
        server.failure = 'offline';
        delete('Shelf', 'a');
        await Webdav.idle;
        server.failure = '';
        expect(inFolder('Shelf'), {'b'});
        expect(await Webdav.downloadData(server.config), isTrue);
        expect(inFolder('Shelf'), {'a'});
      });
    });

    test('a deletion during the export does not damage the backup', () async {
      late String file;
      await onA(() async {
        addFavorites('Shelf', ['a', 'b']);
        // The favorites were already copied, the history not yet.
        edit('history.db',
            "update favorite_clock set tick = tick + 1, deleted = 1 "
            "where target = 'a'");
        file = await export('between');
      });
      await onB(() async {
        await merge(file);
        expect(inFolder('Shelf'), {'b'});
      });
    });

    test('only the latest deletions are kept', () async {
      FavoriteClock.maxDeleted = 5;
      late String file;
      await onA(() async {
        addFavorites('Shelf', [for (int i = 0; i < 12; i++) '$i']);
        for (int i = 0; i < 10; i++) {
          delete('Shelf', '$i');
        }
        expect(count('favorite_clock', 'deleted = 1'), 5);
        expect(count('favorite_clock', "deleted = 0 and target in ('10','11')"),
            2);
        file = await export('many');
      });
      await onB(() async {
        addFavorites('Shelf', [for (int i = 20; i < 25; i++) '$i']);
        for (int i = 20; i < 25; i++) {
          delete('Shelf', '$i');
        }
        for (int i = 0; i < 3; i++) {
          await merge(file);
          expect(count('favorite_clock', 'deleted = 1'), 5);
        }
      });
    });
  });

  group('failures', skip: zipMissing, () {
    test('a merge that fails at the end leaves both databases as they were',
        () async {
      late String file;
      await onA(() async {
        await read('book', 9);
        await read('new', 9);
        addFavorites('Shelf', ['a', 'b']);
        delete('Shelf', 'a');
        file = await export('theirs');
      });
      await onB(() async {
        addFavorites('Shelf', ['a']);
        // Older than the deletion.
        edit('history.db', 'update favorite_clock set tick = 5');
        await read('book', 2, at: start);
        String dump() {
          final db = sqlite3.open('${root.path}/history.db');
          final res = [
            for (final table in ['history', 'read_clock', 'favorite_clock'])
              db.select('select * from $table').rows
          ];
          db.dispose();
          return jsonEncode([res, inFolder('Shelf').toList()]);
        }

        final before = dump();
        edit('local_favorite.db', '''
          create trigger fail before insert on Shelf
          begin select raise(abort, 'disk full'); end;
        ''');
        await expectLater(merge(file), throwsA(anything));
        expect(dump(), before);
        edit('local_favorite.db', 'drop trigger fail');
        await merge(file);
        expect((page('book'), page('new')), (9, 9));
        expect(inFolder('Shelf'), {'b'});
      });
    });

    test('a deletion that can not be stored does not delete', () async {
      await onA(() async {
        addFavorites('Shelf', ['a']);
        edit('history.db', '''
          create trigger fail before insert on favorite_clock
          begin select raise(abort, 'disk full'); end;
        ''');
        expect(() => delete('Shelf', 'a'), throwsA(anything));
        expect(() => favorites.deleteFolder('Shelf'), throwsA(anything));
        expect(() => favorites.rename('Shelf', 'Other'), throwsA(anything));
        expect(inFolder('Shelf'), {'a'});
        edit('history.db', 'drop trigger fail');
        delete('Shelf', 'a');
        expect(inFolder('Shelf'), isEmpty);
      });
    });

    test('an update that was interrupted continues', () async {
      await onA(() async {
        await HistoryManager()
            .addHistory(makeHistory('legacy', page: 5, time: start));
        forgetClocks();
        edit('history.db',
            'create table read_clock (target text primary key, tick integer not null)');
        await read('book', 2, at: start.subtract(const Duration(days: 1)));
        expect(page('legacy'), 5);
        expect(HistoryManager().getAll().map((h) => h.target),
            ['legacy', 'book']);
        HistoryManager().remove('book');
        expect(count('read_clock', "target = 'book'"), 0);
      });
    });
  });

  group('update of a device that synced with an older version',
      skip: zipMissing, () {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    const day = 86400;
    final left = '${now - 40 * day}.picadata';
    final month = '${now - 30 * day}.picadata';
    final between = '${now - 3 * day}.picadata';
    final recent = '$now.picadata';

    late List<int> betweenData;

    /// B has all but [left] as merged, without what is new in [recent].
    Future<void> prepare() async {
      late List<int> monthData, recentData;
      await cluster.on(cluster.deviceA, () async {
        Future<List<int>> pack(String name) async =>
            File(await export(name)).readAsBytesSync();
        addFavorites('Shelf', ['gone', 'kept']);
        monthData = await pack('month');
        delete('Shelf', 'gone');
        await read('between', 4);
        betweenData = await pack('between');
        HistoryManager().remove('between');
        await read('book', 9);
        recentData = await pack('recent');
        HistoryManager().remove('book');
      });
      await cluster.on(cluster.deviceB, () async {
        await HistoryManager().addHistory(makeHistory('book', page: 2));
        addFavorites('Shelf', ['kept']);
        forgetClocks();
      });
      await onB(() async {
        Webdav.importer = (_) async => true;
        server.files.addAll({'/$left': monthData, '/$recent': recentData});
        await download();
        server.files['/$month'] = monthData;
        await download();
        Webdav.importer = null;
        expect(Webdav.state.seen.keys, {month, recent});
        expect(Webdav.state.deferred.keys, {left});
        final file = File('${root.path}/webdav_sync.json');
        final json = jsonDecode(file.readAsStringSync()) as Map;
        file.writeAsStringSync(jsonEncode(json..remove('clock')));
        Webdav.reset();
      });
    }

    test('merges the last day once more, and not what is older', () async {
      await prepare();
      await onB(() async {
        server.failure = 'get';
        expect(await Webdav.downloadData(), isFalse);
        server.failure = '';
        Webdav.reset(); // a restart
        server.files['/$between'] = betweenData;
        server.requests.clear();
        await download();
        List<String> loaded() =>
            server.requests.where((r) => r.startsWith('GET')).toList();
        expect(loaded(), ['GET /$recent', 'GET /$between']);
        expect((page('book'), page('between')), (9, 4));
        expect(inFolder('Shelf'), {'kept'});
        expect(Webdav.state.deferred.keys, {left});

        Webdav.reset();
        server.requests.clear();
        await download();
        expect(loaded(), isEmpty);
      });
    });

    test('does not merge what an older version uploaded again', () async {
      final older = '${now - 60}.picadata';
      await cluster.on(cluster.deviceA, () async {
        addFavorites('Shelf', ['gone', 'kept']);
        await read('removed', 5);
        ImageFavoriteManager.add(
            const ImageFavorite('image', '', 'image', 1, 1, {}));
        forgetClocks();
        server.files['/$older'] =
            File(await export('older')).readAsBytesSync();
        delete('Shelf', 'gone');
        HistoryManager().remove('removed');
        ImageFavoriteManager.delete(
            const ImageFavorite('image', '', 'image', 1, 1, {}));
        await read('book', 9);
        server.files['/$recent'] =
            File(await export('recent')).readAsBytesSync();
      });
      await cluster.on(cluster.deviceB, () async {
        await HistoryManager().addHistory(makeHistory('book', page: 2));
        addFavorites('Shelf', ['kept']);
        forgetClocks();
      });
      await onB(() async {
        Webdav.importer = (_) async => true;
        await download();
        Webdav.importer = null;
        expect(Webdav.state.seen.keys, {older, recent});
        final file = File('${root.path}/webdav_sync.json');
        final json = jsonDecode(file.readAsStringSync()) as Map;
        file.writeAsStringSync(jsonEncode(json..remove('clock')));
        Webdav.reset();

        server.requests.clear();
        await download();
        expect(server.requests, contains('GET /$older'));
        expect(page('book'), 9);
        expect(inFolder('Shelf'), {'kept'});
        expect(page('removed'), isNull);
        expect(ImageFavoriteManager.exist('image', 1, 1), isFalse);

        // It is noted as merged.
        Webdav.reset();
        server.requests.clear();
        await download();
        expect(server.requests.where((r) => r.startsWith('GET')), isEmpty);

        // One that this device does not know is merged as always.
        server.files['/${now - 30}.picadata'] = server.files['/$older']!;
        await download();
        expect(inFolder('Shelf'), {'gone', 'kept'});
        expect(page('removed'), 5);
        expect(ImageFavoriteManager.exist('image', 1, 1), isTrue);
      });
    });

    test('an upload before that does not hide backups from others', () async {
      await prepare();
      await cluster.on(cluster.deviceB, () async {
        // Others only trust the list of merged backups if there is a clock.
        appdata.settings[45] = '';
        await read('other', 3);
        expect(await Webdav.uploadData(server.config), isTrue);
      });
      await onA(() async {
        expect(page('book'), isNull);
        await download();
        expect(page('book'), 9);
      });
    });
  });

  test('without any clock only an entry that was not read gets a position',
      () async {
    late String file;
    await onA(() async {
      await read('opened', 7, ep: 3, episodes: {1, 3});
      await read('read', 7, ep: 3, episodes: {1, 3});
      forgetClocks();
      file = await export('older');
    });
    await onB(() async {
      await HistoryManager().addHistory(
          makeHistory('opened', ep: 0, page: 0, readEpisode: {}));
      await HistoryManager()
          .addHistory(makeHistory('read', ep: 2, page: 4, readEpisode: {2}));
      forgetClocks();
      await merge(file);
      for (final (target, ep, page, episodes) in [
        ('opened', 3, 7, {1, 3}),
        ('read', 2, 4, {1, 2, 3}),
      ]) {
        final history = HistoryManager().findSync(target)!;
        expect((history.ep, history.page), (ep, page), reason: target);
        expect(history.readEpisode, episodes, reason: target);
      }
    });
  }, skip: zipMissing);

  test('a backup of an older version does not cover others', () async {
    await onA(() async {
      await read('book', 9);
      addFavorites('Shelf', ['a']);
      delete('Shelf', 'a');
      await upload();
    });
    await onB(() async {
      // Merged the one of A, but kept its own position.
      await download();
      HistoryManager().remove('book');
      await HistoryManager().addHistory(makeHistory('book', page: 2));
      addFavorites('Shelf', ['a']);
      forgetClocks();
      final name = server.files.keys.single;
      final version = int.parse(name.substring(1).split('.').first) + 1;
      final file = await exportDataToFile(
          false, '${cluster.workspace.path}/older.picadata',
          version: version, merged: Webdav.state.seen);
      server.files['/$version.picadata'] = File(file).readAsBytesSync();
      expect(Webdav.state.seen, isNotEmpty);
      Webdav.state
        ..seen = {}
        ..save();
    });
    await onB(() async {
      await download();
      expect(page('book'), 9);
      expect(inFolder('Shelf'), isEmpty);
    });
  }, skip: zipMissing);

  test('backups are not skipped when all known ones were replaced', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await cluster.on(cluster.deviceA, () async {
      for (final (name, version) in [('early', now - 200000), ('late', now)]) {
        await read(name, 4);
        final file = await export(name);
        server.files['/$version.picadata'] = File(file).readAsBytesSync();
        HistoryManager().remove(name);
      }
    });
    await onB(() async {
      await Webdav.downloadData(); // selects the address
      HistoryManager()
        ..remove('early')
        ..remove('late');
      // It synced before, but nothing of that is left in the cloud.
      Webdav.state
        ..seen = {'1.picadata': 'gone'}
        ..deferred = {}
        ..save();
      await download();
      expect((page('early'), page('late')), (4, 4));
      expect(Webdav.state.deferred, isEmpty);
    });
  }, skip: zipMissing);
}
