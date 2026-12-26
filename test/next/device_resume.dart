import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zip_flutter/zip_flutter.dart';

import '../acceptance/sync_harness.dart';

/// Batch 2 acceptance exam: "换设备接着看" (Cross-device resume & sync).
///
/// NOTE: File intentionally does NOT end in `_test.dart` so full test runs stay
/// unaffected until Batch 2 implementation begins. Run directly via:
/// `flutter test --no-pub -j 2 test/next/device_resume.dart`
///
/// Every test uses two completely separate temporary device data directories
/// ([TwoDeviceCluster.deviceA] and [TwoDeviceCluster.deviceB]) and verifies the
/// resulting SQLite databases directly via existing export/import/WebDAV APIs.
void main() {
  late Directory root;
  late ExtendedFakeWebdav server;
  late TwoDeviceCluster cluster;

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
    cluster = await TwoDeviceCluster.create();
    Webdav.importer = null;
    Webdav.exporter = (version) => exportDataToFile(
        false, '${cluster.workspace.path}/sync-$version.picadata',
        version: version, merged: {...Webdav.state.seen, ...Webdav.state.own});
  });

  tearDown(() async {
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

  /// Helper to seed downloaded volumes for a merged series inside [slot]'s
  /// own download library directory.
  void seedSeriesLibrary(DeviceSlot slot) {
    final libPath = slot.downloadDir.path;
    final db = sqlite3.open('$libPath/download.db');
    try {
      db.execute('''
        CREATE TABLE IF NOT EXISTS download (
          id text primary key,
          title text,
          subtitle text,
          time int,
          directory text,
          size int,
          json text
        );
      ''');
      void addVol(String id, String name, int orderTime, {List<int>? chapters}) {
        final dir = Directory('$libPath/$id')..createSync(recursive: true);
        File('${dir.path}/cover.jpg').writeAsBytesSync(png);
        for (final ep in chapters ?? [0]) {
          final folder = Directory(ep == 0 ? dir.path : '${dir.path}/$ep')
            ..createSync(recursive: true);
          for (int i = 0; i < 10; i++) {
            File('${folder.path}/$i.png').writeAsBytesSync(png);
          }
        }
        db.execute('INSERT OR REPLACE INTO download VALUES (?,?,?,?,?,?,?)', [
          'src-$id',
          name,
          'author',
          orderTime,
          id,
          1.0,
          jsonEncode({
            'comicSize': 1.0,
            'downloadedEps': [for (final c in chapters ?? [1]) c - 1],
            'chapters': chapters == null
                ? null
                : {for (final c in chapters) 'c$c': 'Chapter $c'},
            'id': 'src-$id',
            'name': name,
            'subTitle': 'author',
            'tags': <String>[],
            'sourceKey': 'src',
            'sourceName': 'Source',
            'cover': '',
            'comicId': id,
          }),
        ]);
      }

      addVol('vol1', '夏日物语 第1话', 1, chapters: [1, 3]);
      addVol('vol2', '夏日物语 第2话', 2);
      addVol('vol3', '夏日物语 第3话', 3);
    } finally {
      db.dispose();
    }
  }

  /// Helper to update a comic's reading progress on the currently mounted device.
  Future<void> readTo(
    String target, {
    required int ep,
    required int page,
    required Set<int> readEpisode,
    required DateTime at,
  }) async {
    var h = HistoryManager().findSync(target);
    if (h == null) {
      h = makeHistory(
        target,
        ep: ep,
        page: page,
        readEpisode: readEpisode,
        time: at,
      );
      await HistoryManager().addHistory(h);
    } else {
      h
        ..ep = ep
        ..page = page
        ..readEpisode = {...h.readEpisode, ...readEpisode}
        ..time = at;
    }
    await HistoryManager().saveReadHistory(h, false, at);
  }

  group('Batch 2: cross-device resume & deletion sync', skip: zipMissing, () {
    test(
        '1a. A reads to page 8 offline after B reads to page 3 and uploads; both converge to page 8 and union readEpisode',
        () async {
      final t0 = DateTime.utc(2026, 5, 1, 10, 0);
      final t1 = t0.add(const Duration(minutes: 10));
      final t2 = t0.add(const Duration(minutes: 20));

      // Initial sync: both A and B have book-1 at ep 1, page 1.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('book-1', ep: 1, page: 1, readEpisode: {1}, at: t0);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
      });

      // B reads to page 3 (with chapter 2 read) at T1 and uploads.
      await cluster.on(cluster.deviceB, () async {
        await readTo('book-1', ep: 1, page: 3, readEpisode: {1, 2}, at: t1);
        expect(await Webdav.uploadData(), isTrue);
      });

      // A is offline and reads to page 8 (with chapter 3 read) at T2 > T1.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        await readTo('book-1', ep: 1, page: 8, readEpisode: {1, 3}, at: t2);
      });
      server.failure = '';

      // A reconnects and syncs; then B syncs.
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      // Both devices must stop at the genuinely latest read (page 8) and keep
      // the union of all read episodes ({1, 2, 3}).
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('book-1');
        expect(row, isNotNull, reason: slot.name);
        expect(row!['ep'], 1, reason: '${slot.name} ep');
        expect(row['page'], 8, reason: '${slot.name} must converge to page 8');
        expect(
          slot.readHistoryEpisodes('book-1'),
          containsAll([1, 2, 3]),
          reason: '${slot.name} must union readEpisode',
        );
      }
    });

    test(
        '1b. A reads to page 8 offline earlier, B reads to page 3 later and uploads; both converge to genuinely latest (page 3)',
        () async {
      final t0 = DateTime.utc(2026, 5, 1, 10, 0);
      final t1 = t0.add(const Duration(minutes: 10));
      final t2 = t0.add(const Duration(minutes: 25));

      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('book-1b', ep: 1, page: 1, readEpisode: {1}, at: t0);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
      });

      // A reads to page 8 at T1 while offline.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        await readTo('book-1b', ep: 1, page: 8, readEpisode: {1, 2}, at: t1);
      });
      server.failure = '';

      // B reads to page 3 at T2 > T1 (genuinely later) and uploads.
      await cluster.on(cluster.deviceB, () async {
        await readTo('book-1b', ep: 1, page: 3, readEpisode: {1, 3}, at: t2);
        expect(await Webdav.uploadData(), isTrue);
      });

      // A reconnects and syncs; B pulls.
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('book-1b');
        expect(row, isNotNull, reason: slot.name);
        expect(row!['page'], 3,
            reason:
                '${slot.name} must stop at genuinely latest read (page 3, not blind max)');
        expect(
          slot.readHistoryEpisodes('book-1b'),
          containsAll([1, 2, 3]),
          reason: '${slot.name} must keep union of readEpisode',
        );
      }
    });

    test(
        '2. two devices with clocks differing by 6 hours still advance to causally newer progress',
        () async {
      final realT1 = DateTime.utc(2026, 5, 2, 12, 0);
      final realT2 = realT1.add(const Duration(minutes: 15));
      // Device A's local clock is 6 hours FAST compared to real time / server.
      final skewedA = realT1.add(const Duration(hours: 6));

      server.serverDate = realT1;
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('book-skew', ep: 1, page: 3, readEpisode: {1}, at: skewedA);
        expect(await Webdav.uploadData(), isTrue);
      });

      // Device B has an accurate clock (realT2 < skewedA by 5h45m!).
      // B syncs A's progress (ep 1, page 3), then continues reading to ep 2, page 9.
      server.serverDate = realT2;
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
        expect(HistoryManager().findSync('book-skew')?.page, 3);

        await readTo('book-skew',
            ep: 2, page: 9, readEpisode: {1, 2}, at: realT2);
        expect(await Webdav.uploadData(), isTrue);
      });

      // Device A pulls B's causally newer progress.
      server.serverDate = realT2.add(const Duration(minutes: 1));
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('book-skew');
        expect(row, isNotNull, reason: slot.name);
        expect(
          (row!['ep'], row['page']),
          (2, 9),
          reason:
              '${slot.name}: skewed +6h clock on old read must not override causally newer progress',
        );
        expect(slot.readHistoryEpisodes('book-skew'), containsAll([1, 2]));
      }
    });

    test(
        '3. favorite deletion propagates and does not resurrect; re-favoriting after deletion stays',
        () async {
      // Seed both devices with fav-1 and fav-2 in Shelf.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        LocalFavoritesManager().createFolder('Shelf');
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-1'));
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-2'));
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
      });

      // A goes offline and deletes fav-1; meanwhile B still has fav-1 and adds fav-3.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        LocalFavoritesManager()
            .deleteComicWithTarget('Shelf', 'fav-1', FavoriteType.picacg);
      });
      server.failure = '';
      await cluster.on(cluster.deviceB, () async {
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-3'));
        expect(await Webdav.uploadData(), isTrue);
      });

      // A reconnects and syncs; B syncs.
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      // Deletion must win and NOT be resurrected by B's snapshot!
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        expect(
          slot.hasFavoriteInDb('Shelf', 'fav-1'),
          isFalse,
          reason: '${slot.name}: deleted favorite must not be resurrected',
        );
        expect(
          slot.listFavoritesInDb('Shelf'),
          unorderedEquals(['fav-2', 'fav-3']),
          reason: '${slot.name}: other favorites must remain',
        );
      }

      // Now B re-favorites fav-1 after the deletion and uploads; A syncs.
      await Future.delayed(const Duration(milliseconds: 50));
      await cluster.on(cluster.deviceB, () async {
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-1'));
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        expect(
          slot.hasFavoriteInDb('Shelf', 'fav-1'),
          isTrue,
          reason: '${slot.name}: re-favorited comic after deletion must stay',
        );
      }
    });

    test(
        '4. one device offline for 5 days reconnects and converges progress and deletions',
        () async {
      final day0 = DateTime.utc(2026, 5, 1, 10, 0);
      final day1 = day0.add(const Duration(days: 1));
      final day2 = day0.add(const Duration(days: 2));
      final day3 = day0.add(const Duration(days: 3));
      final day4 = day0.add(const Duration(days: 4));
      final day5 = day0.add(const Duration(days: 5));

      // Day 0: both synced with shared comic and favorite.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('shared-book', ep: 1, page: 2, readEpisode: {1}, at: day0);
        LocalFavoritesManager().createFolder('Shelf');
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-old'));
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
      });

      // Days 1..5: B uploads across multiple days while A is completely offline.
      await cluster.on(cluster.deviceB, () async {
        await readTo('b-day1', ep: 1, page: 5, readEpisode: {1}, at: day1);
        final p1 = await exportDataToFile(
            false, '${cluster.workspace.path}/b-d1.picadata',
            version: day1.millisecondsSinceEpoch ~/ 1000);
        server.files['/${day1.millisecondsSinceEpoch ~/ 1000}.picadata'] =
            File(p1).readAsBytesSync();

        await readTo('shared-book', ep: 1, page: 5, readEpisode: {1}, at: day2);
        final p2 = await exportDataToFile(
            false, '${cluster.workspace.path}/b-d2.picadata',
            version: day2.millisecondsSinceEpoch ~/ 1000);
        server.files['/${day2.millisecondsSinceEpoch ~/ 1000}.picadata'] =
            File(p2).readAsBytesSync();

        await readTo('b-day5', ep: 3, page: 7, readEpisode: {1, 2, 3}, at: day5);
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-new'));
        expect(await Webdav.uploadData(), isTrue);
      });

      // While offline on Day 3 & Day 4, A deletes fav-old and advances shared-book further.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        LocalFavoritesManager()
            .deleteComicWithTarget('Shelf', 'fav-old', FavoriteType.picacg);
        await readTo('a-offline', ep: 1, page: 4, readEpisode: {1}, at: day3);
        await readTo('shared-book',
            ep: 2, page: 11, readEpisode: {1, 2}, at: day4);
      });
      server.failure = '';

      // Day 5: A reconnects and syncs; then B syncs.
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        expect(
          (slot.readHistoryRow('shared-book')?['ep'],
              slot.readHistoryRow('shared-book')?['page']),
          (2, 11),
          reason: '${slot.name}: shared-book must converge to Day 4 (ep 2, p11)',
        );
        expect(slot.readHistoryEpisodes('shared-book'), containsAll([1, 2]));
        expect(slot.readHistoryRow('a-offline')?['page'], 4, reason: slot.name);
        expect(slot.readHistoryRow('b-day1')?['page'], 5, reason: slot.name);
        expect(slot.readHistoryRow('b-day5')?['page'], 7, reason: slot.name);
        expect(slot.hasFavoriteInDb('Shelf', 'fav-new'), isTrue,
            reason: slot.name);
        expect(slot.hasFavoriteInDb('Shelf', 'fav-old'), isFalse,
            reason: '${slot.name}: offline deletion must survive 5-day offline gap');
      }
    });

    test(
        '5. old-version backup or damaged backup never overwrites newer progress or resurrects deletions',
        () async {
      final tOld = DateTime.utc(2026, 5, 1, 8, 0);
      final tNew = DateTime.utc(2026, 5, 1, 12, 0);

      // Device A has newer progress (ep 2, page 15) and deleted fav-old.
      server.failure = 'offline';
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('book-good',
            ep: 2, page: 15, readEpisode: {1, 2}, at: tNew);
        LocalFavoritesManager().createFolder('Shelf');
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-keep'));
        LocalFavoritesManager().addComic('Shelf', makeFavorite('fav-del'));
        LocalFavoritesManager()
            .deleteComicWithTarget('Shelf', 'fav-del', FavoriteType.picacg);
      });
      server.failure = '';
      server.files.clear();

      // Build a legacy/old-version backup (plain v1 schema, no Batch 2 sync metadata)
      // containing stale progress for book-good (ep 1, page 2), deleted fav-del,
      // AND one genuinely missing comic 'from-legacy'.
      final oldZipPath = '${cluster.workspace.path}/old-client.picadata';
      final oldHistDb = sqlite3.open('${cluster.workspace.path}/old-h.db');
      oldHistDb.execute('''
        CREATE TABLE history (
          target text primary key, title text, subtitle text, cover text,
          time int, type int, ep int, page int, readEpisode text, max_page int
        );
        INSERT INTO history VALUES (
          'book-good','title','a','',${tOld.millisecondsSinceEpoch},0,1,2,'1',20
        );
        INSERT INTO history VALUES (
          'from-legacy','title','a','',${tOld.millisecondsSinceEpoch},0,1,6,'1',20
        );
      ''');
      oldHistDb.dispose();

      final oldFavDb = sqlite3.open('${cluster.workspace.path}/old-f.db');
      oldFavDb.execute('''
        CREATE TABLE "Shelf" (
          target text, name TEXT, author TEXT, type int, tags TEXT,
          cover_path TEXT, time TEXT, display_order int,
          primary key (target, type)
        );
        INSERT INTO "Shelf" VALUES (
          'fav-del','name','a',0,'tag','','2026-05-01 08:00:00',0
        );
      ''');
      oldFavDb.dispose();

      final z = ZipFile.open(oldZipPath);
      final data = appdata.toJson();
      data['settings'] = List<String>.from(appdata.settings)
        ..[46] = '${tOld.millisecondsSinceEpoch ~/ 1000}';
      z.addFileFromBytes(
          'appdata', utf8.encode(jsonEncode(data)));
      z.addFile('history.db', '${cluster.workspace.path}/old-h.db');
      z.addFile('local_favorite.db', '${cluster.workspace.path}/old-f.db');
      z.close();
      final oldBytes = File(oldZipPath).readAsBytesSync();

      // Part A: Damaged backup on server must not touch A's progress.
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      server.files['/$nowSec.picadata'] =
          corruptZipEntryPayload(oldBytes, 'history.db');
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isFalse);
      });
      expect(
        (cluster.deviceA.readHistoryRow('book-good')?['ep'],
            cluster.deviceA.readHistoryRow('book-good')?['page']),
        (2, 15),
      );

      // Part B: Old-version client backup (/picadata) arrives.
      server.files
        ..clear()
        ..['/picadata'] = oldBytes;
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
      });

      // Newer progress & deletion on A must NOT be overwritten; genuinely new
      // legacy comic must still be merged!
      expect(
        (cluster.deviceA.readHistoryRow('book-good')?['ep'],
            cluster.deviceA.readHistoryRow('book-good')?['page']),
        (2, 15),
        reason: 'Old-version backup must not overwrite newer progress',
      );
      expect(cluster.deviceA.readHistoryEpisodes('book-good'),
          containsAll([1, 2]));
      expect(cluster.deviceA.readHistoryRow('from-legacy')?['page'], 6);
      expect(
        cluster.deviceA.hasFavoriteInDb('Shelf', 'fav-del'),
        isFalse,
        reason: 'Old-version backup must not resurrect deleted favorite',
      );
      expect(cluster.deviceA.hasFavoriteInDb('Shelf', 'fav-keep'), isTrue);
    });

    test(
        '6. merged series books resume at the right volume and page across devices',
        () async {
      final t0 = DateTime.utc(2026, 5, 3, 9, 0);
      final t1 = t0.add(const Duration(minutes: 10));
      final t2 = t0.add(const Duration(minutes: 25));

      seedSeriesLibrary(cluster.deviceA);
      seedSeriesLibrary(cluster.deviceB);

      // Both devices start synced on Vol 1, chapter 1, page 2.
      await cluster.on(cluster.deviceA, () async {
        appdata.settings[45] = server.config;
        await readTo('vol1', ep: 1, page: 2, readEpisode: {1}, at: t0);
        expect(await Webdav.uploadData(), isTrue);
      });
      await cluster.on(cluster.deviceB, () async {
        appdata.settings[45] = server.config;
        expect(await Webdav.downloadData(), isTrue);
      });

      // Device A reads across the merged series into Vol 1 ch 3 and Vol 2 page 6.
      await cluster.on(cluster.deviceA, () async {
        await readTo('vol1', ep: 3, page: 2, readEpisode: {1, 3}, at: t1);
        await readTo('vol2', ep: 1, page: 6, readEpisode: {1}, at: t1.add(const Duration(minutes: 2)));
        expect(await Webdav.uploadData(), isTrue);
      });

      // Device B pulls and opens the merged SeriesReadingData.
      late (int, int) resumeOnB;
      await cluster.on(cluster.deviceB, () async {
        expect(await Webdav.downloadData(), isTrue);
        final logic = DownloadPageLogic();
        await logic.load();
        final series = logic.comics.single;
        final readingData = SeriesReadingData(
          series.title,
          [for (final (_, ch) in series.chapters) ch],
        );
        resumeOnB = readingData.resume;

        // Device B continues into Vol 3 page 4 and uploads.
        await readTo('vol3', ep: 1, page: 4, readEpisode: {1}, at: t2);
        expect(await Webdav.uploadData(), isTrue);
      });

      // Chapters order in series: [1: vol1 ch1, 2: vol1 ch3, 3: vol2, 4: vol3].
      expect(resumeOnB, (3, 6),
          reason: 'Device B should resume the merged series at Vol 2, page 6');

      // Device A pulls and checks SeriesReadingData.resume -> Vol 3, page 4!
      late (int, int) resumeOnA;
      await cluster.on(cluster.deviceA, () async {
        expect(await Webdav.downloadData(), isTrue);
        final logic = DownloadPageLogic();
        await logic.load();
        final series = logic.comics.single;
        final readingData = SeriesReadingData(
          series.title,
          [for (final (_, ch) in series.chapters) ch],
        );
        resumeOnA = readingData.resume;
      });

      expect(resumeOnA, (4, 4),
          reason: 'Device A should resume the merged series at Vol 3, page 4');
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        expect(
          (slot.readHistoryRow('vol1')?['ep'],
              slot.readHistoryRow('vol1')?['page']),
          (3, 2),
          reason: '${slot.name}: vol1 progress must update from ch1 p2 to ch3 p2',
        );
        expect(slot.readHistoryEpisodes('vol1'), containsAll([1, 3]));
        expect(slot.readHistoryRow('vol2')?['page'], 6, reason: slot.name);
        expect(slot.readHistoryRow('vol3')?['page'], 4, reason: slot.name);
      }
    });
  });
}
