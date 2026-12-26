import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import '../acceptance/reader_test_harness.dart';

/// Batch 2 acceptance tests: End-of-book "接着看" summary page shown after
/// turning/scrolling past the last page of the last chapter.
///
/// NOTE: File intentionally does NOT end in `_test.dart` until Batch 2 starts.
/// Run explicitly with:
///   flutter test --no-pub -j 2 test/next/next_book_page.dart
///
/// Agreed UI & Settings contract (documented in `docs/acceptance-reader.md`):
/// - Setting switch title: `看完后显示接着看页`
/// - Setting storage slot: `appdata.settings[92]` (`"1"` enabled by default,
///   `"0"` disabled — behaves identically to current end-of-comic handling)
/// - Summary page heading / marker text: `接着看`
/// - Recommendation section priority: `同系列` -> `同收藏夹` -> `同作者`
/// - Empty / error messages: `没有找到下一本` / contains `加载失败`
/// - Move favorite button text: `移动收藏`
/// - Delete download button text: `删除下载` (hidden when not downloaded;
///   confirmation dialog with `取消` and `删除` or `确认`)
void main() {
  final h = ReaderTestHarness();
  const sourceKey = 'nextsrc';
  final sourceFavType = FavoriteType(sourceKey.hashCode);
  final sourceHistType = HistoryType(sourceKey.hashCode);

  // Per-test mock state for the in-memory ComicSource.
  var authorSearchResults = <String, List<CustomComic>>{};
  String? authorSearchError;
  final comicInfos = <String, ComicInfoData>{};
  final comicPages = <String, List<String>>{};
  int downloadSeq = 0;

  setUpAll(() async {
    await h.setUpAll();
  });

  setUp(() async {
    h.resetSettings();
    appdata.settings[9] = '1'; // default paged LTR unless overridden
    appdata.settings[90] = '1'; // autoNextChapter
    appdata.settings[33] = '1'; // 1s auto-turn interval
    // Ensure settings slot [92] is enabled once the feature adds it.
    if (appdata.settings.length > 92) {
      appdata.settings[92] = '1';
    }

    authorSearchResults = {};
    authorSearchError = null;
    comicInfos.clear();
    comicPages.clear();

    // Clean favorites and downloads between tests for full isolation.
    for (final folder in LocalFavoritesManager().folderNames.toList()) {
      LocalFavoritesManager().deleteFolder(folder);
    }
    final existingDownloads = DownloadManager().getAll();
    if (existingDownloads.isNotEmpty) {
      await DownloadManager().delete(existingDownloads.map((e) => e.id).toList());
    }
    DownloadManager().libraryChanged();

    // Register a real in-memory ComicSource for author search & opening next book.
    ComicSource.sources.removeWhere((s) => s.key == sourceKey);
    ComicSource.sources.add(
      ComicSource.named(
        name: 'NextSource',
        key: sourceKey,
        filePath: '',
        searchPageData: SearchPageData.named(
          loadPage: (keyword, page, options) async {
            if (authorSearchError != null) {
              return Res.error(authorSearchError!);
            }
            final matched = <BaseComic>[];
            for (final entry in authorSearchResults.entries) {
              if (keyword.contains(entry.key) || entry.key.contains(keyword)) {
                matched.addAll(entry.value);
              }
            }
            return Res(matched, subData: 1);
          },
        ),
        loadComicInfo: (id) async {
          final info = comicInfos[id];
          if (info == null) return const Res.error('comic not found');
          return Res(info);
        },
        loadComicPages: (id, ep) async {
          final key = ep == null ? id : '$id/$ep';
          final pages = comicPages[key] ?? comicPages[id];
          if (pages == null) return const Res.error('pages not found');
          return Res(pages);
        },
      ),
    );
  });

  tearDown(() {
    ComicSource.sources.removeWhere((s) => s.key == sourceKey);
  });

  tearDownAll(h.tearDownAll);

  /// Creates a [FakeReadingData] wired to `sourceKey` and optional `author`.
  _NextBookFakeData createSourceComic(
    String id,
    String title,
    List<int> lengths, {
    String author = '',
    bool chapters = true,
    bool withHistory = true,
    int initialEp = 0,
    int initialPage = 0,
    Set<int> initialRead = const {},
    int? initialMaxPage,
  }) {
    final data = _NextBookFakeData(
      id: id,
      comicTitle: title,
      lengths: lengths,
      chapters: chapters,
      sourceKeyValue: sourceKey,
      favType: sourceFavType,
      histType: sourceHistType,
      author: author,
    );
    if (withHistory) {
      HistoryManager().addHistory(
        History(
          sourceHistType,
          DateTime.now(),
          title,
          author,
          '',
          initialEp,
          initialPage,
          id,
          Set<int>.from(initialRead),
          initialMaxPage,
        ),
      );
    }
    comicInfos[id] = ComicInfoData(
      title,
      author,
      '',
      '',
      {if (author.isNotEmpty) '作者': [author]},
      chapters
          ? {for (int i = 1; i <= lengths.length; i++) 'c$i': '第$i话'}
          : null,
      null,
      null,
      0,
      null,
      sourceKey,
      id,
    );
    if (chapters) {
      for (int ep = 1; ep <= lengths.length; ep++) {
        comicPages['$id/c$ep'] = [
          for (int p = 1; p <= lengths[ep - 1]; p++) '$id/$ep/$p',
        ];
      }
    } else {
      comicPages[id] = [for (int p = 1; p <= lengths.first; p++) '$id/1/$p'];
    }
    return data;
  }

  /// Stores a real finished download in `DownloadManager` temp dir & SQLite.
  String addDownloadedBook(
    String comicId,
    String title, {
    String author = '',
    List<int>? chapters,
    int pages = 2,
    String? manualSeries,
  }) {
    final manager = DownloadManager();
    final downloadId = '$sourceKey-$comicId';
    final dir = Directory('${manager.path}/$comicId')..createSync(recursive: true);
    File('${dir.path}/cover.jpg').writeAsBytesSync(kTinyPngBytes);
    for (final ep in chapters ?? [0]) {
      final folder = Directory('${dir.path}/${ep == 0 ? '' : ep}')
        ..createSync(recursive: true);
      for (int i = 0; i < pages; i++) {
        File('${folder.path}/$i.png').writeAsBytesSync(kTinyPngBytes);
      }
    }
    final db = sqlite3.open('${manager.path}/download.db');
    try {
      db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
        downloadId,
        title,
        author,
        ++downloadSeq,
        comicId,
        1,
        jsonEncode({
          'comicSize': 1.0,
          'downloadedEps': [for (final c in chapters ?? [1]) c - 1],
          'chapters': chapters == null
              ? null
              : {for (final c in chapters) 'c$c': '第$c话'},
          'id': downloadId,
          'name': title,
          'subTitle': author,
          'tags': <String>[],
          'sourceKey': sourceKey,
          'sourceName': 'NextSource',
          'cover': '',
          'comicId': comicId,
        }),
      ]);
    } finally {
      db.dispose();
    }
    if (manualSeries != null) {
      manager.setSeries([downloadId], manualSeries);
    }
    manager.libraryChanged();
    return downloadId;
  }

  FavoriteItem favItem(String comicId, String title, {String author = ''}) =>
      FavoriteItem(
        target: comicId,
        name: title,
        coverPath: '',
        author: author,
        type: sourceFavType,
        tags: const [],
      );

  /// Advances forward past the current page/end depending on [mode].
  Future<void> advancePastEnd(WidgetTester tester, String mode) async {
    if (mode == '4') {
      for (int i = 0; i < 12; i++) {
        await h.scroll(tester, 400);
      }
      await h.settle(tester);
    } else {
      await h.flingPage(tester, mode, forward: true);
      await h.settle(tester);
    }
  }

  /// Steps backward from summary page depending on [mode].
  Future<void> stepBackFromSummary(WidgetTester tester, String mode) async {
    if (mode == '4') {
      await h.scroll(tester, -400);
      await h.settle(tester);
    } else {
      await h.flingPage(tester, mode, forward: false);
      await h.settle(tester);
    }
  }

  Finder summaryMarker() => find.text('接着看');

  void expectSummaryVisible({String? reason}) {
    expect(
      summaryMarker(),
      findsWidgets,
      reason: reason ?? '到达末章末页之后应显示“接着看”小结页',
    );
  }

  void expectSummaryHidden({String? reason}) {
    expect(
      summaryMarker(),
      findsNothing,
      reason: reason ?? '此时不应显示“接着看”小结页',
    );
  }

  // =========================================================================
  // 1. 什么时候出现
  // =========================================================================
  group('1. when the summary page appears', () {
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'appears only after last page of last chapter, not middle chapters (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = createSourceComic('m_$mode', '测试漫 第1话', [2, 2]);
        await h.open(tester, d, ep: 1, page: 1);

        // Move through chapter 1 into chapter 2 -> must NOT show summary page
        if (mode == '4') {
          await h.scrollUntil(tester, () => h.logic().order == 2);
        } else {
          final steps = (mode == '5' || mode == '6') ? 1 : 2;
          for (int i = 0; i < steps; i++) {
            await h.flingPage(tester, mode, forward: true);
          }
        }
        expect(h.logic().order, 2);
        expectSummaryHidden(reason: 'mode $mode: 中间章节末尾不应出现接着看页');

        // Move to last page of chapter 2 and then past the end -> summary page appears!
        if (mode != '4' && mode != '5' && mode != '6') {
          await h.flingPage(tester, mode, forward: true);
        }
        await advancePastEnd(tester, mode);
        expectSummaryVisible(reason: 'mode $mode: 末章末页再往后翻应出现接着看页');
        await h.close(tester);
      });
    }

    testWidgets('appears for no-chapter comic and single-page comic',
        (tester) async {
      appdata.settings[9] = '1';
      // No-chapter comic
      final noEp = createSourceComic('no_ep', '短篇无章节', [2], chapters: false);
      await h.open(tester, noEp);
      await h.flingPage(tester, '1', forward: true); // page 2
      expectSummaryHidden();
      await advancePastEnd(tester, '1');
      expectSummaryVisible(reason: '无章节漫画读到末页后应出现接着看页');
      await h.close(tester);

      // Single-page comic (with chapter)
      final onePage = createSourceComic('one_p', '单页漫画', [1]);
      await h.open(tester, onePage);
      expectSummaryHidden();
      await advancePastEnd(tester, '1');
      expectSummaryVisible(reason: '只有一页的漫画往后翻应出现接着看页');
      await h.close(tester);
    });

    testWidgets(
        'appears in merged series only after the last page of the last book',
        (tester) async {
      appdata.settings[9] = '1';
      final a = createSourceComic('ser_a', '合集 1', [1]);
      final b = createSourceComic('ser_b', '合集 2', [1]);
      final series = SeriesReadingData('合集', [
        SeriesChapter(a, 1, '第1本'),
        SeriesChapter(b, 1, '第2本'),
      ]);
      await h.open(tester, series);
      // Crossing from book A to book B must NOT show summary page
      await h.flingPage(tester, '1', forward: true);
      expect(h.logic().order, 2);
      expectSummaryHidden(reason: '合并系列中间两本之间不应出现接着看页');

      // Past the last page of book B -> summary page appears
      await advancePastEnd(tester, '1');
      expectSummaryVisible(reason: '合并系列最后一本末页之后应出现接着看页');
      await h.close(tester);
    });

    testWidgets('auto page turning and volume keys stop on the summary page',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[7] = '1';
      appdata.settings[33] = '1';
      final d = createSourceComic('auto_stop', '自动翻页停止测试', [2]);
      await h.open(tester, d);

      // Auto page turning advances into summary page and stops cleanly
      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();
      for (int i = 0; i < 80 && h.logic().runningAutoPageTurning; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.logic().runningAutoPageTurning, isFalse);
      expectSummaryVisible(reason: '自动翻页翻到接着看页应停住');

      // Pressing volume down repeatedly on summary page stays on summary page
      expect(h.logic().listenVolume, isNotNull);
      for (int i = 0; i < 3; i++) {
        h.logic().listenVolume!.whenDown();
        await h.settle(tester);
      }
      expectSummaryVisible(reason: '音量键翻到接着看页后继续按应停住');
      expect(tester.takeException(), isNull);
      await h.close(tester);
    });
  });

  // =========================================================================
  // 2. 没真正看到就不算看过
  // =========================================================================
  group('2. unseen pages and recommendations must not pollute progress', () {
    testWidgets(
        'turning past last page whose image is still loading must not mark comic finished',
        (tester) async {
      appdata.settings[9] = '1';
      final d = createSourceComic('unseen_end', '未加载末页', [3]);
      FakeImage.hold('${d.id}/1/3');
      await h.open(tester, d, ep: 1, page: 2);
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});

      // Turn to page 3 (held) and keep turning past end -> summary page appears
      // without marking the unseen last page as finished!
      await h.flingPage(tester, '1', forward: true);
      await advancePastEnd(tester, '1');
      expectSummaryVisible(reason: '翻过末页后应进入接着看页，但不能把未显示的末页记为看完');
      await h.close(tester);

      // Page 3 was NEVER shown -> DB must NOT mark finished (0, 0)!
      h.expectDb(
        d,
        ep: 1,
        page: 2,
        maxPage: 3,
        readEpisode: {1},
        reason: '末页图片未加载出来就翻过去，不能记成看完',
      );
    });

    testWidgets(
        'showing next book on summary page writes no history for it, back returns cleanly, and media actions refuse',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic('cur_clean', '星辰物语 第1卷', [2], author: '星野');
      addDownloadedBook('cur_clean', '星辰物语 第1卷', author: '星野', pages: 2);
      addDownloadedBook('next_clean', '星辰物语 第2卷', author: '星野', pages: 2);

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      expectSummaryVisible();
      expect(find.textContaining('星辰物语 第2卷'), findsWidgets);

      // Merely seeing the recommendation MUST NOT write history for next_clean
      expect(
        h.readDb('next_clean'),
        isNull,
        reason: '只看到小结页上的下一本封面，不能给下一本写任何阅读记录',
      );

      // Collect / Save / Share on summary page must NOT save some other page
      await h.openToolbar(tester);
      for (final icon in [
        Icons.favorite_outline,
        Icons.save_alt,
        Icons.share,
      ]) {
        await tester.tap(find.byIcon(icon));
        await h.waitForAsyncIo(tester, rounds: 3);
        await tester.pump(const Duration(seconds: 3));
      }
      expect(
        ImageFavoriteManager.getAll()
            .where((e) => e.id == '$sourceKey-${cur.id}'),
        isEmpty,
        reason: '在小结页点收藏不得收藏成别的图片',
      );
      expect(
        cur.loadedImageFiles,
        isEmpty,
        reason: '在小结页点保存/分享不得导出别的图片',
      );
      await h.closeToolbar(tester);

      // Turning back from summary page returns to last page (1, 2)
      await stepBackFromSummary(tester, '1');
      expectSummaryHidden();
      expect(h.position(), (1, 2));
      await h.close(tester);
      h.expectDb(cur, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
      expect(h.readDb('next_clean'), isNull);
    });
  });

  // =========================================================================
  // 3. 选下一本（优先级、去重、不推自己、保存当前并从下一本原进度打开、返回不叠栈）
  // =========================================================================
  group('3. selecting the next book', () {
    testWidgets(
        'orders series > favorite > author, excludes self, deduplicates, and opens next book cleanly',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic(
        'book_cur',
        '[青木] 海风物语 第1卷',
        [2],
        author: '青木',
      );
      final nextSeries = createSourceComic(
        'book_ser',
        '[青木] 海风物语 第2卷',
        [4, 4],
        author: '青木',
        initialEp: 2,
        initialPage: 3,
        initialRead: {1, 2},
        initialMaxPage: 4,
      );
      final nextFav = createSourceComic(
        'book_fav',
        '同夹另一本',
        [3],
        author: '别人',
      );
      final nextAuthor = createSourceComic(
        'book_auth',
        '同作者新作',
        [3],
        author: '青木',
      );

      // Put cur + nextSeries into downloads (same series via title), AND put
      // cur + nextSeries + nextFav into the same favorite folder, AND return
      // cur + nextSeries + nextAuthor from author search -> tests priority & dedup!
      addDownloadedBook(cur.id, cur.comicTitle, author: '青木', pages: 2);
      addDownloadedBook(
        nextSeries.id,
        nextSeries.comicTitle,
        author: '青木',
        chapters: [1, 2],
        pages: 4,
      );

      LocalFavoritesManager().createFolder('追更');
      LocalFavoritesManager().addComic('追更', favItem(cur.id, cur.comicTitle, author: '青木'));
      LocalFavoritesManager().addComic('追更', favItem(nextSeries.id, nextSeries.comicTitle, author: '青木'));
      LocalFavoritesManager().addComic('追更', favItem(nextFav.id, nextFav.comicTitle, author: '别人'));

      authorSearchResults['青木'] = [
        CustomComic(cur.comicTitle, '青木', '', cur.id, const [], '', sourceKey),
        CustomComic(nextSeries.comicTitle, '青木', '', nextSeries.id, const [], '', sourceKey),
        CustomComic(nextAuthor.comicTitle, '青木', '', nextAuthor.id, const [], '', sourceKey),
      ];

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();

      // Never recommends itself; deduplicated nextSeries appears exactly once
      expect(find.textContaining('海风物语 第1卷'), findsNothing,
          reason: '接着看页不应推荐当前这本自己');
      expect(find.textContaining('海风物语 第2卷'), findsOneWidget,
          reason: '同时出现在同系列/同收藏夹/同作者的下一本只应出现一次');
      expect(find.textContaining('同夹另一本'), findsOneWidget);
      expect(find.textContaining('同作者新作'), findsOneWidget);

      // Visual order: series < favorite < author (top-to-bottom)
      final seriesY = tester.getTopLeft(find.textContaining('海风物语 第2卷')).dy;
      final favY = tester.getTopLeft(find.textContaining('同夹另一本')).dy;
      final authorY = tester.getTopLeft(find.textContaining('同作者新作')).dy;
      expect(seriesY, lessThan(favY), reason: '同系列应排在同收藏夹之前');
      expect(favY, lessThan(authorY), reason: '同收藏夹应排在同作者之前');

      // Tap nextSeries -> current comic saved as finished, next comic opens at (2, 3)
      await tester.tap(find.textContaining('海风物语 第2卷'));
      await h.settle(tester);
      await h.settle(tester);

      h.expectDb(cur, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
      expect(h.logic().data.id, nextSeries.id);
      expect(h.position(), (2, 3), reason: '下一本应从自己上次看到的位置 (2, 3) 打开');

      // Popping once must exit reader completely (no stacked ComicReadingPage!)
      App.navigatorKey.currentState!.pop();
      await h.settle(tester);
      expect(
        StateController.findOrNull<ComicReadingPageLogic>(),
        isNull,
        reason: '从下一本返回时不应叠出一串阅读器',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  });

  // =========================================================================
  // 4. 没有下一本、断网、查作者失败
  // =========================================================================
  group('4. empty recommendations, offline, and author search failure', () {
    testWidgets('shows clear empty message when no next book exists and keeps actions usable',
        (tester) async {
      appdata.settings[9] = '1';
      final solo = createSourceComic('solo_book', '孤本作品', [2], author: '独行客');
      LocalFavoritesManager().createFolder('默认');
      LocalFavoritesManager().createFolder('归档');
      LocalFavoritesManager().addComic('默认', favItem(solo.id, solo.comicTitle, author: '独行客'));

      await h.open(tester, solo, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);

      expectSummaryVisible();
      expect(find.textContaining('没有找到下一本'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing,
          reason: '无下一本时不应一直转圈');
      expect(find.text('移动收藏'), findsOneWidget);
      await h.close(tester);
    });

    testWidgets('shows failure message when author search fails without spinning forever',
        (tester) async {
      appdata.settings[9] = '1';
      authorSearchError = 'network offline';
      final cur = createSourceComic('offline_book', '断网作品', [2], author: '离线作者');
      addDownloadedBook(cur.id, cur.comicTitle, author: '离线作者', pages: 2);
      LocalFavoritesManager().createFolder('待看');
      LocalFavoritesManager().createFolder('已看完');
      LocalFavoritesManager().addComic('待看', favItem(cur.id, cur.comicTitle, author: '离线作者'));

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);

      expectSummaryVisible();
      expect(find.textContaining('加载失败'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing,
          reason: '查作者失败后不应一直转圈');
      // Action buttons still present and usable
      expect(find.text('移动收藏'), findsOneWidget);
      expect(find.text('删除下载'), findsOneWidget);
      await h.close(tester);
    });
  });

  // =========================================================================
  // 5. 移动收藏（正常移动、目标已有不重复不丢、失败保留原收藏）
  // =========================================================================
  group('5. moving local favorites', () {
    testWidgets('moves favorite to existing folder and handles duplicate target safely',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic('fav_move', '收藏移动测试', [2]);
      LocalFavoritesManager().createFolder('待看');
      LocalFavoritesManager().createFolder('已看完');
      LocalFavoritesManager().addComic('待看', favItem(cur.id, cur.comicTitle));

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();

      // Move from 待看 -> 已看完
      await tester.tap(find.text('移动收藏'));
      await h.settle(tester);
      await tester.tap(find.text('已看完').last);
      await h.settle(tester);
      expect(LocalFavoritesManager().comicExists('待看', cur.id, sourceFavType.key), isFalse);
      expect(LocalFavoritesManager().comicExists('已看完', cur.id, sourceFavType.key), isTrue);

      // Put back in 待看 as well (now in BOTH 待看 and 已看完) -> move to 已看完 again:
      // must NOT duplicate or lose the entry!
      LocalFavoritesManager().addComic('待看', favItem(cur.id, cur.comicTitle));
      await tester.tap(find.text('移动收藏'));
      await h.settle(tester);
      await tester.tap(find.text('已看完').last);
      await h.settle(tester);
      expect(
        LocalFavoritesManager()
            .getAllComics('已看完')
            .where((e) => e.target == cur.id)
            .length,
        1,
        reason: '目标文件夹已有同一本时不重复也不丢失',
      );
      await h.close(tester);
    });

    testWidgets('keeps original favorite intact when move fails (Rule 2)',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic('fav_fail', '收藏失败保护', [2]);
      LocalFavoritesManager().createFolder('待看');
      LocalFavoritesManager().createFolder('故障夹');
      LocalFavoritesManager().addComic('待看', favItem(cur.id, cur.comicTitle));

      // Inject a SQLite trigger to force INSERT failure on 故障夹
      final db = sqlite3.open('${App.dataPath}/local_favorite.db');
      db.execute(
        'CREATE TRIGGER block_move_insert BEFORE INSERT ON "故障夹" '
        "BEGIN SELECT RAISE(ABORT, 'simulated write error'); END;",
      );
      addTearDown(() {
        try {
          db.execute('DROP TRIGGER IF EXISTS block_move_insert;');
        } finally {
          db.dispose();
        }
      });

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();

      await tester.tap(find.text('移动收藏'));
      await h.settle(tester);
      await tester.tap(find.text('故障夹').last);
      await h.settle(tester);

      // Original favorite MUST still be in 待看!
      expect(
        LocalFavoritesManager().comicExists('待看', cur.id, sourceFavType.key),
        isTrue,
        reason: '移动收藏失败时，原来的收藏必须还在',
      );
      await h.close(tester);
    });
  });

  // =========================================================================
  // 6. 删除下载（未下载不显示、取消不变、确认只删本本不影响历史收藏、文件占用失败保留记录）
  // =========================================================================
  group('6. deleting downloaded comic', () {
    testWidgets('hides delete button when comic is not downloaded',
        (tester) async {
      appdata.settings[9] = '1';
      final onlineOnly = createSourceComic('online_only', '在线漫画', [2]);
      await h.open(tester, onlineOnly, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();
      expect(find.text('删除下载'), findsNothing,
          reason: '没有下载时不应显示删除下载按钮');
      await h.close(tester);
    });

    testWidgets(
        'cancel keeps download; confirm deletes only this comic and preserves history and favorites',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic('dl_cur', '已下载当前本', [2]);
      final other = createSourceComic('dl_other', '已下载另一本', [2]);
      final dlCurId = addDownloadedBook(cur.id, cur.comicTitle, pages: 2);
      final dlOtherId = addDownloadedBook(other.id, other.comicTitle, pages: 2);
      LocalFavoritesManager().createFolder('已下载夹');
      LocalFavoritesManager().addComic('已下载夹', favItem(cur.id, cur.comicTitle));

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();
      expect(find.text('删除下载'), findsOneWidget);

      // Tap 删除下载 -> tap 取消 -> nothing changes
      await tester.tap(find.text('删除下载'));
      await h.settle(tester);
      await tester.tap(find.text('取消'));
      await h.settle(tester);
      expect(DownloadManager().isExists(dlCurId), isTrue);
      expect(Directory('${DownloadManager().path}/${cur.id}').existsSync(), isTrue);

      // Tap 删除下载 -> confirm delete -> only dlCurId removed; dlOtherId, history & favorites stay
      await tester.tap(find.text('删除下载'));
      await h.settle(tester);
      final confirmBtn = find.text('删除').evaluate().length > 1
          ? find.text('删除').last
          : (find.text('确认').evaluate().isNotEmpty
              ? find.text('确认').last
              : find.text('删除').last);
      await tester.tap(confirmBtn);
      await h.waitForAsyncIo(tester);

      expect(DownloadManager().isExists(dlCurId), isFalse,
          reason: '确认后应删除当前这本的下载记录');
      expect(Directory('${DownloadManager().path}/${cur.id}').existsSync(), isFalse);
      expect(DownloadManager().isExists(dlOtherId), isTrue,
          reason: '不得误删其它已下载漫画');
      expect(Directory('${DownloadManager().path}/${other.id}').existsSync(), isTrue);
      expect(LocalFavoritesManager().comicExists('已下载夹', cur.id, sourceFavType.key), isTrue,
          reason: '删除下载不得影响本地收藏');
      expect(h.readDb(cur.id), isNotNull,
          reason: '删除下载不得影响阅读历史');
      await h.close(tester);
    });

    testWidgets(
        'keeps download record and reports failure when a file is locked on disk (Rule 2)',
        (tester) async {
      appdata.settings[9] = '1';
      final cur = createSourceComic('dl_locked', '占用保护漫画', [2]);
      final dlId = addDownloadedBook(cur.id, cur.comicTitle, pages: 2);
      final lockedFile = File('${DownloadManager().path}/${cur.id}/0.png');
      final handle = lockedFile.openSync(mode: FileMode.append);
      addTearDown(() => handle.closeSync());

      await h.open(tester, cur, ep: 1, page: 2);
      await advancePastEnd(tester, '1');
      await h.settle(tester);
      expectSummaryVisible();

      await tester.tap(find.text('删除下载'));
      await h.settle(tester);
      final confirmBtn = find.text('确认').evaluate().isNotEmpty
          ? find.text('确认').last
          : find.text('删除').last;
      await tester.tap(confirmBtn);
      await h.waitForAsyncIo(tester);

      // File could not be deleted -> DB record MUST still exist and user notified!
      expect(
        DownloadManager().isExists(dlId),
        isTrue,
        reason: '文件被占用删不掉时，下载记录必须还在',
      );
      expect(
        find.textContaining('失败'),
        findsWidgets,
        reason: '删除失败时必须提示用户',
      );
      await h.close(tester);
    });
  });

  // =========================================================================
  // 7. 设置里能关掉，关掉后和现在一样
  // =========================================================================
  group('7. setting toggle disables summary page', () {
    testWidgets('turning off setting disables summary page and keeps legacy end behavior',
        (tester) async {
      appdata.settings[9] = '1';
      final d = createSourceComic('toggle_off', '关闭小结页测试', [2]);
      await h.open(tester, d, ep: 1, page: 1);

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.settings));
      await h.settle(tester);

      final tile = find.widgetWithText(ListTile, '看完后显示接着看页');
      expect(
        tile,
        findsOneWidget,
        reason: '阅读设置中应提供标题为“看完后显示接着看页”的开关',
      );
      await tester.ensureVisible(tile);
      await h.settle(tester);
      final sw = find.descendant(of: tile, matching: find.byType(Switch));
      expect(tester.widget<Switch>(sw).value, isTrue);

      await tester.tap(sw);
      await h.settle(tester);
      expect(appdata.settings[92], '0');

      App.globalBack();
      await h.settle(tester);
      await h.closeToolbar(tester);

      // Go to last page and turn past end -> legacy behavior, NO summary page!
      await h.flingPage(tester, '1', forward: true);
      await advancePastEnd(tester, '1');
      expectSummaryHidden(reason: '关掉开关后不应再显示接着看页');
      expect(h.position(), (1, 2));
      expect(h.logic().isFinished, isTrue);
      await h.close(tester);
    });
  });
}

class _NextBookFakeData extends FakeReadingData {
  _NextBookFakeData({
    required String id,
    required super.comicTitle,
    required List<int> lengths,
    required super.chapters,
    required this.sourceKeyValue,
    required this.favType,
    required this.histType,
    required this.author,
  }) : super(id, lengths) {
    historyModel = _AuthorHistoryModel(
      target: id,
      title: comicTitle,
      subTitle: author,
      historyType: histType,
    );
  }

  final String sourceKeyValue;
  final FavoriteType favType;
  final HistoryType histType;
  final String author;

  @override
  String get sourceKey => sourceKeyValue;

  @override
  String get downloadId => '$sourceKeyValue-$id';

  @override
  FavoriteType get favoriteType => favType;
}

class _AuthorHistoryModel with HistoryMixin {
  _AuthorHistoryModel({
    required this.target,
    required this.title,
    required this.subTitle,
    required this.historyType,
  });

  @override
  final String target;
  @override
  final String title;
  @override
  final String? subTitle;
  @override
  String get cover => '';
  @override
  final HistoryType historyType;
}
