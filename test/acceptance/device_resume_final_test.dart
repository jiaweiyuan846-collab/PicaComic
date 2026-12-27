import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:isolate';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'reader_test_harness.dart' show FakeReadingData;
import 'sync_harness.dart' hide png, emptyZip;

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
}
