import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/app_page_route.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/download_page.dart' show ReadComic;
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show OpenMode, sqlite3;

import 'reader_test_harness.dart';
import 'sync_harness.dart' hide png, emptyZip;

const _kSourceKey = 'batch2together';

/// Cross-feature acceptance tests combining Batch 2 features:
/// 1) Smooth auto-scroll (`settings[91]`)
/// 2) Up-next / NextBookView after finishing (`settings[92]`, `history.finished`)
/// 3) Cross-device resume & sync (`read_clock`, `favorite_clock`, WebDAV)
void main() {
  final h = ReaderTestHarness();
  late ExtendedFakeWebdav server;
  late TwoDeviceCluster cluster;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
    HttpOverrides.global = null;
    SingleInstanceCookieJar('${h.root.path}/cookies.db');
    Directory('${h.root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {}
  });

  setUp(() async {
    HttpOverrides.global = null;
    server = ExtendedFakeWebdav();
    await server.start();
    cluster = await TwoDeviceCluster.create();
    Webdav.importer = null;
    Webdav.exporter = (version) => exportDataToFile(
          false,
          '${cluster.workspace.path}/sync-$version.picadata',
          version: version,
          merged: {...Webdav.state.seen, ...Webdav.state.own},
        );
    h.resetSettings();
    appdata.settings[91] = '120';
    appdata.settings[92] = '1';
  });

  tearDown(() async {
    ComicSource.sources.removeWhere((s) => s.key == _kSourceKey);
    while (StateController.findOrNull<ComicReadingPageLogic>() != null) {
      StateController.find<ComicReadingPageLogic>()
        ..close()
        ..dispose();
    }
    await cluster.dispose();
    await server.stop();
  });

  tearDownAll(() async {
    SingleInstanceCookieJar.instance?.dispose();
    await h.tearDownAll();
  });

  Future<T> onA<T>(Future<T> Function() run) =>
      HttpOverrides.runWithHttpOverrides(
        () => cluster.on(cluster.deviceA, () async {
          appdata.settings[45] = server.config;
          return run();
        }),
        _RealHttpOverrides(),
      );

  Future<T> onB<T>(Future<T> Function() run) =>
      HttpOverrides.runWithHttpOverrides(
        () => cluster.on(cluster.deviceB, () async {
          appdata.settings[45] = server.config;
          return run();
        }),
        _RealHttpOverrides(),
      );

  /// Runs [run] on device A inside `tester.runAsync` with real HTTP enabled,
  /// then clears in-memory `settings[45]` so fake-async widget pumps never kick
  /// off a background WebDAV upload that would trap `Webdav.exclusive`.
  Future<T> runOnA<T>(
      WidgetTester tester, Future<T> Function() run) async {
    final res = await tester.runAsync(() => onA(run));
    appdata.settings[45] = '';
    return res as T;
  }

  Future<T> runOnB<T>(
      WidgetTester tester, Future<T> Function() run) async {
    final res = await tester.runAsync(() => onB(run));
    appdata.settings[45] = '';
    return res as T;
  }

  Future<void> upload() async =>
      expect(await Webdav.uploadData(), isTrue, reason: '${Webdav.problem}');

  Future<void> download() async =>
      expect(await Webdav.downloadData(), isTrue, reason: '${Webdav.problem}');

  void registerSource({
    String? searchError,
    List<CustomComic> searchResults = const [],
    Future<Res<ComicInfoData>> Function(String id)? loadInfo,
  }) {
    ComicSource.sources.removeWhere((s) => s.key == _kSourceKey);
    ComicSource.sources.add(ComicSource.named(
      name: 'TogetherSource',
      key: _kSourceKey,
      filePath: '',
      searchPageData: SearchPageData.named(
        loadPage: (keyword, page, _) async {
          if (searchError != null) return Res.error(searchError);
          return Res(searchResults, subData: 1);
        },
      ),
      loadComicInfo: loadInfo ??
          (id) async => Res(ComicInfoData(
                'Book $id',
                '',
                '',
                '',
                {},
                null,
                null,
                null,
                0,
                null,
                _kSourceKey,
                id,
              )),
      loadComicPages: (id, ep) async => const Res.error('no connection'),
    ));
  }

  _TogetherReadingData makeComic(
    String id,
    List<int> lengths, {
    bool chapters = true,
    String? title,
    String author = '',
    bool createHistory = true,
    int initialEp = 0,
    int initialPage = 0,
    Set<int> initialRead = const {},
    bool? finished,
  }) {
    final data = _TogetherReadingData(
      id,
      lengths,
      chapters: chapters,
      comicTitle: title ?? 'Book $id',
      author: author,
    );
    if (createHistory) {
      final hist = History(
        HistoryType(_kSourceKey.hashCode),
        DateTime.now(),
        data.title,
        author,
        '',
        initialEp,
        initialPage,
        id,
        Set<int>.from(initialRead),
        null,
      )..finished = finished;
      HistoryManager().addHistory(hist);
    }
    return data;
  }

  void addFav(String folder, String id, {String? title, String author = ''}) {
    final favs = LocalFavoritesManager();
    if (!favs.folderNames.contains(folder)) favs.createFolder(folder);
    favs.addComic(
      folder,
      FavoriteItem(
        target: id,
        name: title ?? 'Book $id',
        coverPath: '',
        author: author,
        type: FavoriteType(_kSourceKey.hashCode),
        tags: const [],
      ),
    );
  }

  void downloadComic(
    String id, {
    int pages = 12,
    String? title,
    String author = '',
  }) {
    final manager = DownloadManager();
    final dir = Directory('${manager.path}/$id')..createSync(recursive: true);
    File('${dir.path}/cover.jpg').writeAsBytesSync(kTinyPngBytes);
    for (int i = 0; i < pages; i++) {
      File('${dir.path}/$i.png').writeAsBytesSync(kTinyPngBytes);
    }
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
      '$_kSourceKey-$id',
      title ?? 'Book $id',
      author,
      1,
      id,
      1,
      jsonEncode({
        'comicSize': 1.0,
        'downloadedEps': [0],
        'chapters': null,
        'id': '$_kSourceKey-$id',
        'name': title ?? 'Book $id',
        'subTitle': author,
        'tags': <String>[],
        'sourceKey': _kSourceKey,
        'sourceName': 'TogetherSource',
        'cover': '',
        'comicId': id,
      }),
    ]);
    db.dispose();
    manager.libraryChanged();
  }

  Future<bool> syncDownloadLive(WidgetTester tester) async {
    final res = await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(
          () async {
            appdata.settings[45] = server.config;
            return Webdav.downloadData();
          },
          _RealHttpOverrides(),
        ));
    appdata.settings[45] = '';
    return res ?? false;
  }

  Future<void> pumpRun(WidgetTester tester, int ms, {int step = 50}) async {
    for (int i = 0; i < ms; i += step) {
      await tester.pump(Duration(milliseconds: step));
    }
  }

  Future<void> startAutoScroll(WidgetTester tester) async {
    await h.openToolbar(tester);
    await tester.tap(find.byTooltip('自动滚动'));
    await tester.pump();
    expect(h.logic().autoScrolling, isTrue);
    expect(h.logic().tools, isFalse);
  }

  Future<void> scrollAutoToRest(WidgetTester tester, {int maxSeconds = 40}) async {
    for (int i = 0; i < maxSeconds; i++) {
      final before = h.logic().scrollController.offset;
      await pumpRun(tester, 1000, step: 50);
      tester.takeException();
      if (!h.logic().autoScrolling) return;
      if ((h.logic().scrollController.offset - before).abs() < 0.5) return;
    }
  }

  Map<String, Object?>? readLiveHistoryRow(String target) {
    final db = sqlite3.open('${App.dataPath}/history.db',
        mode: OpenMode.readOnly);
    try {
      final rows = db.select('SELECT * FROM history WHERE target = ?', [target]);
      if (rows.isEmpty) return null;
      final row = rows.first;
      return {for (final k in row.keys) k: row[k]};
    } finally {
      db.dispose();
    }
  }

  // =========================================================================
  // 1. Settings indices, defaults, and old-backup import compatibility
  // =========================================================================
  group('1. settings slots and old backup import', () {
    test('batch 2 settings occupy distinct indices with expected defaults', () {
      final fresh = Appdata();
      expect(fresh.settings.length, 93);
      expect(fresh.settings[45], ''); // webdav config
      expect(fresh.settings[46], '0'); // webdav version
      expect(fresh.settings[90], '1'); // batch 1: auto next chapter
      expect(fresh.settings[91], '120'); // batch 2: auto-scroll speed
      expect(fresh.settings[92], '1'); // batch 2: show next book page
    });

    test('importing old backup without [91]/[92] keeps local values and new backup restores both',
        skip: zipMissing, () async {
      late String oldBackupPath;
      late String newBackupPath;

      await onA(() async {
        appdata.settings[90] = '0';
        appdata.settings[91] = '300';
        appdata.settings[92] = '0';
        await appdata.writeData(false);

        final rawNew = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/item1-new.picadata',
              version: 200,
            ));
        newBackupPath = rawNew;

        // Build an old backup whose settings array stops at [90] (length 91).
        final oldBytes = await repackZip(
          cluster.workspace,
          File(rawNew).readAsBytesSync(),
          (dir) {
            final appdataFile = File('${dir.path}/appdata');
            final map =
                jsonDecode(appdataFile.readAsStringSync()) as Map<String, dynamic>;
            final list = List<String>.from(map['settings'] as List);
            map['settings'] = list.sublist(0, 91);
            map['settings'][46] = '100';
            appdataFile.writeAsStringSync(jsonEncode(map));
          },
        );
        oldBackupPath = '${cluster.workspace.path}/item1-old.picadata';
        File(oldBackupPath).writeAsBytesSync(oldBytes);
      });

      await onB(() async {
        // Fresh defaults before old backup import.
        expect(appdata.settings[91], '120');
        expect(appdata.settings[92], '1');

        await Webdav.exclusive(() => importBackup(oldBackupPath, manual: true));
        // Batch 1 setting [90] is imported, while [91] & [92] retain defaults.
        expect(appdata.settings[90], '0');
        expect(appdata.settings[91], '120');
        expect(appdata.settings[92], '1');
        expect(autoScrollSpeed, 120);
        expect(showNextBookPage, isTrue);

        // Customize [91] & [92], then import old backup again: still not clobbered.
        appdata.settings[91] = '260';
        appdata.settings[92] = '0';
        await appdata.writeData(false);
        await Webdav.exclusive(() => importBackup(oldBackupPath, manual: true));
        expect(appdata.settings[91], '260');
        expect(appdata.settings[92], '0');

        // Importing a new backup restores [91] and [92] independently.
        await Webdav.exclusive(() => importBackup(newBackupPath, manual: true));
        expect(appdata.settings[91], '300');
        expect(appdata.settings[92], '0');
        expect(autoScrollSpeed, 300);
        expect(showNextBookPage, isFalse);
      });
    });
  });

  // =========================================================================
  // 2. Auto-scroll to last chapter end -> NextBookView -> sync to device B
  // =========================================================================
  group('2. auto-scroll end, NextBookView, and cross-device finished sync',
      skip: zipMissing, () {
    testWidgets(
        'baseline: auto-scroll finishes last chapter, opens NextBookView, and syncs finished state and position to device B',
        (tester) async {
      registerSource();

      // Seed device B with an older unfinished position on the same comic.
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        addFav('Shelf', 'b2_done', title: 'Book Done');
        addFav('Shelf', 'b2_other', title: 'Book Other');
        final hOld = History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now().subtract(const Duration(minutes: 10)),
          'Book Done',
          '',
          '',
          1,
          1,
          'b2_done',
          {1},
          2,
        )..finished = false;
        await HistoryManager().addHistory(hOld);
        await HistoryManager().saveReadHistory(
          hOld,
          false,
          DateTime.now().subtract(const Duration(minutes: 10)),
        );
      });

      // Device A opens the comic in continuous mode and auto-scrolls to end.
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        addFav('Shelf', 'b2_done', title: 'Book Done');
        addFav('Shelf', 'b2_other', title: 'Book Other');
      });

      final comicA = makeComic('b2_done', [2, 2], title: 'Book Done');
      await h.open(tester, comicA);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);

      // Auto-scroll stopped at end; wait dwell timer (3-8s) for NextBookView.
      expect(h.logic().autoScrolling, isFalse);
      expect(h.logic().hasSeenEnd, isTrue);
      await pumpRun(tester, 4500, step: 100);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('接着看'), findsOneWidget);

      // Local DB on device A already records finished and end position (0, 0).
      final rowA = readLiveHistoryRow('b2_done')!;
      expect((rowA['ep'], rowA['page'], rowA['max_page'], rowA['finished']),
          (0, 0, 2, 1));
      expect(HistoryManager().findSync('b2_done')!.readEpisode, {1, 2});

      await h.close(tester);

      // Upload from A and sync onto B.
      await runOnA(tester, upload);
      await runOnB(tester, download);
      registerSource();

      // Device B DB matches finished=1, position (0, 0), readEpisode={1,2}.
      final rowB = cluster.deviceB.readHistoryRow('b2_done')!;
      expect((rowB['ep'], rowB['page'], rowB['max_page'], rowB['finished']),
          (0, 0, 2, 1));
      expect(cluster.deviceB.readHistoryEpisodes('b2_done'), {1, 2});

      // On device B, NextBookView for another book in Shelf displays "看过".
      final otherB = makeComic('b2_other', [1], title: 'Book Other');
      await h.open(tester, otherB);
      await h.scroll(tester, 400);
      await h.settle(tester);
      // Scroll past end to open NextBookView on device B.
      h.logic().jumpToNextPage();
      await pumpRun(tester, 600, step: 50);
      await h.waitForAsyncIo(tester);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('Book Done'), findsOneWidget);
      expect(find.textContaining('看过'), findsWidgets);
      await h.close(tester);
    });

    testWidgets(
        '4 pages online and 6 downloaded since: neither device goes back to the start or shows 看过',
        (tester) async {
      registerSource();
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[92] = '1';
        addFav('Shelf', 'b2_longer', title: 'Book Longer');
        addFav('Shelf', 'b2_other', title: 'Book Other');
      });
      await runOnA(tester, () async {
        appdata.settings[9] = '1';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        addFav('Shelf', 'b2_longer', title: 'Book Longer');
        addFav('Shelf', 'b2_other', title: 'Book Other');
      });

      makeComic('b2_longer', [4], chapters: false, title: 'Book Longer');
      final comic = _DownloadedLaterData('b2_longer', [4],
          chapters: false, comicTitle: 'Book Longer');
      await h.open(tester, comic);
      expect(h.logic().length, 4);
      downloadComic('b2_longer', pages: 6, title: 'Book Longer');
      h.logic().jumpToPage(4);
      await h.settle(tester);
      expect(h.logic().seen, (order: 1, page: 4, length: 4, isLast: true));
      expect(h.logic().hasSeenEnd, isFalse);
      await h.close(tester);

      await runOnA(tester, upload);
      await runOnB(tester, download);
      registerSource();
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('b2_longer')!;
        expect((row['ep'], row['page'], row['finished']), (1, 4, 0),
            reason: slot.name);
      }

      // The list on the other device.
      final other = makeComic('b2_other', [1], title: 'Book Other');
      await h.open(tester, other);
      await h.scroll(tester, 400);
      await h.settle(tester);
      h.logic().jumpToNextPage();
      await pumpRun(tester, 600, step: 50);
      await h.waitForAsyncIo(tester);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('Book Longer'), findsOneWidget);
      expect(find.textContaining('看到第4页'), findsWidgets);
      expect(find.textContaining('看过'), findsNothing);
      await h.close(tester);
    });

    testWidgets(
        'broken or held last page stops auto-scroll and neither device marks finished',
        (tester) async {
      registerSource();

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      // 2a: Broken last page.
      FakeImage.broken.add('b2_broken/2/2');
      final brokenComic = makeComic('b2_broken', [2, 2], title: 'Broken End');
      await h.open(tester, brokenComic);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      expect(h.logic().hasSeenEnd, isFalse);
      expect(h.logic().isAtNextBook, isFalse);
      expect(find.text('重试'), findsOneWidget);
      await h.close(tester, allowImageError: true);

      // 2b: Held (unloaded) last page.
      FakeImage.hold('b2_held/2/2');
      final heldComic = makeComic('b2_held', [2, 2], title: 'Held End');
      await h.open(tester, heldComic);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      expect(h.logic().hasSeenEnd, isFalse);
      expect(h.logic().isAtNextBook, isFalse);
      expect(find.text('等待加载'), findsOneWidget);
      await h.close(tester);
      FakeImage.releaseAll();

      // Upload from A and sync to B.
      await runOnA(tester, upload);
      await runOnB(tester, download);

      for (final id in ['b2_broken', 'b2_held']) {
        final rowA = cluster.deviceA.readHistoryRow(id)!;
        final rowB = cluster.deviceB.readHistoryRow(id)!;
        expect((rowA['ep'], rowA['page']), (rowB['ep'], rowB['page']),
            reason: 'both devices should agree on last shown page for $id');
        expect((rowA['ep'], rowA['page']), isNot((0, 0)),
            reason: '$id must not wrap position to (0, 0)');
        for (final slot in [cluster.deviceA, cluster.deviceB]) {
          final row = slot.readHistoryRow(id)!;
          expect(row['finished'], isNot(1),
              reason: '${slot.name} must not mark $id finished');
        }
        expect(HistoryManager().findSync(id)!.isFinished(2), isFalse,
            reason: 'device B isFinished(2) must be false for $id');
      }
    });

    testWidgets(
        'baseline: tall last page stopped before bottom is not marked finished on fresh device B',
        (tester) async {
      registerSource();
      await h.usePicture(tester, 10, 40); // 500x2000px per page in 500x900 view

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      final comic = makeComic('b2_tall_fresh', [1, 1], title: 'Tall Fresh');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      // Scroll into chapter 2 page 1 top half (~2300px), well before bottom (~4000px).
      await pumpRun(tester, 6000, step: 50);
      h.logic().stopAutoReading();
      await h.settle(tester);

      expect(h.logic().order, 2);
      expect(h.logic().index, 1);
      expect(h.logic().scrollController.position.extentAfter, greaterThan(200));
      expect(h.logic().hasSeenEnd, isFalse);
      expect(h.logic().isAtNextBook, isFalse);
      await h.close(tester);

      await runOnA(tester, upload);
      await runOnB(tester, download);

      // Fresh device B inserts the row with finished=0, so isFinished(2)==false.
      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('b2_tall_fresh')!;
        expect(row['finished'], 0, reason: '${slot.name} row=$row');
      }
      expect(HistoryManager().findSync('b2_tall_fresh')!.isFinished(2), isFalse);
    });

    testWidgets(
        'bug: tall last page stopped before bottom must not become finished on device B when B already has a null-finished history row',
        (tester) async {
      registerSource();
      await h.usePicture(tester, 10, 40); // 500x2000px per page in 500x900 view

      // Device B opened the comic details page earlier (History.createIfNull
      // creates a row with finished = NULL).
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await HistoryManager().addHistory(History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now().subtract(const Duration(minutes: 5)),
          'Tall Preexisting',
          '',
          '',
          0,
          0,
          'b2_tall_null',
          {},
          null,
        ));
      });

      // Device A reads with auto-scroll and stops halfway through tall last page.
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      final comic =
          makeComic('b2_tall_null', [1, 1], title: 'Tall Preexisting');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      await pumpRun(tester, 6000, step: 50);
      h.logic().stopAutoReading();
      await h.settle(tester);

      expect(h.logic().order, 2);
      expect(h.logic().index, 1);
      expect(h.logic().scrollController.position.extentAfter, greaterThan(200));
      expect(h.logic().hasSeenEnd, isFalse);
      await h.close(tester);

      // Device A recorded ep=2, page=1, max_page=1, finished=0 (NOT finished).
      final rowA = readLiveHistoryRow('b2_tall_null')!;
      expect((rowA['ep'], rowA['page'], rowA['max_page'], rowA['finished']),
          (2, 1, 1, 0));

      await runOnA(tester, upload);
      await runOnB(tester, download);

      // Rule 1: device B must also know it is NOT finished, not leave
      // finished=NULL and infer true from ep==2 && page>=maxPage.
      final histB = HistoryManager().findSync('b2_tall_null')!;
      expect(histB.isFinished(2), isFalse,
          reason: 'device B must not treat an unfinished tall last page as 看过');
      expect(histB.finished, isFalse,
          reason: 'mergeBackup must propagate finished=0 onto a null-finished row');
    });
  });

  // =========================================================================
  // 3. Open next book from NextBookView: resume at synced page 8, keep prev
  //    finished, and protect the newly opened book (not prev) on incoming sync
  // =========================================================================
  group('3. open next book from NextBookView with cross-device sync',
      skip: zipMissing, () {
    testWidgets(
        'opens next book at page 8 from device B, keeps previous finished, and sync protects current book only',
        (tester) async {
      registerSource();

      // 1) Device B reads book B to page 8 and uploads backup v1.
      late List<int> laterBackupB;
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);

        final histB = History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now(),
          'Book B',
          '',
          '',
          1,
          8,
          'b3_bookB',
          {1},
          12,
        )..finished = false;
        await HistoryManager().addHistory(histB);
        await HistoryManager().saveReadHistory(histB, false);
        await upload();

        // Pre-build a later backup from device B (10 min ahead) WITHOUT auto-uploading it.
        appdata.settings[45] = '';
        final futureTime = DateTime.now().add(const Duration(minutes: 10));
        histB.page = 11;
        await HistoryManager().saveReadHistory(histB, false, futureTime);
        final histAOnB = History(
          HistoryType(_kSourceKey.hashCode),
          futureTime,
          'Book A',
          '',
          '',
          1,
          2,
          'b3_bookA',
          {1},
          2,
        )..finished = false;
        await HistoryManager().addHistory(histAOnB);
        await HistoryManager().saveReadHistory(histAOnB, false, futureTime);

        final laterPath = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b3-later.picadata',
              version: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600,
            ));
        laterBackupB = File(laterPath).readAsBytesSync();
      });

      // 2) Device A downloads backup v1 -> learns book B is at page 8.
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        await download();
        addFav('Shelf', 'b3_bookA', title: 'Book A');
        addFav('Shelf', 'b3_bookB', title: 'Book B');
        downloadComic('b3_bookB', pages: 12, title: 'Book B');
      });
      registerSource();

      expect(HistoryManager().findSync('b3_bookB')!.page, 8);

      // 3) Device A reads book A to end with auto-scroll -> NextBookView opens.
      final bookA = makeComic('b3_bookA', [2, 2], title: 'Book A');
      await h.open(tester, bookA);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('Book B'), findsOneWidget);
      expect(find.textContaining('看到第8页'), findsWidgets);

      // 4) Tap primary button "看下一本" to open book B from NextBookView.
      await tester.tap(find.text('看下一本'));
      await h.waitUntil(
        tester,
        () =>
            StateController.findOrNull<ComicReadingPageLogic>()?.data.id ==
                'b3_bookB' &&
            h.logic().seen != null,
        timeout: const Duration(seconds: 15),
      );
      await h.settle(tester);

      expect(h.logic().data.id, 'b3_bookB');
      expect(h.logic().index, 8, reason: 'next book must resume at page 8');
      expect(h.logic().seen!.page, 8);

      // Previous book A remains finished at (0, 0).
      final rowABefore = readLiveHistoryRow('b3_bookA')!;
      expect((rowABefore['ep'], rowABefore['page'], rowABefore['finished']),
          (0, 0, 1));

      // 5) While book B is live on screen, device B publishes its newer backup
      //    and device A pulls sync live.
      final laterVer = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600;
      server.files['/$laterVer.picadata'] = laterBackupB;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();
      await h.settle(tester);

      // Book B (currently reading) MUST be protected at page 8, not 11.
      final rowBAfter = readLiveHistoryRow('b3_bookB')!;
      expect(rowBAfter['page'], 8,
          reason: 'currently open book B must stay protected at page 8');
      expect(h.logic().index, 8);

      // Previous book A is NO LONGER open, so device B's newer position (1, 2)
      // merges in while keeping finished=1.
      final rowAAfter = readLiveHistoryRow('b3_bookA')!;
      expect((rowAAfter['ep'], rowAAfter['page']), (1, 2),
          reason: 'previous book A should no longer be protected as reading');
      expect(rowAAfter['finished'], 1,
          reason: 'previous book A must remain finished');

      await h.close(tester);
    });
  });

  // =========================================================================
  // 4. Incoming sync while stopped on NextBookView or while auto-scrolling
  // =========================================================================
  group('4. sync during NextBookView and active auto-scroll',
      skip: zipMissing, () {
    testWidgets(
        'baseline: sync while stopped on NextBookView keeps finished and screen intact, then accepts newer progress after exit',
        (tester) async {
      registerSource();

      late List<int> duringBackupB;
      late List<int> afterExitBackupB;
      final baseVer = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        appdata.settings[45] = '';

        // Backup 1 (arrives while A is on NextBookView): B has unfinished (1, 2)
        // at +5 min.
        final t1 = DateTime.now().add(const Duration(minutes: 5));
        final hist = History(
          HistoryType(_kSourceKey.hashCode),
          t1,
          'Sync NextBook',
          '',
          '',
          1,
          2,
          'b4_next',
          {1},
          2,
        )..finished = false;
        await HistoryManager().addHistory(hist);
        await HistoryManager().saveReadHistory(hist, false, t1);
        final p1 = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b4-next-during.picadata',
              version: baseVer + 300,
            ));
        duringBackupB = File(p1).readAsBytesSync();

        // Backup 2 (arrives after A exits reader): B has newer position (2, 1)
        // at +15 min.
        final t2 = DateTime.now().add(const Duration(minutes: 15));
        hist
          ..ep = 2
          ..page = 1
          ..readEpisode = {1, 2};
        await HistoryManager().saveReadHistory(hist, false, t2);
        final p2 = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b4-next-after.picadata',
              version: baseVer + 900,
            ));
        afterExitBackupB = File(p2).readAsBytesSync();
      });

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      final comic = makeComic('b4_next', [2, 2], title: 'Sync NextBook');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('接着看'), findsOneWidget);

      // Pull device B's unfinished backup while stopped on NextBookView.
      server.files['/${baseVer + 300}.picadata'] = duringBackupB;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();
      await h.settle(tester);

      expect(tester.takeException(), isNull);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('接着看'), findsOneWidget);
      final rowDuring = readLiveHistoryRow('b4_next')!;
      expect(rowDuring['finished'], 1,
          reason: 'sync must not revert finished back to unfinished');
      expect((rowDuring['ep'], rowDuring['page']), (0, 0),
          reason: 'position on NextBookView must stay protected');

      // Exit reader, then pull device B's even newer backup.
      await h.close(tester);
      server.files['/${baseVer + 900}.picadata'] = afterExitBackupB;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();

      final rowAfter = readLiveHistoryRow('b4_next')!;
      expect((rowAfter['ep'], rowAfter['page']), (2, 1),
          reason: 'after exiting reader, newer progress from device B must merge');
      expect(rowAfter['finished'], 1,
          reason: 'finished flag must remain 1 even after newer reread position');
    });

    testWidgets(
        'baseline: sync during active auto-scroll (same settings) keeps screen and scroll intact, then accepts newer progress after exit',
        (tester) async {
      registerSource();

      late List<int> duringBackupB;
      late List<int> afterExitBackupB;
      final baseVer = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '200';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        appdata.settings[45] = '';

        final t1 = DateTime.now().add(const Duration(minutes: 5));
        final hist = History(
          HistoryType(_kSourceKey.hashCode),
          t1,
          'Sync Scrolling',
          '',
          '',
          2,
          3,
          'b4_scroll',
          {1, 2},
          4,
        )..finished = false;
        await HistoryManager().addHistory(hist);
        await HistoryManager().saveReadHistory(hist, false, t1);
        final p1 = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b4-scroll-during.picadata',
              version: baseVer + 300,
            ));
        duringBackupB = File(p1).readAsBytesSync();

        final t2 = DateTime.now().add(const Duration(minutes: 15));
        hist.page = 4;
        await HistoryManager().saveReadHistory(hist, false, t2);
        final p2 = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b4-scroll-after.picadata',
              version: baseVer + 900,
            ));
        afterExitBackupB = File(p2).readAsBytesSync();
      });

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '200';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      final comic = makeComic('b4_scroll', [4, 4], title: 'Sync Scrolling');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      // Scroll partway into chapter 1 (around page 2).
      await pumpRun(tester, 4000, step: 50);
      final posBefore = h.position();
      final offsetBefore = h.logic().scrollController.offset;
      expect(posBefore.$1, 1);
      expect(h.logic().autoScrolling, isTrue);

      // Pull device B's backup while auto-scroll is actively running.
      server.files['/${baseVer + 300}.picadata'] = duringBackupB;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();

      // Must not jump to chapter 2 page 3, must not replace screen or throw.
      expect(tester.takeException(), isNull);
      expect(h.logic().autoScrolling, isTrue);
      expect(h.logic().order, 1);
      expect(h.logic().scrollController.offset, closeTo(offsetBefore, 5));
      expect(readLiveHistoryRow('b4_scroll')!['ep'], 1,
          reason: 'currently reading comic must stay protected in DB');

      // Auto-scroll continues smoothly after sync.
      await pumpRun(tester, 1000, step: 50);
      expect(h.logic().scrollController.offset, greaterThan(offsetBefore + 100));

      await h.close(tester);

      // After exiting reader, newer progress from device B can merge in.
      server.files['/${baseVer + 900}.picadata'] = afterExitBackupB;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();
      final rowAfter = readLiveHistoryRow('b4_scroll')!;
      expect((rowAfter['ep'], rowAfter['page']), (2, 4));
    });

    testWidgets(
        'bug: sync from a device using a different reading mode must not hijack active auto-scroll or replace the continuous screen',
        (tester) async {
      registerSource();
      final baseVer = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      late List<int> pagedDeviceBackup;

      // Device B uses default left-to-right mode ('1') and has a newer version.
      await runOnB(tester, () async {
        appdata.settings[9] = '1'; // left-to-right (default)
        appdata.settings[92] = '0';
        await appdata.writeData(false);
        appdata.settings[45] = '';

        final t1 = DateTime.now().add(const Duration(minutes: 5));
        final hist = History(
          HistoryType(_kSourceKey.hashCode),
          t1,
          'Other Comic',
          '',
          '',
          1,
          3,
          'b4_other',
          {1},
          10,
        )..finished = false;
        await HistoryManager().addHistory(hist);
        await HistoryManager().saveReadHistory(hist, false, t1);
        final p = await Webdav.exclusive(() => exportDataToFile(
              false,
              '${cluster.workspace.path}/b4-diff-mode.picadata',
              version: baseVer + 300,
            ));
        pagedDeviceBackup = File(p).readAsBytesSync();
      });

      // Device A uses continuous mode ('4') and is actively auto-scrolling.
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        appdata.settings[46] = baseVer.toString();
        await appdata.writeData(false);
      });

      final comic = makeComic('b4_hijack', [3, 3], title: 'Hijack Check');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      await pumpRun(tester, 2000, step: 50);
      expect(h.logic().autoScrolling, isTrue);
      expect(h.logic().readingMethod, ReadingMethod.topToBottomContinuously);

      // Sync arrives from device B while auto-scrolling is running.
      server.files['/${baseVer + 300}.picadata'] = pagedDeviceBackup;
      expect(await syncDownloadLive(tester), isTrue,
          reason: '${Webdav.problem}');
      registerSource();

      // Advance auto-scroll to the end of the comic.
      await scrollAutoToRest(tester, maxSeconds: 15);
      await pumpRun(tester, 500, step: 50);

      // The active continuous reading session must not be switched mid-session
      // into left-to-right mode (which breaks isFinished/visibleImages and
      // replaces the continuous view / kills AutoScrollBar on rebuild).
      expect(h.logic().readingMethod, ReadingMethod.topToBottomContinuously,
          reason:
              'incoming sync must not mutate readingMethod under an active reader');
      expect(h.logic().autoScrolling, isFalse,
          reason:
              'auto-scroll must still recognize end of comic and stop cleanly');
      expect(h.logic().hasSeenEnd, isTrue,
          reason: 'scrolling to bottom must still record hasSeenEnd');

      await h.close(tester);
    });
  });

  // =========================================================================
  // 5. NextBookView list respects synced favorite deletions & finished state
  // =========================================================================
  group('5. NextBookView reflects synced deletions and finished books',
      skip: zipMissing, () {
    testWidgets(
        'deleted favorite on device B is excluded from NextBookView folder recommendations on device A',
        (tester) async {
      registerSource();

      // Both devices initially have Shelf = [b5_cur, b5_deleted, b5_kept].
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        addFav('Shelf', 'b5_cur', title: 'Book Current');
        addFav('Shelf', 'b5_deleted', title: 'Book Deleted On B');
        addFav('Shelf', 'b5_kept', title: 'Book Kept');
        await upload();
      });

      // Device B pulls, deletes b5_deleted from Shelf, and uploads.
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        await download();
        LocalFavoritesManager().deleteComicWithTarget(
          'Shelf',
          'b5_deleted',
          FavoriteType(_kSourceKey.hashCode),
        );
        await upload();
      });

      // Device A pulls deletion, finishes b5_cur, and opens NextBookView.
      await runOnA(tester, () async {
        await download();
      });
      registerSource();

      final cur = makeComic('b5_cur', [2], title: 'Book Current');
      await h.open(tester, cur);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('Book Deleted On B'), findsNothing,
          reason: 'favorite deleted on device B must not appear in NextBookView');
      expect(find.text('Book Kept'), findsOneWidget);
      await h.close(tester);
    });

    testWidgets(
        'book finished on device B is marked read and not recommended as unread in folder or earlier series',
        (tester) async {
      registerSource();

      // Device B finishes b5_fav_done (in Shelf right after b5_cur2) and
      // b5_s1 (Volume 1 of a series, before Volume 2).
      await runOnB(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);

        final favDone = History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now(),
          'Fav Already Done',
          '',
          '',
          0,
          0,
          'b5_fav_done',
          {1, 2},
          4,
        )..finished = true;
        await HistoryManager().addHistory(favDone);
        await HistoryManager().saveReadHistory(favDone, false);

        final vol1Done = History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now(),
          'Chronicle 第1卷',
          '',
          '',
          0,
          0,
          'b5_s1',
          {1},
          4,
        )..finished = true;
        await HistoryManager().addHistory(vol1Done);
        await HistoryManager().saveReadHistory(vol1Done, false);
        await upload();
      });

      // Device A has Shelf = [b5_cur2, b5_fav_done, b5_fav_unread] and
      // downloaded series volumes 1, 2, 3.
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        await download();
        addFav('Shelf', 'b5_cur2', title: 'Shelf Start');
        addFav('Shelf', 'b5_fav_done', title: 'Fav Already Done');
        addFav('Shelf', 'b5_fav_unread', title: 'Fav Unread Next');
        addFav('SeriesBox', 'b5_s1', title: 'Chronicle 第1卷');
        addFav('SeriesBox', 'b5_s2', title: 'Chronicle 第2卷');
        addFav('SeriesBox', 'b5_s3', title: 'Chronicle 第3卷');
      });
      registerSource();

      // 5a) Folder order: b5_fav_unread must come BEFORE b5_fav_done, and
      //     b5_fav_done must show "看过".
      final cur2 = makeComic('b5_cur2', [2], title: 'Shelf Start');
      await h.open(tester, cur2);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      final folderBooks = h.logic().nextBook.books;
      expect(folderBooks.first.title, 'Fav Unread Next',
          reason: 'unread favorite must outrank comic already finished on B');
      final doneBook =
          folderBooks.firstWhere((b) => b.title == 'Fav Already Done');
      expect(doneBook.isRead, isTrue);
      expect(doneBook.progress, '看过');
      await h.close(tester);

      // 5b) Series order: finishing Vol 2 recommends Vol 3, and Vol 1 (already
      //     finished on B) must NOT be included as an unread earlier volume
      //     with reason == NextBookReason.series.
      final vol2 = makeComic('b5_s2', [2], title: 'Chronicle 第2卷');
      await h.open(tester, vol2);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      final seriesRecs = h.logic()
          .nextBook
          .books
          .where((b) => b.reason == NextBookReason.series)
          .toList();
      expect(seriesRecs.map((b) => b.title), ['Chronicle 第3卷'],
          reason:
              'earlier Vol 1 already finished on device B must not be recommended as unread series volume');
      await h.close(tester);
    });
  });

  // =========================================================================
  // 6. Reread from the beginning after finishing, stopping halfway via
  //    auto-scroll: both devices converge on new position and keep finished=1
  // =========================================================================
  group('6. reread after finish with auto-scroll and sync',
      skip: zipMissing, () {
    testWidgets(
        'multi-chapter comic reread halfway via auto-scroll syncs new position and preserves finished and readEpisode on both devices',
        (tester) async {
      registerSource();

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      // First read: auto-scroll to end -> finished=1, (0, 0), read={1, 2}.
      final comic1 = makeComic('b6_multi', [3, 3], title: 'Reread Multi');
      await h.open(tester, comic1);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      expect(h.logic().hasSeenEnd, isTrue);
      await h.close(tester);

      await runOnA(tester, upload);
      await runOnB(tester, download);
      registerSource();
      expect(cluster.deviceB.readHistoryRow('b6_multi')!['finished'], 1);

      // Reopen on device A from chapter 1 page 1, auto-scroll halfway into ch1.
      await runOnA(tester, () async {});
      final comic2 = _TogetherReadingData('b6_multi', [3, 3],
          comicTitle: 'Reread Multi');
      await h.open(tester, comic2, ep: 1, page: 1);
      await startAutoScroll(tester);
      // 700px per page; ~1000ms at 400px/s -> 400px, ~2000ms -> 800px (page 2).
      await pumpRun(tester, 2200, step: 50);
      h.logic().stopAutoReading();
      await h.settle(tester);

      final rereadPos = h.position();
      expect(rereadPos.$1, 1);
      expect(rereadPos.$2, greaterThan(1));
      await h.close(tester);

      // Upload reread position from A and pull on B.
      await runOnA(tester, upload);
      await runOnB(tester, download);

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('b6_multi')!;
        expect((row['ep'], row['page']), (rereadPos.$1, rereadPos.$2),
            reason: '${slot.name} must record reread position $rereadPos');
        expect(row['finished'], 1,
            reason: '${slot.name} must keep finished=1 when rereading');
        expect(slot.readHistoryEpisodes('b6_multi'), {1, 2},
            reason: '${slot.name} must keep all read chapters {1, 2}');
      }
    });

    testWidgets(
        'no-chapter comic reread halfway on device B overrides end page on device A while keeping finished=1',
        (tester) async {
      registerSource();

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });

      final noEpA = makeComic('b6_noep', [6],
          chapters: false, title: 'Reread NoEp');
      await h.open(tester, noEpA);
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      expect(h.logic().hasSeenEnd, isTrue);
      await h.close(tester);

      await runOnA(tester, upload);
      await runOnB(tester, download);
      registerSource();
      expect((cluster.deviceB.readHistoryRow('b6_noep')!['page'],
          cluster.deviceB.readHistoryRow('b6_noep')!['finished']), (6, 1));

      // Device B reopens from page 1 and auto-scrolls to page 3 (earlier than 6).
      final noEpB = _TogetherReadingData('b6_noep', [6],
          chapters: false, comicTitle: 'Reread NoEp');
      await h.open(tester, noEpB, ep: 0, page: 1);
      await startAutoScroll(tester);
      await pumpRun(tester, 4000, step: 50); // ~1600px -> page 3
      h.logic().stopAutoReading();
      await h.settle(tester);

      final rereadPage = h.logic().index;
      expect(rereadPage, inInclusiveRange(2, 5));
      await h.close(tester);

      await runOnB(tester, upload);
      await runOnA(tester, download);

      for (final slot in [cluster.deviceA, cluster.deviceB]) {
        final row = slot.readHistoryRow('b6_noep')!;
        expect((row['ep'], row['page']), (1, rereadPage),
            reason: '${slot.name} should converge on newer reread page $rereadPage');
        expect(row['finished'], 1,
            reason: '${slot.name} must keep finished=1');
      }
    });
  });

  // =========================================================================
  // 7. Cross-operation interactions: volume keys, keyboard, NextBook button,
  //    rotation, backgrounding, back, and post-NextBook UI/chapter stability
  // =========================================================================
  group('7. operation intersections during auto-scroll and NextBookView', () {
    testWidgets(
        'volume keys and keyboard during auto-scroll work cleanly, and NextBookView hides stop bar & toolbar without flipping another chapter',
        (tester) async {
      await runOnA(tester, () async {
        appdata.settings[7] = '1'; // volume keys enabled
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        addFav('Shelf', 'b7_keys', title: 'Book Keys');
        addFav('Shelf', 'b7_next', title: 'Book Keys Next');
        downloadComic('b7_next', pages: 3, title: 'Book Keys Next');
      });
      registerSource();

      final comic = makeComic('b7_keys', [2, 2], title: 'Book Keys');
      await h.open(tester, comic);
      await startAutoScroll(tester);
      await pumpRun(tester, 500, step: 50);

      // Volume key down/up callbacks while auto-scroll is running.
      final beforeVol = h.logic().scrollController.offset;
      h.logic().jumpToNextPage();
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.logic().scrollController.offset, greaterThan(beforeVol + 300));
      expect(h.logic().autoScrolling, isTrue);

      h.logic().jumpToLastPage();
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.logic().autoScrolling, isTrue);

      // Keyboard arrow down & up while auto-scroll is running.
      final beforeKey = h.logic().scrollController.offset;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.logic().scrollController.offset, greaterThan(beforeKey + 300));
      expect(h.logic().autoScrolling, isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.logic().autoScrolling, isTrue);

      // Let auto-scroll reach the end and wait for NextBookView.
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('接着看'), findsOneWidget);
      // Stop button and toolbar must NOT remain visible on NextBookView.
      expect(h.logic().autoScrolling, isFalse);
      expect(find.byTooltip('停止自动滚动'), findsNothing);
      expect(h.logic().tools, isFalse);

      // Pressing down arrow / volume down again on NextBookView must NOT flip
      // another chapter or throw.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      h.logic().jumpToNextPage();
      await pumpRun(tester, 1000, step: 100);
      expect(tester.takeException(), isNull);
      expect(h.logic().order, 2);
      expect(h.logic().isAtNextBook, isTrue);

      // Tapping "看下一本" button replaces the reader cleanly.
      await tester.tap(find.text('看下一本'));
      await h.waitUntil(
        tester,
        () =>
            StateController.findOrNull<ComicReadingPageLogic>()?.data.id ==
                'b7_next' &&
            h.logic().seen != null,
        timeout: const Duration(seconds: 15),
      );
      await h.settle(tester);
      expect(h.logic().data.id, 'b7_next');
      expect(h.logic().autoScrolling, isFalse);
      expect(find.byTooltip('停止自动滚动'), findsNothing);
      expect(tester.takeException(), isNull);

      await h.close(tester);
    });

    testWidgets(
        'rotation, backgrounding, and back navigation during auto-scroll and dwell timer leave no errors or unexpected popups',
        (tester) async {
      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
      });
      registerSource();

      // 7a) Rotate mid-scroll -> keeps scrolling; rotate during dwell timer ->
      //     cancels NextBookView auto-open (using AppPageRoute like the real app).
      final c1 = makeComic('b7_rot', [2, 2], title: 'Rotate Test');
      await tester.binding.setSurfaceSize(const Size(500, 900));
      tester.view.physicalSize = const Size(500, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (context, child) => OverlayWidget(child!),
          home: const Scaffold(),
        ),
      );
      App.navigatorKey.currentState!.push(
        AppPageRoute(builder: (_) => ComicReadingPage(c1, 0, 0)),
      );
      await h.settle(tester);
      await startAutoScroll(tester);
      await pumpRun(tester, 800, step: 50);

      // Rotate to landscape mid-scroll.
      await tester.binding.setSurfaceSize(const Size(900, 500));
      tester.view.physicalSize = const Size(900, 500);
      await pumpRun(tester, 300, step: 50);
      expect(tester.takeException(), isNull);
      expect(h.logic().autoScrolling, isTrue,
          reason:
              'offset=${h.logic().scrollController.offset} max=${h.logic().scrollController.position.maxScrollExtent} order=${h.logic().order} index=${h.logic().index}');
      final afterRotOffset = h.logic().scrollController.offset;
      await pumpRun(tester, 600, step: 50);
      expect(h.logic().scrollController.offset, greaterThan(afterRotOffset));

      // Scroll to end -> stops and arms dwell timer -> rotate back to portrait
      // before timer fires -> NextBookView must NOT auto-open.
      await scrollAutoToRest(tester);
      expect(h.logic().autoScrolling, isFalse);
      expect(h.logic().hasSeenEnd, isTrue);
      await tester.binding.setSurfaceSize(const Size(500, 900));
      tester.view.physicalSize = const Size(500, 900);
      await pumpRun(tester, 9000, step: 100);
      expect(h.logic().isAtNextBook, isFalse,
          reason: 'screen rotation during dwell timer must cancel NextBook open');
      await h.close(tester);

      // 7b) Backgrounding mid-scroll stops immediately; backgrounding during
      //     dwell timer cancels NextBook auto-open.
      final c2 = makeComic('b7_bg', [2, 2], title: 'Background Test');
      await h.open(tester, c2);
      await startAutoScroll(tester);
      await pumpRun(tester, 600, step: 50);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(h.logic().autoScrolling, isFalse);
      final pausedOffset = h.logic().scrollController.offset;
      await pumpRun(tester, 1000, step: 50);
      expect(h.logic().scrollController.offset, pausedOffset);

      // Resume, scroll to end, then pause during dwell timer.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await pumpRun(tester, 9000, step: 100);
      expect(h.logic().isAtNextBook, isFalse,
          reason: 'backgrounding during dwell timer must cancel NextBook open');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await h.close(tester);

      // 7c) Back navigation while auto-scrolling exits cleanly with no errors.
      final c3 = makeComic('b7_back', [3, 3], title: 'Back Test');
      await h.open(tester, c3);
      await startAutoScroll(tester);
      await pumpRun(tester, 1500, step: 50);
      expect(h.logic().autoScrolling, isTrue);
      App.globalBack();
      await h.settle(tester);
      expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // 8. Offline: downloaded comic auto-scrolls to end, NextBookView only offers
  //    openable books while offline, and reconnecting syncs without data loss
  // =========================================================================
  group('8. offline downloaded auto-scroll, NextBookView, and reconnect sync',
      skip: zipMissing, () {
    testWidgets(
        'baseline: downloaded comic auto-scrolls to end offline, opens downloaded next book offline, and syncs all records after reconnecting',
        (tester) async {
      // Simulate full offline: source requests fail and WebDAV server is down.
      registerSource(
        searchError: 'no connection',
        loadInfo: (_) async => const Res.error('no connection'),
      );
      server.failure = 'offline';

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        addFav('Shelf', 'b8_dl_cur',
            title: 'Offline Book 1', author: 'OfflineAuthor');
        addFav('Shelf', 'b8_dl_next',
            title: 'Offline Book 2', author: 'OfflineAuthor');
        downloadComic('b8_dl_cur',
            pages: 3, title: 'Offline Book 1', author: 'OfflineAuthor');
        downloadComic('b8_dl_next',
            pages: 4, title: 'Offline Book 2', author: 'OfflineAuthor');
        await HistoryManager().addHistory(History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now(),
          'Offline Book 1',
          'OfflineAuthor',
          '',
          0,
          0,
          'b8_dl_cur',
          {},
          null,
        ));
      });
      registerSource(
        searchError: 'no connection',
        loadInfo: (_) async => const Res.error('no connection'),
      );

      final downloaded1 = (await tester.runAsync(
          () => DownloadManager().getComicOrNull('$_kSourceKey-b8_dl_cur')))!;
      await h.open(tester, downloaded1.readingData);
      await h.waitUntil(tester, () => h.logic().seen != null,
          timeout: const Duration(seconds: 15));

      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      expect(h.logic().autoScrolling, isFalse);
      expect(h.logic().hasSeenEnd, isTrue);

      // Wait dwell timer for NextBookView to open offline.
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);
      expect(h.logic().isAtNextBook, isTrue);
      expect(find.text('接着看'), findsOneWidget);
      expect(find.textContaining('加载失败'), findsOneWidget);
      expect(find.text('Offline Book 2'), findsOneWidget);

      // Tap "看下一本" to open the downloaded next book completely offline.
      await tester.tap(find.text('看下一本'));
      await h.waitUntil(
        tester,
        () =>
            StateController.findOrNull<ComicReadingPageLogic>()?.data.id ==
                'b8_dl_next' &&
            h.logic().seen != null,
        timeout: const Duration(seconds: 15),
      );
      await h.scroll(tester, 600);
      await h.settle(tester);
      final nextReadPage = h.logic().index;
      expect(nextReadPage, greaterThanOrEqualTo(2));
      await h.close(tester);

      // Offline upload fails gracefully, marks pending, keeps local DB intact.
      await runOnA(tester, () async {
        expect(await Webdav.uploadData(), isFalse);
        expect(Webdav.state.pending, isTrue);
      });
      expect(cluster.deviceA.readHistoryRow('b8_dl_cur')!['finished'], 1);
      expect(cluster.deviceA.readHistoryRow('b8_dl_next')!['page'], nextReadPage);

      // Come back online -> upload succeeds and device B syncs all records.
      server.failure = '';
      await runOnA(tester, () async {
        await upload();
        expect(Webdav.state.pending, isFalse);
      });
      await runOnB(tester, download);

      final row1B = cluster.deviceB.readHistoryRow('b8_dl_cur')!;
      expect((row1B['ep'], row1B['page'], row1B['finished']), (1, 3, 1));
      final row2B = cluster.deviceB.readHistoryRow('b8_dl_next')!;
      expect((row2B['ep'], row2B['page']), (1, nextReadPage));
    });

    testWidgets(
        'bug: offline NextBookView must only offer openable downloaded books and not fail by recommending an un-downloaded favorite first',
        (tester) async {
      registerSource(
        searchError: 'no connection',
        loadInfo: (_) async => const Res.error('no connection'),
      );
      server.failure = 'offline';

      await runOnA(tester, () async {
        appdata.settings[9] = '4';
        appdata.settings[91] = '400';
        appdata.settings[92] = '1';
        await appdata.writeData(false);
        // Folder order: current (downloaded) -> online-only (NOT downloaded) ->
        // next (downloaded).
        addFav('Shelf', 'b8_off_cur',
            title: 'Offline Current', author: 'OfflineAuthor');
        addFav('Shelf', 'b8_off_online',
            title: 'Online Only Favorite', author: 'OfflineAuthor');
        addFav('Shelf', 'b8_off_dl',
            title: 'Downloaded Next', author: 'OfflineAuthor');
        downloadComic('b8_off_cur',
            pages: 3, title: 'Offline Current', author: 'OfflineAuthor');
        downloadComic('b8_off_dl',
            pages: 3, title: 'Downloaded Next', author: 'OfflineAuthor');
        await HistoryManager().addHistory(History(
          HistoryType(_kSourceKey.hashCode),
          DateTime.now(),
          'Offline Current',
          'OfflineAuthor',
          '',
          0,
          0,
          'b8_off_cur',
          {},
          null,
        ));
      });
      registerSource(
        searchError: 'no connection',
        loadInfo: (_) async => const Res.error('no connection'),
      );

      final downloadedCur = (await tester.runAsync(
          () => DownloadManager().getComicOrNull('$_kSourceKey-b8_off_cur')))!;
      await h.open(tester, downloadedCur.readingData);
      await h.waitUntil(tester, () => h.logic().seen != null,
          timeout: const Duration(seconds: 15));

      await startAutoScroll(tester);
      await scrollAutoToRest(tester);
      await pumpRun(tester, 4500, step: 100);
      await h.waitForAsyncIo(tester);

      expect(h.logic().isAtNextBook, isTrue);
      // Author search already failed offline, yet NextBookView still lists the
      // un-downloaded favorite ahead of the downloaded book.
      expect(
        h.logic().nextBook.books.every((b) => b.isDownloaded),
        isTrue,
        reason:
            'while offline, NextBookView should only offer openable downloaded books, got: ${h.logic().nextBook.books.map((b) => "${b.title}(dl=${b.isDownloaded})").toList()}',
      );
      expect(find.text('Online Only Favorite'), findsNothing);
      await h.close(tester);
    });
  });
}

class _RealHttpOverrides extends HttpOverrides {}

class _TogetherReadingData extends FakeReadingData {
  _TogetherReadingData(
    super.id,
    super.lengths, {
    super.chapters = true,
    super.comicTitle = 'Comic',
    this.author = '',
  }) {
    historyModel = _TogetherHistoryModel(id, title: comicTitle, author: author);
  }

  final String author;

  @override
  String get sourceKey => _kSourceKey;

  @override
  String get downloadId => '$_kSourceKey-$id';

  @override
  FavoriteType get favoriteType => FavoriteType(_kSourceKey.hashCode);
}

class _DownloadedLaterData extends _TogetherReadingData {
  _DownloadedLaterData(super.id, super.lengths,
      {super.chapters, super.comicTitle});

  @override
  bool get downloaded => DownloadManager().isExists(downloadId);
}

class _TogetherHistoryModel with HistoryMixin {
  _TogetherHistoryModel(this.target, {this.title = 'Comic', this.author = ''});

  @override
  final String target;

  @override
  final String title;

  final String author;

  @override
  String? get subTitle => author;

  @override
  String get cover => '';

  @override
  HistoryType get historyType => HistoryType(_kSourceKey.hashCode);
}

