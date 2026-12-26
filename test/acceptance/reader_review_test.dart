import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

/// ReadingData subclass that uses the real [ReadingData.downloaded],
/// [ReadingData.loadEp], and [ReadingData.loadImage] paths against
/// [DownloadManager], while falling back to [FakeImage] / [FakeReadingData]
/// for test determinism.
class _DownloadAwareReadingData extends FakeReadingData {
  _DownloadAwareReadingData(super.id, super.lengths);

  @override
  bool get downloaded => DownloadManager().isExists(downloadId);

  @override
  ImageProvider createImageProvider(int ep, int page, String url) {
    if (downloaded && checkEpDownloaded(ep)) {
      return FakeImage('$id/$ep/${page + 1}');
    }
    return super.createImageProvider(ep, page, url);
  }
}

/// Inserts or updates a real [DownloadedComic] entry in `download.db` and
/// creates valid PNG files on disk for each downloaded chapter.
void _writeDownloadedComic(
  String id, {
  required List<int> lengths,
  required List<int> downloadedEps,
}) {
  final dm = DownloadManager();
  final dirName = id;
  final baseDir = Directory('${dm.path}/$dirName')..createSync(recursive: true);
  for (final epZero in downloadedEps) {
    final epNum = epZero + 1;
    final epDir = Directory('${baseDir.path}/$epNum')
      ..createSync(recursive: true);
    for (int p = 0; p < lengths[epZero]; p++) {
      File('${epDir.path}/$p.png').writeAsBytesSync(kTinyPngBytes);
    }
  }
  final comicJson = {
    'comicItem': {
      'creator': {
        'id': 'c1',
        'title': 't',
        'email': 'e',
        'name': 'n',
        'level': 1,
        'exp': 0,
        'avatarUrl': '',
        'frameUrl': null,
        'isPunched': false,
        'slogan': null,
      },
      'id': id,
      'title': 'Downloaded $id',
      'description': '',
      'thumbUrl': '',
      'author': 'author',
      'chineseTeam': '',
      'categories': <String>[],
      'tags': <String>[],
      'likes': 0,
      'comments': 0,
      'isLiked': false,
      'isFavourite': false,
      'epsCount': lengths.length,
      'time': '2026-01-01',
      'pagesCount': lengths.fold<int>(0, (a, b) => a + b),
    },
    'chapters': [for (int i = 1; i <= lengths.length; i++) '第$i话'],
    'size': 1.0,
    'downloadedChapters': downloadedEps,
  };
  final db = sqlite3.open('${dm.path}/download.db');
  try {
    db.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      id,
      'Downloaded $id',
      'author',
      DateTime.now().millisecondsSinceEpoch,
      dirName,
      1.0,
      jsonEncode(comicJson),
    ]);
  } finally {
    db.dispose();
  }
  dm.libraryChanged();
}

