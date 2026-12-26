import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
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

