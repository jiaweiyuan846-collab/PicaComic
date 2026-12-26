import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'sync_harness.dart' hide png, emptyZip;

/// Pre-review tests for Batch 2 "换设备接着看".
/// Each finding has a passing baseline test and a failing regression test.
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
      // Open SQLite handles may remain in root.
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

  void addFavorites(String folder, Iterable<String> targets) {
    if (!favorites.folderNames.contains(folder)) favorites.createFolder(folder);
    for (final target in targets) {
      favorites.addComic(folder, makeFavorite(target));
    }
  }

  void deleteFav(String folder, String target) =>
      favorites.deleteComicWithTarget(folder, target, FavoriteType.picacg);

  Set<String> inFolder(String folder) => {
        if (favorites.folderNames.contains(folder))
          for (final comic in favorites.getAllComics(folder)) comic.target
      };

  Future<String> exportBackup(String name) => Webdav.exclusive(() =>
      exportDataToFile(false, '${cluster.workspace.path}/$name.picadata'));

  void edit(String name, String sql) {
    final db = sqlite3.open('${root.path}/$name');
    db.execute(sql);
    db.dispose();
    HistoryManager().updateCache();
  }

  void forgetClocks() => edit('history.db', '''
        drop trigger if exists remove_read_clock;
        drop table if exists read_clock;
        drop table if exists favorite_clock;
      ''');

  /// Builds a legacy backup (no read_clock / favorite_clock) with a single
  /// history row and optional favorites.
  List<int> buildLegacyBackup({
    required String name,
    required List<Map<String, Object?>> historyRows,
    Map<String, List<String>> folderComics = const {},
    int? versionSec,
  }) {
    final dir = Directory('${cluster.workspace.path}/legacy_$name')
      ..createSync(recursive: true);
    final hPath = '${dir.path}/history.db';
    final fPath = '${dir.path}/local_favorite.db';
    final hDb = sqlite3.open(hPath);
    hDb.execute('''
      CREATE TABLE history (
        target text primary key, title text, subtitle text, cover text,
        time int, type int, ep int, page int, readEpisode text, max_page int
      );
    ''');
    for (final r in historyRows) {
      hDb.execute(
        'INSERT INTO history VALUES (?,?,?,?,?,?,?,?,?,?)',
        [
          r['target'],
          r['title'] ?? 'title',
          r['subtitle'] ?? 'sub',
          r['cover'] ?? '',
          r['time'],
          r['type'] ?? 0,
          r['ep'] ?? 1,
          r['page'] ?? 1,
          r['readEpisode'] ?? '1',
          r['max_page'] ?? 20,
        ],
      );
    }
    hDb.dispose();

    final fDb = sqlite3.open(fPath);
    fDb.execute('''
      CREATE TABLE folder_sync (folder_name text primary key, time TEXT, key TEXT, sync_data TEXT);
      CREATE TABLE folder_order (folder_name text primary key, order_value int);
    ''');
    for (final entry in folderComics.entries) {
      fDb.execute('''
        CREATE TABLE "${entry.key}" (
          target text, name TEXT, author TEXT, type int, tags TEXT,
          cover_path TEXT, time TEXT, display_order int,
          primary key (target, type)
        );
      ''');
      for (int i = 0; i < entry.value.length; i++) {
        fDb.execute(
          'INSERT INTO "${entry.key}" VALUES (?,?,?,?,?,?,?,?)',
          [
            entry.value[i],
            entry.value[i],
            'author',
            0,
            '',
            '',
            '2026-05-01 08:00:00',
            i
          ],
        );
      }
    }
    fDb.dispose();

    final zipPath = '${dir.path}/$name.picadata';
    final z = ZipFile.open(zipPath);
    final data = appdata.toJson();
    if (versionSec != null) {
      data['settings'] = List<String>.from(appdata.settings)
        ..[46] = '$versionSec';
    }
    z.addFileFromBytes('appdata', utf8.encode(jsonEncode(data)));
    z.addFile('history.db', hPath);
    z.addFile('local_favorite.db', fPath);
    z.close();
    return File(zipPath).readAsBytesSync();
  }

  DeviceSlot createDevice(String name) {
    final data = Directory('${cluster.workspace.path}/${name}_data')
      ..createSync(recursive: true);
    final dl = Directory('${cluster.workspace.path}/${name}_download')
      ..createSync(recursive: true);
    Directory('${data.path}/comic_source').createSync(recursive: true);
    final slot = DeviceSlot(name, data, dl);
    final hDb = sqlite3.open(slot.historyDbFile.path);
    hDb.execute('''
      CREATE TABLE IF NOT EXISTS history (
        target text primary key, title text, subtitle text, cover text,
        time int, type int, ep int, page int, readEpisode text,
        max_page int, finished int
      );
      CREATE TABLE IF NOT EXISTS image_favorites (
        id text, cover text, title text, ep int, page int, other text,
        primary key (id, ep, page)
      );
    ''');
    hDb.dispose();
    final fDb = sqlite3.open(slot.favoritesDbFile.path);
    fDb.execute('''
      CREATE TABLE IF NOT EXISTS folder_sync (
        folder_name text primary key, time TEXT, key TEXT, sync_data TEXT
      );
      CREATE TABLE IF NOT EXISTS folder_order (
        folder_name text primary key, order_value int
      );
    ''');
    fDb.dispose();
    return slot;
  }

  group('Item 1: accidental favorite deletion', skip: zipMissing, () {
    test(
        'item1 baseline: manual local backup restore overrides local tombstone and propagates',
        () async {
      late String backup;
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        backup = await exportBackup('a_t1');
        await upload();
      });
      await onB(download);
      await onA(() async {
        deleteFav('Shelf', 'fav-1');
        await upload();
      });
      await onB(download);
      expect(cluster.deviceB.hasFavoriteInDb('Shelf', 'fav-1'), isFalse);

      // A already has the local tombstone for fav-1, then picks the local backup.
      await onA(() async {
        FileSelectorPlatform.instance = TestFilePicker(backup);
        expect(await importData(), isTrue);
        expect(inFolder('Shelf'), {'fav-1', 'fav-2'});
        appdata.settings[45] = server.config;
        await upload();
      });
      await onB(download);
      expect(cluster.deviceB.hasFavoriteInDb('Shelf', 'fav-1'), isTrue);
    });

    test(
        'item1: manual local backup restore survives older cloud deletion even when local device has no tombstone',
        () async {
      late String backup;
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        backup = await exportBackup('a_before_b_del');
        await upload();
      });
      await onB(() async {
        await download();
        // B deletes fav-1 at a newer tick and uploads to cloud.
        await Future.delayed(const Duration(milliseconds: 20));
        deleteFav('Shelf', 'fav-1');
        await upload();
      });

      // A clears all data (or is a fresh/reinstalled device) so A has NO local
      // tombstone, then manually imports the local backup to restore fav-1.
      await onA(() async {
        await clearAppdata();
        FileSelectorPlatform.instance = TestFilePicker(backup);
        expect(await importData(), isTrue);
        expect(inFolder('Shelf'), {'fav-1', 'fav-2'});
        appdata.settings[45] = server.config;
        await download();
        await upload();
      });
      await onB(download);

      // The manually restored favorite must NOT be wiped by B's older deletion.
      expect(
        cluster.deviceA.hasFavoriteInDb('Shelf', 'fav-1'),
        isTrue,
        reason: 'Manually restored favorite on A was deleted by older cloud tombstone',
      );
      expect(
        cluster.deviceB.hasFavoriteInDb('Shelf', 'fav-1'),
        isTrue,
        reason: 'Manually restored favorite must also propagate to B',
      );
    });

    test(
        'item1 baseline: deleting while sync is off lets cloud restore bring it back',
        () async {
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onA(() async {
        // Sync disabled -> deletion leaves no tombstone.
        appdata.settings[45] = ';user;password;/';
        deleteFav('Shelf', 'fav-1');
        expect(inFolder('Shelf'), {'fav-2'});
        expect(await Webdav.downloadData(server.config), isTrue);
        expect(inFolder('Shelf'), {'fav-1', 'fav-2'});
      });
    });

    test(
        'item1: Webdav.downloadData(config) restore brings back locally deleted favorite and does not delete it on B',
        () async {
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onB(download);

      // A goes offline and accidentally deletes fav-1 (not uploaded yet).
      server.failure = 'offline';
      await onA(() async {
        deleteFav('Shelf', 'fav-1');
        expect(inFolder('Shelf'), {'fav-2'});
      });
      server.failure = '';

      // User opens WebDAV settings and runs "下载数据" (Webdav.downloadData(config))
      // to restore from the cloud backup that still contains fav-1.
      await onA(() async {
        expect(await Webdav.downloadData(server.config), isTrue);
        expect(
          inFolder('Shelf'),
          {'fav-1', 'fav-2'},
          reason: 'Cloud restore must bring back fav-1 that exists in the cloud backup',
        );
        // Subsequent upload from A must not propagate the cancelled deletion to B.
        await upload();
      });
      await onB(download);
      expect(
        cluster.deviceB.hasFavoriteInDb('Shelf', 'fav-1'),
        isTrue,
        reason: 'B must keep fav-1 after A restored from cloud',
      );
    });
  });

  group('Item 2: mixed old and new versions', skip: zipMissing, () {
    test(
        'item2 baseline: fresh new device pulls A backup and propagates to C',
        () async {
      final deviceC = createDevice('deviceC');
      await onA(() async {
        await read('book-1', 2, ep: 1, episodes: {1});
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onB(download);
      await onA(() async {
        await read('book-1', 10, ep: 2, episodes: {1, 2});
        deleteFav('Shelf', 'fav-1');
        await upload();
      });
      await onB(() async {
        await download();
        await read('book-other', 3, ep: 1, episodes: {1});
        await upload();
      });
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      for (final slot in [cluster.deviceB, deviceC]) {
        expect(
          (slot.readHistoryRow('book-1')?['ep'],
              slot.readHistoryRow('book-1')?['page']),
          (2, 10),
          reason: slot.name,
        );
        expect(slot.hasFavoriteInDb('Shelf', 'fav-1'), isFalse,
            reason: slot.name);
      }
    });

    test(
        'item2: device upgraded after old version synced a new backup must re-merge it and not hide it from device C',
        () async {
      final deviceC = createDevice('deviceC');

      // Initial state synced across A (new) and B (still on old version 2945a94b).
      await onA(() async {
        await read('book-1', 2, ep: 1, episodes: {1});
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onB(() async {
        await download();
        // Simulate B being on old version 2945a94b (no read_clock/favorite_clock).
        forgetClocks();
      });

      // A (new) advances book-1 to (2, 10), deletes fav-1, and uploads v2.
      await onA(() async {
        await read('book-1', 10, ep: 2, episodes: {1, 2});
        deleteFav('Shelf', 'fav-1');
        await upload();
      });

      // Simulate old version 2945a94b on B syncing v2:
      // Old mergeBackup does INSERT OR IGNORE (keeps book-1 at (1,2) and fav-1
      // intact, writes no clocks), while old WebdavBackups.pull records v2 in
      // webdav_sync.json's `seen` map (without any version field).
      final v2Name = server.files.keys
          .map((k) => k.substring(1))
          .where((k) => k.endsWith('.picadata'))
          .reduce((a, b) =>
              int.parse(a.split('.').first) > int.parse(b.split('.').first)
                  ? a
                  : b);
      final v2Bytes = server.files['/$v2Name']!;
      // Compute the exact identity string that WebdavBackups._identity uses.
      await onB(() async {
        final syncJson = File('${root.path}/webdav_sync.json');
        // Let Webdav.downloadData run with a stubbed importer that mimics
        // old 2945a94b (no-op on existing rows, returns true) so WebdavBackups.pull
        // records the exact server identity in state.seen!
        Webdav.importer = (_) async => true;
        expect(await Webdav.downloadData(), isTrue);
        Webdav.importer = null;
        // Confirm old 2945a94b left v2 in state.seen and had no clock field.
        final updated =
            jsonDecode(syncJson.readAsStringSync()) as Map<String, dynamic>;
        expect((updated['seen'] as Map).containsKey(v2Name), isTrue);
        updated.remove('clock');
        syncJson.writeAsStringSync(jsonEncode(updated));
        // The restart: without it the state in memory is used, not this file.
        Webdav.reset();
        expect(v2Bytes.isNotEmpty, isTrue);
      });

      // Now B upgrades to the new version, restarts, syncs, then reads another
      // comic `book-other` and uploads v3 (which now has non-empty read_clock!).
      await onB(() async {
        await download();
        await read('book-other', 3, ep: 1, episodes: {1});
        await upload();
      });

      // Device C (new) syncs from cloud (sees v3 first, with v3 claiming v2 in merged).
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      // Both upgraded B and new C must have A's progress (2, 10) and fav-1 deleted!
      for (final slot in [cluster.deviceB, deviceC]) {
        expect(
          (slot.readHistoryRow('book-1')?['ep'],
              slot.readHistoryRow('book-1')?['page']),
          (2, 10),
          reason:
              '${slot.name} missed A progress from $v2Name because old version marked it seen',
        );
        expect(
          slot.hasFavoriteInDb('Shelf', 'fav-1'),
          isFalse,
          reason:
              '${slot.name} missed A deletion of fav-1 from $v2Name because old version marked it seen',
        );
      }
    });

    test(
        'item2 baseline: new device with read_clock stamp unions readEpisode from old version backup',
        () async {
      final t1 = DateTime.utc(2026, 5, 1, 10, 0).millisecondsSinceEpoch;
      final t2 = DateTime.utc(2026, 5, 1, 11, 0).millisecondsSinceEpoch;

      await onA(() async {
        await read('book-stamped', 4, ep: 1, episodes: {1},
            at: DateTime.fromMillisecondsSinceEpoch(t1, isUtc: true));
      });

      // Old version device uploads book-stamped with chapters {1, 2, 3} read.
      final legacyBytes = buildLegacyBackup(
        name: 'stamped_old',
        historyRows: [
          {
            'target': 'book-stamped',
            'time': t2,
            'ep': 3,
            'page': 7,
            'readEpisode': '1,2,3',
          },
        ],
        versionSec: t2 ~/ 1000,
      );
      server.files['/${t2 ~/ 1000}.picadata'] = legacyBytes;

      await onA(download);
      expect(
        cluster.deviceA.readHistoryEpisodes('book-stamped'),
        containsAll([1, 2, 3]),
      );
    });

    test(
        'item2: upgraded new device must still union readEpisode from old version backup when local row has no read_clock stamp',
        () async {
      final t1 = DateTime.utc(2026, 5, 1, 10, 0).millisecondsSinceEpoch;
      final t2 = DateTime.utc(2026, 5, 1, 11, 0).millisecondsSinceEpoch;

      // Device A has a pre-upgrade history row (so read_clock has no stamp for it).
      await onA(() async {
        await HistoryManager().addHistory(makeHistory(
          'book-legacy',
          ep: 1,
          page: 4,
          readEpisode: {1},
          time: DateTime.fromMillisecondsSinceEpoch(t1, isUtc: true),
        ));
        forgetClocks();
      });

      // Old version Device B reads chapters 2 and 3 and uploads a legacy backup.
      final legacyBytes = buildLegacyBackup(
        name: 'legacy_ch23',
        historyRows: [
          {
            'target': 'book-legacy',
            'time': t2,
            'ep': 3,
            'page': 7,
            'readEpisode': '1,2,3',
          },
        ],
        versionSec: t2 ~/ 1000,
      );
      server.files['/${t2 ~/ 1000}.picadata'] = legacyBytes;

      await onA(download);
      expect(
        cluster.deviceA.readHistoryEpisodes('book-legacy'),
        containsAll([1, 2, 3]),
        reason:
            'Upgraded device must union readEpisode from old backup even when local row has no read_clock stamp',
      );
    });
  });

  group('Item 3: skewed device clock', skip: zipMissing, () {
    test(
        'item3 baseline: when clocks match server, first sync merges concurrent manual upload and other device backup',
        () async {
      final deviceC = createDevice('deviceC');
      final now = DateTime.now();
      server.serverDate = now;

      // A connects first (learns clockOffset = 0 while server is empty).
      await onA(download);

      // B uploads a recent backup (disable auto-upload while seeding B's data
      // so only the simulated B backup at `now` is placed on the server).
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = '';
        await read('book-b', 6, ep: 1, episodes: {1}, at: now);
        addFavorites('Shelf', ['fav-b']);
        final bVersion = now.millisecondsSinceEpoch ~/ 1000;
        final bPath = await exportDataToFile(
          false,
          '${cluster.workspace.path}/b_base.picadata',
          version: bVersion,
        );
        server.files['/$bVersion.picadata'] = File(bPath).readAsBytesSync();
      });

      // A does a manual upload (config passed) without pulling B first.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        await read('book-a', 4, ep: 1, episodes: {1}, at: now);
        expect(await Webdav.uploadData(server.config), isTrue);
      });

      // Fresh device C does its first sync: both backups are within 24h so both merge.
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      expect(deviceC.readHistoryRow('book-a')?['page'], 4);
      expect(deviceC.readHistoryRow('book-b')?['page'], 6);
      expect(deviceC.hasFavoriteInDb('Shelf', 'fav-b'), isTrue);
      expect(Webdav.state.deferred, isEmpty);
    });

    test(
        'item3: calibrated device with +30h clock must publish using server-calibrated time so fresh device does not defer recent backup',
        () async {
      final deviceC = createDevice('deviceC');
      final realNow = DateTime.now().subtract(const Duration(hours: 30));

      // Device A's local clock is 30 hours fast (within readClock's 48h window).
      // A contacts server first and learns clockOffset ~= -30h.
      server.serverDate = realNow;
      await onA(() async {
        await download();
        expect(Webdav.state.clockOffset / 3600000, closeTo(-30, 0.2));
      });

      // Device B has accurate clock (= realNow) and uploads a backup right now.
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = '';
        await read('book-b', 6, ep: 1, episodes: {1}, at: realNow);
        addFavorites('Shelf', ['fav-b']);
        final bVersion = realNow.millisecondsSinceEpoch ~/ 1000;
        final bPath = await exportDataToFile(
          false,
          '${cluster.workspace.path}/b_real.picadata',
          version: bVersion,
        );
        server.files['/$bVersion.picadata'] = File(bPath).readAsBytesSync();
      });

      // A does a manual upload (Webdav.uploadData(config)) without pulling B first.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = '';
        await read('book-a', 4, ep: 1, episodes: {1});
        expect(await Webdav.uploadData(server.config), isTrue);
      });

      // Fresh device C syncs for the first time right after: B's backup was just
      // uploaded seconds ago, so it must NOT be deferred as >24h old!
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      expect(
        deviceC.readHistoryRow('book-b')?['page'],
        6,
        reason:
            'A published with uncalibrated DateTime.now() (+30h), causing C to defer B recent backup',
      );
      expect(
        deviceC.hasFavoriteInDb('Shelf', 'fav-b'),
        isTrue,
        reason: 'C missed B recent favorite because B backup was deferred',
      );
    });
  });

  group('Re-review of 9c4540fe..09f0de83 fixes', skip: zipMissing, () {
    test(
        'rereview baseline: fresh device joining via normal downloadData preserves offline deletion from another device',
        () async {
      final deviceC = createDevice('deviceC');

      // A adds fav-1 and fav-2 and uploads v1; B syncs v1.
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onB(download);

      // B goes offline and deletes fav-1 at T1.
      await Future.delayed(const Duration(milliseconds: 25));
      server.failure = 'offline';
      await onB(() async {
        deleteFav('Shelf', 'fav-1');
        expect(inFolder('Shelf'), {'fav-2'});
      });
      server.failure = '';

      // Fresh device C joins via normal downloadData (restore: false) at T2 > T1,
      // then reads a comic and uploads v2.
      await Future.delayed(const Duration(milliseconds: 25));
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
        await read('c-book', 3);
        await upload();
      });

      // B comes back online and syncs; A and C pull.
      await onB(() async {
        await download();
        await upload();
      });
      await onA(download);
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      for (final slot in [cluster.deviceA, cluster.deviceB, deviceC]) {
        expect(slot.hasFavoriteInDb('Shelf', 'fav-1'), isFalse,
            reason: '${slot.name} should keep fav-1 deleted');
        expect(slot.hasFavoriteInDb('Shelf', 'fav-2'), isTrue,
            reason: '${slot.name} should keep fav-2');
      }
    });

    test(
        'rereview: fresh device joining via Webdav.downloadData(config) must not re-stamp untouched favorites and resurrect another device offline deletion',
        () async {
      final deviceC = createDevice('deviceC');

      // A adds fav-1 and fav-2 at T0 and uploads v1; B syncs v1.
      await onA(() async {
        addFavorites('Shelf', ['fav-1', 'fav-2']);
        await upload();
      });
      await onB(download);

      // B goes offline and deletes fav-1 at T1 > T0.
      await Future.delayed(const Duration(milliseconds: 25));
      server.failure = 'offline';
      await onB(() async {
        deleteFav('Shelf', 'fav-1');
        expect(inFolder('Shelf'), {'fav-2'});
      });
      server.failure = '';

      // Fresh device C configures WebDAV via settings "下载数据"
      // (Webdav.downloadData(config), restore: true) at T2 > T1, then reads a
      // comic and uploads v2 without ever touching fav-1.
      await Future.delayed(const Duration(milliseconds: 25));
      await cluster.on(deviceC, () async {
        expect(await Webdav.downloadData(server.config), isTrue);
        appdata.settings[45] = server.config;
        await read('c-book', 3);
        await upload();
      });

      // B comes back online and syncs; A and C pull.
      await onB(() async {
        await download();
        await upload();
      });
      await onA(download);
      await cluster.on(deviceC, () async {
        appdata.settings[45] = server.config;
        await download();
      });

      // B's offline deletion of fav-1 must NOT be resurrected just because C
      // joined WebDAV via "下载数据".
      for (final slot in [cluster.deviceA, cluster.deviceB, deviceC]) {
        expect(
          slot.hasFavoriteInDb('Shelf', 'fav-1'),
          isFalse,
          reason:
              '${slot.name}: Webdav.downloadData(config) on C stamped fav-1 with now and resurrected B offline deletion',
        );
        expect(slot.hasFavoriteInDb('Shelf', 'fav-2'), isTrue,
            reason: slot.name);
      }
    });
  });
}