void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // 1. Paged-mode chapter boundary jump (toolbar Next/Prev on last/first ep)
  //    must not persist intermediate page flashed by animatedJumpToPage
  // =========================================================================
  group('paged boundary jump must not record skipped intermediate page', () {
    testWidgets(
        'baseline: next-chapter button on last chapter finishes when last page loads',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([4, 5],
          initialEp: 2, initialPage: 1, initialRead: {1, 2});
      await h.open(tester, d, ep: 2, page: 1);
      h.expectDb(d, ep: 2, page: 1, maxPage: 5, readEpisode: {1, 2});

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.last_page));
      await h.settle(tester);

      await h.close(tester);
      h.expectDb(d, ep: 0, page: 0, maxPage: 5, readEpisode: {1, 2});
    });

    testWidgets(
        'rule1: next-chapter button on last chapter with held last page must not save intermediate page 4',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([4, 5],
          initialEp: 2, initialPage: 1, initialRead: {1, 2});
      FakeImage.hold('${d.id}/2/5');
      await h.open(tester, d, ep: 2, page: 1);
      h.expectDb(d, ep: 2, page: 1, maxPage: 5, readEpisode: {1, 2});

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.last_page));
      await h.settle(tester);

      // Page 5 never loaded; DB must stay at (2, 1), NOT become (2, 4)!
      await h.close(tester);
      h.expectDb(
        d,
        ep: 2,
        page: 1,
        maxPage: 5,
        readEpisode: {1, 2},
        reason:
            'animatedJumpToPage must not record skipped intermediate page 4 when target page 5 is held',
      );
    });

    testWidgets(
        'rule1: prev-chapter button on first chapter with held page 1 must not save intermediate page 2',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([5, 4],
          initialEp: 1, initialPage: 5, initialRead: {1});
      FakeImage.hold('${d.id}/1/1');
      await h.open(tester, d, ep: 1, page: 5);
      h.expectDb(d, ep: 1, page: 5, maxPage: 5, readEpisode: {1});

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.first_page));
      await h.settle(tester);

      // Page 1 never loaded; DB must stay at (1, 5), NOT become (1, 2)!
      await h.close(tester);
      h.expectDb(
        d,
        ep: 1,
        page: 5,
        maxPage: 5,
        readEpisode: {1},
        reason:
            'animatedJumpToPage must not record skipped intermediate page 2 when target page 1 is held',
      );
    });
  });

  // =========================================================================
  // 2. Continuous mode with autoNextChapter=0 cannot reach last page of short
  //    last chapter or no-chapter comic
  // =========================================================================
  group('continuous mode with autoNextChapter=0 reaches last page at bottom',
      () {
    testWidgets(
        'baseline: with autoNextChapter=1, scrolling to bottom of short last chapter finishes comic',
        (tester) async {
      await h.usePicture(tester, 500, 350);
      appdata.settings[9] = '4';
      appdata.settings[90] = '1';
      final d = h.createComic([3, 3],
          initialEp: 2, initialPage: 1, initialRead: {1, 2});
      await h.open(tester, d, ep: 2, page: 1);

      for (int i = 0; i < 6; i++) {
        await h.scroll(tester, 300);
      }
      await h.settle(tester);

      await h.close(tester);
      h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1, 2});
    });

    testWidgets(
        'bug: with autoNextChapter=0, scrolling to bottom of short last chapter must finish comic',
        (tester) async {
      await h.usePicture(tester, 500, 350);
      appdata.settings[9] = '4';
      appdata.settings[90] = '0';
      final d = h.createComic([3, 3],
          initialEp: 2, initialPage: 1, initialRead: {1, 2});
      await h.open(tester, d, ep: 2, page: 1);

      for (int i = 0; i < 6; i++) {
        await h.scroll(tester, 300);
      }
      await h.settle(tester);
      expect(h.visiblePages(tester, d, 2), contains(3));

      await h.close(tester);
      h.expectDb(
        d,
        ep: 0,
        page: 0,
        maxPage: 3,
        readEpisode: {1, 2},
        reason:
            'reading to the bottom of the last chapter with autoNextChapter=0 must mark the comic finished (0, 0)',
      );
    });

    testWidgets(
        'bug: with autoNextChapter=0, scrolling to bottom of short no-chapter comic must save last page',
        (tester) async {
      await h.usePicture(tester, 500, 350);
      appdata.settings[9] = '4';
      appdata.settings[90] = '0';
      final d = h.createComic([3], chapters: false);
      await h.open(tester, d, ep: 1, page: 1);

      for (int i = 0; i < 6; i++) {
        await h.scroll(tester, 300);
      }
      await h.settle(tester);
      expect(h.visiblePages(tester, d, 1), contains(3));

      await h.close(tester);
      h.expectDb(
        d,
        ep: 1,
        page: 3,
        maxPage: 3,
        readEpisode: {1},
        reason:
            'scrolling to the bottom of a no-chapter comic with autoNextChapter=0 must record the last page',
      );
    });
  });

  // =========================================================================
  // 3. Background history update / sync while comic is open in reader
  // =========================================================================
  group('concurrent background history changes while reading', () {
    testWidgets(
        'baseline: without concurrent changes, reading preserves readEpisode and updates page',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([4, 4, 4],
          initialEp: 1, initialPage: 1, initialRead: {1, 2});
      await h.open(tester, d, ep: 1, page: 1);
      h.logic().jumpToNextPage();
      await h.settle(tester);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 4, readEpisode: {1, 2});
    });

    testWidgets(
        'rule2: background history update adding read episodes must not be wiped out by stale reader cache',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([4, 4, 4],
          initialEp: 1, initialPage: 1, initialRead: {1});
      await h.open(tester, d, ep: 1, page: 1);

      // Simulate background sync/external write updating readEpisode in history.db
      final synced = HistoryManager().findSync(d.id)!;
      synced.readEpisode.addAll({2, 3});
      await HistoryManager().saveReadHistory(synced, false);
      expect(h.readDb(d.id)!.readEpisode, {1, 2, 3});

      // User turns a page and exits -> must not overwrite readEpisode back to {1}
      h.logic().jumpToNextPage();
      await h.settle(tester);
      await h.close(tester);
      h.expectDb(
        d,
        ep: 1,
        page: 2,
        maxPage: 4,
        readEpisode: {1, 2, 3},
        reason:
            'stale ReadingData._history must not wipe out readEpisode synced in the background',
      );
    });

    testWidgets(
        'rule2: comic opened without historyModel must save progress after background mergeBackup creates its row',
        (tester) async {
      appdata.settings[9] = '1';
      // Simulate opening from ImageFavorites / named constructor (no history row yet, no historyModel)
      final d = h.createComic([3, 3], withHistory: false)
        ..historyModel = null;
      await h.open(tester, d, ep: 1, page: 1);
      expect(h.readDb(d.id), isNull);

      // Delayed startup WebDAV sync merges backup containing this comic's history row
      final mergedRow = HistoryManager.toRow(
        History(
          const HistoryType(99),
          DateTime.now(),
          d.title,
          '',
          '',
          1,
          1,
          d.id,
          {1},
          3,
        ),
      );
      HistoryManager().mergeBackup([mergedRow], const []);
      expect(h.readDb(d.id), isNotNull);

      // User reads into chapter 2 and exits -> progress must be saved to history.db
      h.logic().jumpToChapter(2);
      await h.settle(tester);
      h.logic().jumpToNextPage();
      await h.settle(tester);
      await h.close(tester);

      h.expectDb(
        d,
        ep: 2,
        page: 2,
        maxPage: 3,
        readEpisode: {1, 2},
        reason:
            'ReadingData._history cached null forever and lost all reading progress after background mergeBackup',
      );
    });
  });

  // =========================================================================
  // 4. Download finishes for next chapter while reading earlier chapter
  // =========================================================================
  group('chapter finishing download while reading', () {
    testWidgets(
        'baseline: chapter already downloaded before opening loads offline without network',
        (tester) async {
      appdata.settings[9] = '4';
      const id = 'reviewdlbase1';
      _writeDownloadedComic(id, lengths: [2, 2], downloadedEps: [0, 1]);
      final d = _DownloadAwareReadingData(id, [2, 2])
        ..historyModel = FakeHistoryModel(id)
        ..broken.add(2); // offline for network
      HistoryManager().addHistory(
        History(const HistoryType(99), DateTime.now(), d.title, '', '', 1, 1,
            d.id, {1}, 2),
      );

      await h.open(tester, d, ep: 1, page: 1);
      await h.scrollUntil(tester, () => h.logic().order == 2);
      await h.settle(tester);

      expect(d.requests, isEmpty);
      expect(find.textContaining('no connection'), findsNothing);
      await h.close(tester);
    });

    testWidgets(
        'bug: chapter 2 finishing download while reading chapter 1 must load from disk when offline',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      const id = 'reviewdlmid1';
      // Only chapter 1 is downloaded when reader opens
      _writeDownloadedComic(id, lengths: [2, 2], downloadedEps: [0]);
      final d = _DownloadAwareReadingData(id, [2, 2])
        ..historyModel = FakeHistoryModel(id)
        ..broken.add(2); // network is offline
      HistoryManager().addHistory(
        History(const HistoryType(99), DateTime.now(), d.title, '', '', 1, 1,
            d.id, {1}, 2),
      );

      await h.open(tester, d, ep: 1, page: 1);
      expect(d.downloadedEps, [0]);

      // While user reads chapter 1, chapter 2 finishes downloading
      _writeDownloadedComic(id, lengths: [2, 2], downloadedEps: [0, 1]);

      // User advances to chapter 2 -> should use newly downloaded local files, not fail offline
      h.logic().jumpToChapter(2);
      await h.settle(tester);

      expect(
        d.requests,
        isEmpty,
        reason:
            'ReadingData.loadEp must refresh downloadedEps instead of hitting network for a newly downloaded chapter',
      );
      expect(find.textContaining('no connection'), findsNothing);
      expect(h.logic().urls, hasLength(2));
      await h.close(tester);
    });
  });

  // =========================================================================
  // 5. Auto page turning keeps running & marking unseen chapters read when app
  //    goes to background (AppLifecycleState.paused)
  // =========================================================================
  group('auto page turning in background lifecycle', () {
    testWidgets(
        'baseline: auto page turning advances into chapter 2 in foreground',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[33] = '1';
      final d = h.createComic([2, 3],
          initialEp: 1, initialPage: 1, initialRead: {1});
      await h.open(tester, d, ep: 1, page: 1);

      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();

      for (int i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.logic().order, 2);
      await h.close(tester);
      expect(h.readDb(d.id)!.readEpisode, contains(2));
    });

    testWidgets(
        'rule1: auto page turning must pause when app goes to background and not mark unseen chapters read',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[33] = '1';
      final d = h.createComic([2, 3],
          initialEp: 1, initialPage: 1, initialRead: {1});
      await h.open(tester, d, ep: 1, page: 1);

      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();

      // App goes to background right after starting auto page turning
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      addTearDown(() => tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      for (int i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(
        h.logic().order,
        1,
        reason: 'autoPageTurning must not keep turning into chapter 2 while app is paused in background',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await h.close(tester);
      h.expectDb(
        d,
        ep: 0,
        page: 0,
        maxPage: 2,
        readEpisode: {1},
        reason:
            'unseen pages/chapters turned while app is in background must not be marked read',
      );
    });
  });

  // =========================================================================
  // 6. Auto page turning rapid toggle off/on spawns duplicate concurrent loops
  // =========================================================================
  group('auto page turning rapid toggle concurrency', () {
    testWidgets(
        'baseline: single autoPageTurning activation turns exactly 1 page per interval',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[33] = '1';
      final d = h.createComic([6],
          initialEp: 1, initialPage: 1, initialRead: {1});
      await h.open(tester, d, ep: 1, page: 1);

      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();

      for (int i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.logic().index, 2);
      await h.close(tester);
    });

    testWidgets(
        'bug: toggling autoPageTurning off and on within 100ms must not run two concurrent loops',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[33] = '1';
      final d = h.createComic([6],
          initialEp: 1, initialPage: 1, initialRead: {1});
      await h.open(tester, d, ep: 1, page: 1);

      // Start -> quickly toggle off and back on before the 100ms tick wakes up
      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();
      await tester.pump(const Duration(milliseconds: 30));
      h.logic().runningAutoPageTurning = false;
      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();

      // After ~1.2s (one 1s interval), only 1 page turn should have happened (page 1 -> 2), not 2 (page 1 -> 3)!
      for (int i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        h.logic().index,
        2,
        reason:
            'duplicate autoPageTurning loop caused double page advance per interval',
      );
      await h.close(tester);
    });
  });

  // =========================================================================
  // 7. LocalFavoritesManager.onReadEnd must not reorder comic when nothing loaded
  // =========================================================================
  group('local favorites onReadEnd only fires when a page was actually shown',
      () {
    const folder = 'review_fav_folder';

    void seedFavorites(String idA, String idB) {
      if (!LocalFavoritesManager().folderNames.contains(folder)) {
        LocalFavoritesManager().createFolder(folder);
      } else {
        for (final item in LocalFavoritesManager().getAllComics(folder)) {
          LocalFavoritesManager()
              .deleteComicWithTarget(folder, item.target, item.type);
        }
      }
      LocalFavoritesManager().addComic(
        folder,
        FavoriteItem(
          target: idA,
          name: 'A',
          author: '',
          type: const FavoriteType(99),
          tags: const [],
          coverPath: '',
        ),
      );
      LocalFavoritesManager().addComic(
        folder,
        FavoriteItem(
          target: idB,
          name: 'B',
          author: '',
          type: const FavoriteType(99),
          tags: const [],
          coverPath: '',
        ),
      );
    }

    testWidgets(
        'baseline: reading and showing a comic moves it to end when settings[54]=1',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[54] = '1';
      final a = h.createComic([3],
          initialEp: 1, initialPage: 1, initialRead: {1});
      final b = h.createComic([3]);
      seedFavorites(a.id, b.id);
      expect(
        LocalFavoritesManager().getAllComics(folder).map((e) => e.target).toList(),
        [a.id, b.id],
      );

      await h.open(tester, a, ep: 1, page: 1);
      await h.close(tester);

      expect(
        LocalFavoritesManager().getAllComics(folder).map((e) => e.target).toList(),
        [b.id, a.id],
      );
    });

    testWidgets(
        'rule1: exiting a comic that failed to load must not reorder local favorites',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[54] = '1';
      final a = h.createComic([3],
          initialEp: 1, initialPage: 1, initialRead: {1})
        ..broken.add(1);
      final b = h.createComic([3]);
      seedFavorites(a.id, b.id);
      expect(
        LocalFavoritesManager().getAllComics(folder).map((e) => e.target).toList(),
        [a.id, b.id],
      );

      await h.open(tester, a, ep: 1, page: 1);
      expect(find.textContaining('no connection'), findsOneWidget);
      await h.close(tester);

      expect(
        LocalFavoritesManager().getAllComics(folder).map((e) => e.target).toList(),
        [a.id, b.id],
        reason:
            'nothing was shown (logic.seen == null), so dispose must not invoke onReadEnd and reorder favorites',
      );
    });
  });
}
