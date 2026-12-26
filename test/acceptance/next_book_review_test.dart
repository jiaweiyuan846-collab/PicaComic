import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/picacg.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/window_frame.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

const _srcKey = 'nextrev';
const _otherSrcKey = 'nextrev_other';

/// Pre-review tests for the "接着看" (what-to-read-next) page.
///
/// Each discovered issue has:
/// - a normal-case baseline test that PASSES on current code, and
/// - a targeted reproduction test that FAILS on current code.
void main() {
  final h = ReaderTestHarness();
  final favorites = LocalFavoritesManager();
  final favType = FavoriteType(_srcKey.hashCode);
  final histType = HistoryType(_srcKey.hashCode);

  var authorResults = <CustomComic>[];
  String? authorError;
  Completer<void>? authorGate;
  Completer<void>? loadInfoGate;
  String? loadInfoError;
  Future<Res<ComicInfoData>> Function(String id)? customLoadComicInfo;
  Future<Res<ComicInfoData>> Function(String id)? otherLoadComicInfo;
  int loadInfoCalls = 0;
  final comicInfos = <String, ComicInfoData>{};
  final comicPages = <String, List<String>>{};
  int dlSeq = 0;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
  });

  setUp(() async {
    h.resetSettings();
    appdata.settings[9] = '1';
    appdata.settings[45] = '';
    appdata.settings[90] = '1';
    appdata.settings[91] = '1000';
    appdata.settings[92] = '1';
    appdata.searchHistory = [];
    Webdav.reset();

    authorResults = [];
    authorError = null;
    authorGate = null;
    loadInfoGate = null;
    loadInfoError = null;
    customLoadComicInfo = null;
    otherLoadComicInfo = null;
    loadInfoCalls = 0;
    comicInfos.clear();
    comicPages.clear();

    for (final folder in favorites.folderNames.toList()) {
      favorites.deleteFolder(folder);
    }
    DownloadManager().downloading.clear();
    final existingDownloads = DownloadManager().getAll();
    if (existingDownloads.isNotEmpty) {
      await DownloadManager()
          .delete(existingDownloads.map((e) => e.id).toList());
    }
    DownloadManager().libraryChanged();

    ComicSource.sources
        .removeWhere((s) => s.key == _srcKey || s.key == _otherSrcKey);
    ComicSource.sources.addAll([
      ComicSource.named(
        name: 'ReviewSrc',
        key: _srcKey,
        filePath: '',
        searchPageData: SearchPageData.named(
          loadPage: (keyword, page, _) async {
            await authorGate?.future;
            if (authorError != null) return Res.error(authorError!);
            return Res(authorResults, subData: 1);
          },
        ),
        loadComicInfo: (id) async {
          loadInfoCalls++;
          if (customLoadComicInfo != null) {
            return customLoadComicInfo!(id);
          }
          await loadInfoGate?.future;
          if (loadInfoError != null) return Res.error(loadInfoError!);
          final info = comicInfos[id];
          if (info == null) return const Res.error('not found');
          return Res(info);
        },
        loadComicPages: (id, ep) async {
          final key = ep == null ? id : '$id/$ep';
          final pages = comicPages[key] ?? comicPages[id];
          if (pages == null) return const Res.error('pages not found');
          return Res(pages);
        },
      ),
      ComicSource.named(
        name: 'OtherReviewSrc',
        key: _otherSrcKey,
        filePath: '',
        loadComicInfo: (id) async =>
            otherLoadComicInfo != null
                ? await otherLoadComicInfo!(id)
                : const Res.error('unused'),
        loadComicPages: (id, ep) async => const Res.error('unused'),
      ),
    ]);
  });

  tearDown(() {
    ComicSource.sources
        .removeWhere((s) => s.key == _srcKey || s.key == _otherSrcKey);
    DownloadManager().downloading.clear();
    appdata.settings[45] = '';
    Webdav.reset();
  });

  tearDownAll(h.tearDownAll);

  _ReviewComicData comic(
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
    final data = _ReviewComicData(
      id: id,
      comicTitle: title,
      lengths: lengths,
      chapters: chapters,
      sourceKeyValue: _srcKey,
      favType: favType,
      histType: histType,
      author: author,
    );
    if (withHistory) {
      HistoryManager().addHistory(
        History(
          histType,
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
      _srcKey,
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

  FavoriteItem fav(
    String id,
    String title, {
    String author = '',
    FavoriteType? type,
  }) =>
      FavoriteItem(
        target: id,
        name: title,
        coverPath: '',
        author: author,
        type: type ?? favType,
        tags: const [],
      );

  String addDownload(
    String comicId,
    String title, {
    String author = '',
    String source = _srcKey,
    List<int>? chapters,
    int pages = 2,
  }) {
    final manager = DownloadManager();
    final downloadId = '$source-$comicId';
    final dirName = '${source}_$comicId';
    final dir = Directory('${manager.path}/$dirName')
      ..createSync(recursive: true);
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
        ++dlSeq,
        dirName,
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
          'sourceKey': source,
          'sourceName': 'ReviewSrc',
          'cover': '',
          'comicId': comicId,
        }),
      ]);
    } finally {
      db.dispose();
    }
    manager.libraryChanged();
    return downloadId;
  }

  Future<void> toContinuousEnd(WidgetTester tester) async {
    final position = h.logic().scrollController.position;
    for (int i = 0; i < 120 && position.extentAfter > 0; i++) {
      await h.scroll(tester, 250);
    }
    await h.settle(tester);
    expect(position.extentAfter, 0);
  }

  Future<void> pullSheet(WidgetTester tester, double distance) async {
    final gesture = await tester.startGesture(const Offset(250, 700));
    final step = distance / 20;
    for (int i = 0; i < 20; i++) {
      await gesture.moveBy(
        Offset(0, -step),
        timeStamp: Duration(milliseconds: 50 * (i + 1)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await gesture.moveBy(
      Offset.zero,
      timeStamp: const Duration(milliseconds: 1500),
    );
    await gesture.up(timeStamp: const Duration(milliseconds: 1600));
    await h.settle(tester);
  }

  // =========================================================================
  // 1. 进度与已读
  // =========================================================================
  group('1. progress and read status', () {
    testWidgets(
      'baseline: two-page mode (LTR & RTL) with only one half of last spread loaded does not mark finished',
      (tester) async {
        for (final mode in ['5', '6']) {
          appdata.settings[9] = mode;
          final d = comic('twopage_$mode', '双页测试 $mode', [4]);
          // Hold page 4 (right in LTR, left in RTL) so only page 3 is shown on last spread
          FakeImage.hold('${d.id}/1/4');
          await h.open(tester, d, ep: 1, page: 1);
          await h.flingPage(tester, mode, forward: true); // pages 3 & 4
          await h.flingPage(tester, mode, forward: true); // NextBookView
          expect(find.text('接着看'), findsOneWidget);
          expect(
            find.text('最后一页没有显示出来, 这本还没有记为看完'),
            findsOneWidget,
          );
          expect(h.logic().hasSeenEnd, isFalse);

          // Turn back to last spread -> progress unchanged
          await h.flingPage(tester, mode, forward: false);
          expect(find.text('接着看'), findsNothing);
          await h.close(tester);

          h.expectDb(
            d,
            ep: 1,
            page: 3,
            maxPage: 4,
            readEpisode: {1},
            reason: 'mode $mode: 双页末屏仅加载一张时不能记成看完',
          );
          FakeImage.reset();
        }
      },
    );

    testWidgets(
      'baseline: continuous mode does not mark finished when last page only peeks into bottom half, and marks finished at bottom',
      (tester) async {
        appdata.settings[9] = '4';
        final d = comic('cont_normal', '普通连续漫', [3]);
        await h.open(tester, d);
        // Each 10x14 image at width 500 is 700px tall -> total 2100px, viewport 900px.
        // Scroll 800px: top is page 2 (700..1400), page 3 (1400..2100) only shows top 300px.
        await h.scroll(tester, 400);
        await h.scroll(tester, 400);
        await h.settle(tester);
        expect(h.logic().hasSeenEnd, isFalse);
        expect(h.readDb(d.id)!.ep, 1);
        expect(h.readDb(d.id)!.page, lessThan(3));

        // Now scroll all the way to bottom -> properly marked finished.
        await toContinuousEnd(tester);
        expect(h.logic().hasSeenEnd, isTrue);
        await h.close(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1});
      },
    );

    testWidgets(
      'BUG #2 (Rule 1): continuous mode must not mark comic finished when tall last page only shows its top half',
      (tester) async {
        appdata.settings[9] = '4';
        // Tall webtoon-style pages: 10x40 -> at width 500, each image is 2000px tall
        // while the viewport is 900px tall.
        await h.usePicture(tester, 10, 40);
        final d = comic('tall_last', '长条漫末页半屏', [2]);
        await h.open(tester, d);

        // Scroll past page 1 (2000px) so only the top half of page 2 is visible
        // and > 900px of page 2 is still below the viewport.
        final pos = h.logic().scrollController.position;
        for (int i = 0; i < 12 && pos.pixels < 2050; i++) {
          await h.scroll(tester, 200);
        }
        await h.settle(tester);
        expect(pos.pixels, greaterThanOrEqualTo(2000));
        expect(
          pos.extentAfter,
          greaterThan(500),
          reason: '末页下方仍有大半内容未滚入屏幕',
        );

        expect(
          h.logic().hasSeenEnd,
          isFalse,
          reason: '长图末页仅看到上半部分、尚未滚到底部时，hasSeenEnd 不能为 true',
        );
        await h.close(tester);
        final snap = h.readDb(d.id)!;
        expect(
          (snap.ep, snap.page),
          isNot((0, 0)),
          reason: '末页仅显示一半就退出，不能记成看完 (0, 0)',
        );
      },
    );

    testWidgets(
      'baseline: finished chaptered vol 1 is treated as read and not re-recommended after vol 2',
      (tester) async {
        appdata.settings[9] = '1';
        final v1 = comic(
          'ep_v1',
          '光影物语 第1卷',
          [2, 2],
          initialEp: 0,
          initialPage: 0,
          initialRead: {1, 2},
          initialMaxPage: 2,
        );
        final v2 = comic('ep_v2', '光影物语 第2卷', [2]);
        addDownload(v1.id, v1.comicTitle, chapters: [1, 2], pages: 2);
        addDownload(v2.id, v2.comicTitle, chapters: [1], pages: 2);

        await h.open(tester, v2, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('接着看'), findsOneWidget);
        expect(find.textContaining('光影物语 第1卷'), findsNothing);
        expect(find.text('没有找到下一本'), findsOneWidget);
        await h.close(tester);
      },
    );

    testWidgets(
      'BUG #3a: finished no-chapter vol 1 must be recognized as read and not re-recommended as unread',
      (tester) async {
        appdata.settings[9] = '1';
        // Read no-chapter vol 1 completely to its last page (page 3/3)
        final v1 = comic('noep_v1', '星河短篇 第1卷', [3], chapters: false);
        final v2 = comic('noep_v2', '星河短篇 第2卷', [2], chapters: false);
        addDownload(v1.id, v1.comicTitle, pages: 3);
        addDownload(v2.id, v2.comicTitle, pages: 2);

        await h.open(tester, v1, ep: 1, page: 1);
        await h.flingPage(tester, '1', forward: true); // page 2
        await h.flingPage(tester, '1', forward: true); // page 3 (last)
        await h.close(tester);
        // Verify real history saved by reader for finished no-chapter comic
        h.expectDb(v1, ep: 1, page: 3, maxPage: 3, readEpisode: {1});

        // Now finish vol 2 and open NextBookView
        await h.open(tester, v2, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('接着看'), findsOneWidget);
        expect(
          find.textContaining('星河短篇 第1卷'),
          findsNothing,
          reason: '无章节第1卷已看完末页，看完第2卷后不应被当成未读前卷再次推荐',
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'BUG #3b (Rule 1): glancing only at ch1 page 1 of a multi-chapter vol 1 must not mark it as read/finished',
      (tester) async {
        appdata.settings[9] = '1';
        // Vol 1 has 2 chapters; user only opened ch1 page 1 and immediately closed.
        final v1 = comic('p1_v1', '风铃记 第1卷', [3, 3]);
        final v2 = comic('p1_v2', '风铃记 第2卷', [2]);
        addDownload(v1.id, v1.comicTitle, chapters: [1, 2], pages: 3);
        addDownload(v2.id, v2.comicTitle, chapters: [1], pages: 2);

        await h.open(tester, v1, ep: 1, page: 1);
        await h.close(tester);
        // Reader saved (0, 0) with readEpisode={1} even though ch1 p2..3 and ch2 were never seen!
        h.expectDb(v1, ep: 0, page: 0, maxPage: 3, readEpisode: {1});

        // Put v1 in same folder as v2 as well so we can inspect its status/recommendation
        await h.open(tester, v2, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('接着看'), findsOneWidget);
        expect(
          find.textContaining('风铃记 第1卷'),
          findsOneWidget,
          reason: '第1卷有2话且仅看过第1话第1页，不应被误判为「看过」并从前卷未读推荐里剔除',
        );
        expect(find.textContaining('看过'), findsNothing);
        await h.close(tester);
      },
    );
  });

  // =========================================================================
  // 2. 打开下一本
  // =========================================================================
  group('2. opening the next book', () {
    testWidgets(
      'baseline: double-tap only loads once, failure stays on current book, and staying opens next cleanly',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('open_cur', '开书测试 第1卷', [2]);
        comic('open_next', '开书测试 第2卷', [2], withHistory: false);
        comicPages.remove('open_next/c1');
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('open_next', '开书测试 第2卷'));

        loadInfoGate = Completer<void>();
        loadInfoError = 'server busy';

        await h.open(tester, cur, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        // Double tap primary button while load is in flight -> only 1 load call
        await tester.tap(find.text('看下一本'));
        await tester.pump();
        await tester.tap(find.byType(FilledButton));
        await tester.pump();
        expect(loadInfoCalls, 1, reason: '连点两下不得重复发起加载');

        // Fail the load -> stays on current book and can flip back to page 2
        loadInfoGate!.complete();
        await h.waitForAsyncIo(tester);
        expect(find.textContaining('打开失败'), findsOneWidget);
        expect(h.logic().data.id, cur.id);

        await h.flingPage(tester, '1', forward: false);
        expect(find.text('接着看'), findsNothing);
        expect(h.position(), (1, 2));

        // Return to NextBookView and succeed while staying on the page
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);
        loadInfoError = null;
        loadInfoGate = Completer<void>();
        await tester.tap(find.text('看下一本'));
        await tester.pump();
        loadInfoGate!.complete();
        await h.waitForAsyncIo(tester);

        expect(h.logic().data.id, 'open_next');
        await h.close(tester, allowImageError: true);
      },
    );

    testWidgets(
      'baseline: exiting after opening next book restores fullscreen and stops volume listener',
      (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[7] = '1';
        final fullScreenCalls = <Object?>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('pica_comic/full_screen'),
          (call) async {
            fullScreenCalls.add(call.arguments);
            return null;
          },
        );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            const MethodChannel('pica_comic/full_screen'),
            null,
          );
        });
        final wf = StateController.put(WindowFrameController());
        addTearDown(wf.dispose);

        final cur = comic('res_cur', '恢复测试 第1卷', [2]);
        final nxt = comic('res_next', '恢复测试 第2卷', [2]);
        addDownload(cur.id, cur.comicTitle, pages: 2);
        addDownload(nxt.id, nxt.comicTitle, pages: 2);

        await h.open(tester, cur, ep: 1, page: 2);
        h.logic().fullscreen();
        expect(h.logic().isFullScreen, isTrue);
        expect(fullScreenCalls, [true]);

        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);
        await tester.tap(find.text('看下一本'));
        await h.waitForAsyncIo(tester);

        // Next book inherited fullscreen without exiting it during replacement
        expect(h.logic().data.id, nxt.id);
        expect(h.logic().isFullScreen, isTrue);
        expect(h.logic().listenVolume, isNotNull);
        expect(fullScreenCalls, [true]);

        // Popping next book restores fullscreen back to false
        App.navigatorKey.currentState!.pop();
        await h.settle(tester);
        expect(fullScreenCalls, [true, false]);
        expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 3));
      },
    );

    testWidgets(
      'BUG #4: dismissing NextBookSheet while next book is loading must cancel switching to next book',
      (tester) async {
        appdata.settings[9] = '4';
        final cur = comic('cancel_cur', '取消换书 第1卷', [3]);
        comic('cancel_next', '取消换书 第2卷', [2], withHistory: false);
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('cancel_next', '取消换书 第2卷'));

        loadInfoGate = Completer<void>();

        await h.open(tester, cur);
        await toContinuousEnd(tester);
        await pullSheet(tester, 300);
        expect(h.logic().isAtNextBook, isTrue);

        // Tap "看下一本" to start async loadComicInfo
        await tester.tap(find.text('看下一本'));
        await tester.pump();
        expect(loadInfoCalls, 1);

        // User immediately changes mind and dismisses NextBookSheet (arrow up / scroll up)
        h.logic().jumpToLastPage();
        await tester.pump(const Duration(milliseconds: 50));
        expect(h.logic().isAtNextBook, isFalse);

        // Async load finishes while sheet hide animation is still running (mounted == true)
        loadInfoGate!.complete();
        await h.waitForAsyncIo(tester);

        expect(
          h.logic().data.id,
          cur.id,
          reason: '用户已收回接着看页回到当前漫画，延迟返回的加载不得强行切到下一本',
        );
        await h.close(tester);
      },
    );
  });

  // =========================================================================
  // 3. 移动收藏
  // =========================================================================
  group('3. moving favorites', () {
    testWidgets(
      'baseline: moveComic sets WebDAV pending flag on success and rolls back if folder is deleted or renamed mid-way',
      (tester) async {
        appdata.settings[9] = '1';
        // Configure an unreachable WebDAV URL to observe pending marker without real network
        appdata.settings[45] = 'http://127.0.0.1:1;user;pass;/backup/';
        Webdav.reset();
        expect(Webdav.state.pending, isFalse);

        final cur = comic('mv_base', '移动基线', [2]);
        favorites.createFolder('待看');
        favorites.createFolder('已看');
        favorites.createFolder('临时夹');
        favorites.addComic('待看', fav(cur.id, cur.comicTitle));
        Webdav.state
          ..pending = false
          ..save();

        await h.open(tester, cur, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        // Open move sheet, then delete target folder "临时夹" mid-way before tapping it
        await tester.tap(find.text('移动收藏'));
        await h.settle(tester);
        favorites.deleteFolder('临时夹');
        await tester.tap(find.text('临时夹').last);
        await h.settle(tester);

        expect(favorites.comicExists('待看', cur.id, favType.key), isTrue);
        expect(find.textContaining('移动失败'), findsOneWidget);
        expect(
          Webdav.state.pending,
          isFalse,
          reason: '移动失败时不应误标待上传',
        );

        // Now move to valid folder "已看" -> succeeds and marks pending=true
        await tester.tap(find.text('移动收藏'));
        await h.settle(tester);
        await tester.tap(find.text('已看').last);
        await h.settle(tester);

        expect(favorites.comicExists('待看', cur.id, favType.key), isFalse);
        expect(favorites.comicExists('已看', cur.id, favType.key), isTrue);
        expect(
          Webdav.state.pending,
          isTrue,
          reason: '移动收藏成功后必须记上 WebDAV 待上传标记',
        );
        await h.close(tester);
      },
    );

    test(
      'BUG #1 (Rule 2): moveComic with case-only folder name difference must not silently delete the favorite',
      () {
        favorites.createFolder('Read');
        favorites.addComic('Read', fav('case_loss', '大小写防丢测试'));
        expect(favorites.comicExists('Read', 'case_loss', favType.key), isTrue);

        // SQLite treats ASCII table names case-insensitively ("Read" == "read").
        favorites.moveComic('Read', 'read', 'case_loss', favType);

        expect(
          favorites.comicExists('Read', 'case_loss', favType.key),
          isTrue,
          reason: '源和目标收藏夹仅大小写不同时指向同一张表，绝不能把原收藏直接删丢',
        );
      },
    );
  });

  // =========================================================================
  // 4. 删除下载
  // =========================================================================
  group('4. deleting downloads', () {
    testWidgets(
      'baseline: refuses deletion when the same comic is in download queue and leaves other downloads intact',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('dl_q', '队列中漫画', [2]);
        final other = comic('dl_other', '另一本漫画', [2]);
        final dlCurId = addDownload(cur.id, cur.comicTitle, pages: 2);
        final dlOtherId = addDownload(other.id, other.comicTitle, pages: 2);

        // Simulate the same comic currently queued for downloading extra chapters
        DownloadManager().downloading.addLast(
              _StubDownloadingItem(dlCurId),
            );

        await h.open(tester, cur, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        await tester.tap(find.text('删除下载'));
        await h.settle(tester);
        await tester.tap(find.text('确认'));
        await h.waitForAsyncIo(tester);

        expect(find.textContaining('正在下载'), findsOneWidget);
        expect(DownloadManager().isExists(dlCurId), isTrue);
        expect(DownloadManager().isExists(dlOtherId), isTrue);
        await h.close(tester);
      },
    );
  });

  // =========================================================================
  // 5. 找下一本
  // =========================================================================
  group('5. finding the next book', () {
    testWidgets(
      'baseline: orders vol 2 before vol 10, handles 上/中/下, titles with numbers, isolates sources, and handles closing during author search',
      (tester) async {
        appdata.settings[9] = '1';
        // 5a: 第2卷 -> 第10卷, plus different source with same title excluded
        final v1 = comic('s_v1', '86-不存在的战区- 第1卷', [2], author: '作者A');
        addDownload(v1.id, v1.comicTitle, author: '作者A');
        addDownload('s_v10', '86-不存在的战区- 第10卷', author: '作者A');
        addDownload('s_v2', '86-不存在的战区- 第2卷', author: '作者A');
        addDownload(
          's_other_src',
          '86-不存在的战区- 第2卷',
          author: '别的作者',
          source: _otherSrcKey,
        );

        authorGate = Completer<void>();
        await h.open(tester, v1, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('86-不存在的战区- 第2卷'), findsOneWidget);
        expect(find.text('86-不存在的战区- 第10卷'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('86-不存在的战区- 第2卷')).dy,
          lessThan(tester.getTopLeft(find.text('86-不存在的战区- 第10卷')).dy),
          reason: '第2卷应排在第10卷前面',
        );

        // Close reader while author search is still pending, then complete late
        await h.close(tester);
        authorResults = [
          const CustomComic('晚到结果', '作者A', '', 'late_1', [], '', _srcKey),
        ];
        authorGate!.complete();
        await tester.pump();
        expect(tester.takeException(), isNull);

        // 5b: pure 上/中/下
        final shang = comic('u_1', '山海经 上', [2]);
        addDownload('u_1', '山海经 上');
        addDownload('u_3', '山海经 下');
        addDownload('u_2', '山海经 中');
        await h.open(tester, shang, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);
        expect(
          tester.getTopLeft(find.text('山海经 中')).dy,
          lessThan(tester.getTopLeft(find.text('山海经 下')).dy),
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'baseline: 2000 favorites load cleanly without throwing or recommending self',
      (tester) async {
        appdata.settings[9] = '1';
        favorites.createFolder('大收藏夹');
        final cur = comic('bulk_0', '大夹当前本', [2]);
        final db = sqlite3.open('${App.dataPath}/local_favorite.db');
        try {
          db.execute('BEGIN IMMEDIATE;');
          final stmt = db.prepare(
            'INSERT INTO "大收藏夹" (target, name, author, type, tags, cover_path, time, display_order) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?);',
          );
          try {
            for (int i = 0; i < 2000; i++) {
              stmt.execute([
                'bulk_$i',
                i == 0 ? '大夹当前本' : '批量漫画 $i',
                '',
                favType.key,
                '',
                '',
                '2026-01-01 00:00:00',
                i,
              ]);
            }
          } finally {
            stmt.dispose();
          }
          db.execute('COMMIT;');
        } finally {
          db.dispose();
        }

        await h.open(tester, cur, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester, rounds: 10);

        expect(find.text('接着看'), findsOneWidget);
        expect(find.text('大夹当前本'), findsNothing);
        expect(find.text('批量漫画 1'), findsOneWidget);
        await h.close(tester);
      },
    );

    testWidgets(
      'BUG #5: series volume with explicit number + 上/下 (e.g. 第1卷 上 -> 第1卷 下) must not drop 下 as duplicate edition',
      (tester) async {
        appdata.settings[9] = '1';
        final part1 = comic('vol1_up', '苍穹物语 第1卷 上', [2]);
        addDownload('vol1_up', '苍穹物语 第1卷 上');
        addDownload('vol1_down', '苍穹物语 第1卷 下');

        await h.open(tester, part1, ep: 1, page: 2);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('接着看'), findsOneWidget);
        expect(
          find.text('苍穹物语 第1卷 下'),
          findsOneWidget,
          reason: '看完《苍穹物语 第1卷 上》后应将《苍穹物语 第1卷 下》作为同系列下一本推荐，不能当成同一卷的重复版本过滤掉',
        );
        await h.close(tester);
      },
    );
  });

  // =========================================================================
  // 6. 接上别的功能
  // =========================================================================
  group('6. integration with auto-scroll, rotation, and toolbar', () {
    testWidgets(
      'baseline: backgrounding during auto-scroll 3-8s wait cancels opening NextBookSheet',
      (tester) async {
        appdata.settings[9] = '4';
        final d = comic('bg_wait', '后台取消测试', [3]);
        await h.open(tester, d);
        h.logic().toggleAutoScroll();
        for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(h.logic().autoScrolling, isFalse);

        // App goes to background during the 3-8s wait
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump(const Duration(seconds: 10));
        expect(h.logic().isAtNextBook, isFalse);
        expect(find.text('接着看'), findsNothing);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await h.close(tester);
      },
    );

    testWidgets(
      'BUG #6: rotating screen during auto-scroll 3-8s wait must cancel auto-opening NextBookSheet',
      (tester) async {
        appdata.settings[9] = '4';
        final d = comic('rot_wait', '转屏取消测试', [3]);
        await h.open(tester, d, size: const Size(900, 500));
        h.logic().toggleAutoScroll();
        for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(h.logic().autoScrolling, isFalse);
        expect(h.logic().isAtNextBook, isFalse);

        // User rotates phone from landscape to portrait 1 second into the wait
        await tester.pump(const Duration(seconds: 1));
        await tester.binding.setSurfaceSize(const Size(500, 900));
        tester.view.physicalSize = const Size(500, 900);
        await tester.pump();

        // Wait past the 3-8s window
        await tester.pump(const Duration(seconds: 10));
        await h.settle(tester);

        expect(
          h.logic().isAtNextBook,
          isFalse,
          reason: '自动滚动到末尾后的 3~8 秒等待期内转屏，应取消自动展开接着看页',
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'baseline: RTL, vertical paged, and reversed two-page modes enter and leave NextBookView in the right direction',
      (tester) async {
        for (final mode in ['2', '3', '5', '6']) {
          appdata.settings[9] = mode;
          final d = comic('dir_$mode', '方向测试 $mode', [2]);
          await h.open(tester, d, ep: 1, page: 2);
          await h.flingPage(tester, mode, forward: true);
          expect(h.logic().isAtNextBook, isTrue, reason: 'mode $mode forward');
          expect(find.text('接着看'), findsOneWidget);
          await h.flingPage(tester, mode, forward: false);
          expect(h.logic().isAtNextBook, isFalse, reason: 'mode $mode back');
          expect(find.text('接着看'), findsNothing);
          await h.close(tester);
        }
      },
    );

    testWidgets(
      'baseline: jumping to page 1 via slider from paged NextBookView leaves NextBookView cleanly',
      (tester) async {
        appdata.settings[9] = '1';
        final d = comic('jmp_paged', '分页跳页测试', [3]);
        await h.open(tester, d, ep: 1, page: 3);
        await h.flingPage(tester, '1', forward: true);
        expect(h.logic().isAtNextBook, isTrue);

        h.logic().jumpToPage(1, true);
        await h.settle(tester);
        expect(h.logic().isAtNextBook, isFalse);
        expect(find.text('接着看'), findsNothing);
        expect(h.position(), (1, 1));
        await h.close(tester);
      },
    );

    testWidgets(
      'BUG #7: jumping to page 1 via jumpToPage while continuous NextBookSheet is open must dismiss the sheet',
      (tester) async {
        appdata.settings[9] = '4';
        final d = comic('jmp_cont', '连续跳页测试', [3]);
        await h.open(tester, d);
        await toContinuousEnd(tester);
        await pullSheet(tester, 300);
        expect(h.logic().isAtNextBook, isTrue);

        // User opens toolbar and drags slider back to page 1
        h.logic().jumpToPage(1, true);
        await h.settle(tester);

        expect(
          h.logic().isAtNextBook,
          isFalse,
          reason: '连续模式下展开接着看页后通过进度条跳回第1页，必须收起接着看页，不能继续遮死屏幕',
        );
        expect(find.text('接着看'), findsNothing);
        await h.close(tester);
      },
    );
  });

  // =========================================================================
  // 7. 断网推荐专项复核 (97a6285b)
  // =========================================================================
  group('7. offline recommendation pre-review (97a6285b)', () {
    test(
      'baseline: HTTP 404/500/401 responses via AppHttpAdapter are not mistaken for offline and leave no history or favorite changes',
      () async {
        final prevOverrides = HttpOverrides.current;
        final prevProxy = appdata.settings[8];
        final prevHostProxy = appdata.settings[58];
        appdata.settings[8] = '';
        appdata.settings[58] = '0';
        HttpOverrides.global = null;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          appdata.settings[8] = prevProxy;
          appdata.settings[58] = prevHostProxy;
          HttpOverrides.global = prevOverrides;
          await server.close(force: true);
        });

        var statusCode = 404;
        server.listen((req) async {
          req.response.statusCode = statusCode;
          req.response.write('error $statusCode');
          await req.response.close();
        });

        for (final code in [404, 500, 401]) {
          statusCode = code;
          for (final folder in favorites.folderNames.toList()) {
            favorites.deleteFolder(folder);
          }
          final existing = DownloadManager().getAll();
          if (existing.isNotEmpty) {
            await DownloadManager().delete(existing.map((e) => e.id).toList());
          }
          DownloadManager().libraryChanged();

          final cur = comic('http_cur_$code', '状态码测试当前 $code', [1]);
          favorites.createFolder('追更');
          favorites.addComic('追更', fav(cur.id, cur.comicTitle));
          favorites.addComic('追更', fav('http_on_$code', '在线下架本 $code'));
          favorites.addComic('追更', fav('http_loc_$code', '本地已下本 $code'));
          addDownload('http_loc_$code', '本地已下本 $code', pages: 1);

          customLoadComicInfo = (id) async {
            final dio = logDio(BaseOptions(
              connectTimeout: const Duration(seconds: 3),
              receiveTimeout: const Duration(seconds: 3),
            ));
            try {
              await dio.get<String>(
                'http://${server.address.address}:${server.port}/comic/$id',
              );
              return const Res.error('unexpected ok');
            } catch (e) {
              return Res.error(e.toString());
            } finally {
              dio.close(force: true);
            }
          };

          final finder = NextBookFinder(cur);
          await finder.loadLocal();
          finder.close();

          expect(
            finder.isOffline,
            isFalse,
            reason: '服务器返回 HTTP $code 是有网响应，不能误判为没有网络',
          );
          expect(
            finder.books.map((e) => e.title).toList(),
            ['在线下架本 $code', '本地已下本 $code'],
            reason: 'HTTP $code 时推荐顺序应与以前一致',
          );
          expect(h.readDb('http_on_$code'), isNull);
          expect(
            favorites.foldersOf('http_on_$code', favType),
            ['追更'],
          );
        }
      },
    );

    testWidgets(
      'baseline: flipping back, moving favorite, and deleting download during the 5s wait do not throw or touch wrong book',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('wait_cur', '等待测试当前本', [2]);
        addDownload(cur.id, cur.comicTitle, pages: 2);
        addDownload('wait_loc', '等待测试本地本', pages: 2);
        favorites.createFolder('待看');
        favorites.createFolder('已归档');
        favorites.addComic('待看', fav(cur.id, cur.comicTitle));
        favorites.addComic('待看', fav('wait_on', '等待测试在线本'));
        favorites.addComic('待看', fav('wait_loc', '等待测试本地本'));

        loadInfoGate = Completer<void>();
        loadInfoError = 'no connection';

        await h.open(tester, cur, ep: 1, page: 2);
        await tester.pump(const Duration(milliseconds: 200));

        // Flip into NextBookView while the 5s connectivity check is still waiting
        await h.flingPage(tester, '1', forward: true);
        expect(find.text('接着看'), findsOneWidget);
        expect(h.logic().nextBook.isLoading, isTrue);

        // 1) Flip back to page 2 and return to NextBookView during the wait
        await h.flingPage(tester, '1', forward: false);
        expect(h.position(), (1, 2));
        await h.flingPage(tester, '1', forward: true);
        expect(find.text('接着看'), findsOneWidget);

        // 2) Move favorite of current book during the wait
        await tester.tap(find.text('移动收藏'));
        await h.settle(tester);
        await tester.tap(find.text('已归档').last);
        await h.settle(tester);
        expect(favorites.comicExists('待看', cur.id, favType.key), isFalse);
        expect(favorites.comicExists('已归档', cur.id, favType.key), isTrue);
        expect(favorites.comicExists('待看', 'wait_on', favType.key), isTrue);
        expect(favorites.comicExists('待看', 'wait_loc', favType.key), isTrue);

        // 3) Delete download of current book during the wait
        await tester.tap(find.text('删除下载'));
        await h.settle(tester);
        await tester.tap(find.text('确认'));
        await h.waitForAsyncIo(tester);
        expect(DownloadManager().isExists(cur.downloadId), isFalse);
        expect(DownloadManager().isExists('$_srcKey-wait_loc'), isTrue);

        // Complete the offline check cleanly before closing
        loadInfoGate!.complete();
        await h.waitForAsyncIo(tester);
        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['等待测试本地本'],
        );
        expect(tester.takeException(), isNull);
        await h.close(tester);
      },
    );

    testWidgets(
      'OFFLINE BUG #1: unlogged-in Picacg favorite must not be mistaken for offline and hide online recommendations',
      (tester) async {
        appdata.settings[9] = '1';
        final prevToken = picacg.data['token'];
        picacg.data['token'] = '';
        addTearDown(() => picacg.data['token'] = prevToken);

        final cur = comic('login_cur', '登录检查当前本', [1]);
        favorites.createFolder('混源夹');
        favorites.addComic('混源夹', fav(cur.id, cur.comicTitle));
        // First candidate is a real Picacg favorite while Picacg is logged out
        favorites.addComic(
          '混源夹',
          fav(
            'pica_need_login',
            '哔咔未登录本',
            type: FavoriteType.picacg,
          ),
        );
        // Second candidate is another online source that works fine
        comic('other_online', '其它在线本', [1], withHistory: false);
        favorites.addComic('混源夹', fav('other_online', '其它在线本'));
        // Third candidate is a downloaded comic
        favorites.addComic('混源夹', fav('local_fallback', '本地兜底本'));
        addDownload('local_fallback', '本地兜底本', pages: 1);

        await h.open(tester, cur, ep: 1, page: 1);
        await h.waitForAsyncIo(tester, rounds: 10);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester, rounds: 10);

        expect(find.text('接着看'), findsOneWidget);
        expect(
          find.text('没有网络, 只显示已下载的'),
          findsNothing,
          reason: '哔咔未登录时未发起请求直接返回“未登录”，不能误当成没网而把在线推荐藏掉',
        );
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['哔咔未登录本', '其它在线本', '本地兜底本'],
          reason: '有网但需要登录时推荐顺序应保持不变',
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'OFFLINE BUG #2: offline primary button must open cleanly when the downloaded book only downloaded later chapters',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('part_cur', '部分下载当前本', [1]);
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('part_online', '未下载在线本'));
        favorites.addComic('追更', fav('part_dl', '只下了第2话的本'));

        // Multi-chapter comic with 2 chapters where ONLY chapter 2 is downloaded
        final manager = DownloadManager();
        const comicId = 'part_dl';
        const dlId = '$_srcKey-$comicId';
        const dirName = '${_srcKey}_$comicId';
        final dir = Directory('${manager.path}/$dirName')
          ..createSync(recursive: true);
        File('${dir.path}/cover.jpg').writeAsBytesSync(kTinyPngBytes);
        final ep2Dir = Directory('${dir.path}/2')..createSync(recursive: true);
        File('${ep2Dir.path}/0.png').writeAsBytesSync(kTinyPngBytes);
        final db = sqlite3.open('${manager.path}/download.db');
        try {
          db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
            dlId,
            '只下了第2话的本',
            '',
            ++dlSeq,
            dirName,
            1,
            jsonEncode({
              'comicSize': 1.0,
              'downloadedEps': [1], // 0-based -> only chapter 2 downloaded!
              'chapters': {'c1': '第1话', 'c2': '第2话'},
              'id': dlId,
              'name': '只下了第2话的本',
              'subTitle': '',
              'tags': <String>[],
              'sourceKey': _srcKey,
              'sourceName': 'ReviewSrc',
              'cover': '',
              'comicId': comicId,
            }),
          ]);
        } finally {
          db.dispose();
        }
        manager.libraryChanged();

        loadInfoError = 'no connection';

        await h.open(tester, cur, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(find.text('只下了第2话的本'), findsOneWidget);

        // Tap primary button while offline -> must open the downloaded chapter,
        // NOT fail with a full-screen network error trying to load chapter 1!
        await tester.tap(find.text('看下一本'));
        await h.waitForAsyncIo(tester);
        expect(h.logic().data.id, comicId);
        expect(
          h.logic().errorMessage,
          isNull,
          reason: '没网时点主按钮应直接打开已下载章节，不能因第1话未下载而落入全屏错误页',
        );
        expect(find.byIcon(Icons.error_outline), findsNothing);
        await h.close(tester);
      },
    );

    testWidgets(
      'OFFLINE BUG #3: exiting reader during the 5s connectivity wait must cancel pending timeout timer',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('exit5_cur', '5秒内退出当前本', [1]);
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('exit5_online', '5秒内退出在线本'));
        favorites.addComic('追更', fav('exit5_loc', '5秒内退出本地本'));
        addDownload('exit5_loc', '5秒内退出本地本', pages: 1);

        loadInfoGate = Completer<void>();
        addTearDown(() {
          if (!loadInfoGate!.isCompleted) loadInfoGate!.complete();
        });

        await h.open(tester, cur, ep: 1, page: 1);
        // Last page is shown -> loadLocal() starts 5s _canConnect timer
        await tester.pump(const Duration(milliseconds: 500));
        expect(loadInfoCalls, 1);

        // User exits the reader 0.5s into the 5s wait and unmounts the widget tree
        App.navigatorKey.currentState!.pop();
        await h.settle(tester);
        expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        // When this test returns, Flutter verifies no pending timers remain.
        // Because _canConnect's 5s timeout timer is never cancelled by close(),
        // this fails with "A Timer is still pending even after the widget tree was disposed".
      },
    );

    testWidgets(
      'a comic last read in a chapter which is not downloaded waits for the network',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('seen_cur', '进度测试当前本', [1]);
        // Stopped in chapter 1, only chapter 2 is downloaded
        final seen = comic('seen_dl', '停在第1话的本', [3, 1],
            initialEp: 1, initialPage: 2, initialRead: {1});
        addDownload(seen.id, seen.comicTitle, chapters: [2]);
        addDownload('seen_loc', '进度测试本地本', pages: 1);
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav(seen.id, seen.comicTitle));
        favorites.addComic('追更', fav('seen_loc', '进度测试本地本'));
        final pages = Map.of(comicPages);
        comicPages.clear();

        await h.open(tester, cur, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);
        final finder = h.logic().nextBook;
        List<String> titles(List<NextBook> books) =>
            [for (final book in books) book.title];

        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(titles(finder.books), ['进度测试本地本']);
        expect(titles(finder.downloaded), ['进度测试本地本']);

        comicPages.addAll(pages);
        await tester.tap(find.text('重试'));
        await h.waitForAsyncIo(tester);
        expect(titles(finder.books), ['进度测试本地本', '停在第1话的本']);
        expect(titles(finder.downloaded), ['进度测试本地本']);
        await h.close(tester);
        final row = h.readDb(seen.id)!;
        expect((row.ep, row.page), (1, 2));
      },
    );

    testWidgets(
      'recheck 1a: when all non-local candidates cannot be probed, treat as online',
      (tester) async {
        appdata.settings[9] = '1';
        final prevToken = picacg.data['token'];
        picacg.data['token'] = '';
        addTearDown(() => picacg.data['token'] = prevToken);

        final cur1 = comic('unp_cur', '全不可探当前本', [1]);
        favorites.createFolder('夹1');
        favorites.addComic('夹1', fav(cur1.id, cur1.comicTitle));
        favorites.addComic(
          '夹1',
          fav('pica_only', '唯一哔咔本', type: FavoriteType.picacg),
        );
        favorites.addComic('夹1', fav('unp_loc', '全不可探本地本'));
        addDownload('unp_loc', '全不可探本地本', pages: 1);

        await h.open(tester, cur1, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);
        expect(find.text('没有网络, 只显示已下载的'), findsNothing);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['唯一哔咔本', '全不可探本地本'],
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'recheck 1b: retry rotates across sources without stalling or dropping hidden books',
      (tester) async {
        appdata.settings[9] = '1';
        final prevToken = picacg.data['token'];
        picacg.data['token'] = '';
        addTearDown(() => picacg.data['token'] = prevToken);

        final cur2 = comic('rot_cur', '多源轮换当前本', [1]);
        favorites.createFolder('夹2');
        favorites.addComic('夹2', fav(cur2.id, cur2.comicTitle));
        favorites.addComic(
          '夹2',
          fav('pica_rot', '轮换哔咔本', type: FavoriteType.picacg),
        );
        favorites.addComic('夹2', fav('srcA_rot', '源A本'));
        favorites.addComic(
          '夹2',
          fav('srcB_rot', '源B本', type: FavoriteType(_otherSrcKey.hashCode)),
        );
        favorites.addComic('夹2', fav('rot_loc', '轮换本地本'));
        addDownload('rot_loc', '轮换本地本', pages: 1);

        final probedSources = <String>[];
        customLoadComicInfo = (id) async {
          probedSources.add(_srcKey);
          return const Res.error('srcA offline');
        };
        otherLoadComicInfo = (id) async {
          probedSources.add(_otherSrcKey);
          return Res(ComicInfoData(
            '源B本',
            '',
            '',
            '',
            {},
            null,
            null,
            null,
            0,
            null,
            _otherSrcKey,
            id,
          ));
        };

        await h.open(tester, cur2, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(probedSources, [_srcKey]);
        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['轮换本地本'],
        );

        await tester.tap(find.text('重试'));
        await h.waitForAsyncIo(tester);
        expect(probedSources, [_srcKey, _otherSrcKey]);
        expect(find.text('没有网络, 只显示已下载的'), findsNothing);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['轮换本地本', '轮换哔咔本', '源A本', '源B本'],
        );
        await h.close(tester);
      },
    );

    testWidgets(
      'recheck 2: partial downloads handle finished-reset, zero-eps, and non-consecutive chapters offline and online',
      (tester) async {
        appdata.settings[9] = '1';

        void writePartialDownload(
          String comicId,
          String title,
          List<int> allEps,
          List<int> downloadedZeroBased,
        ) {
          final manager = DownloadManager();
          final dlId = '$_srcKey-$comicId';
          final dirName = '${_srcKey}_$comicId';
          final dir = Directory('${manager.path}/$dirName')
            ..createSync(recursive: true);
          File('${dir.path}/cover.jpg').writeAsBytesSync(kTinyPngBytes);
          for (final z in downloadedZeroBased) {
            final epDir = Directory('${dir.path}/${z + 1}')
              ..createSync(recursive: true);
            File('${epDir.path}/0.png').writeAsBytesSync(kTinyPngBytes);
          }
          final db = sqlite3.open('${manager.path}/download.db');
          try {
            db.execute(
                'insert or replace into download values (?,?,?,?,?,?,?)', [
              dlId,
              title,
              '',
              ++dlSeq,
              dirName,
              1,
              jsonEncode({
                'comicSize': 1.0,
                'downloadedEps': downloadedZeroBased,
                'chapters': {for (final e in allEps) 'c$e': '第$e话'},
                'id': dlId,
                'name': title,
                'subTitle': '',
                'tags': <String>[],
                'sourceKey': _srcKey,
                'sourceName': 'ReviewSrc',
                'cover': '',
                'comicId': comicId,
              }),
            ]);
          } finally {
            db.dispose();
          }
          manager.libraryChanged();
        }

        final cur = comic('p2_cur', '分章复查当前本', [1]);
        // 1) Finished multi-chapter (position reset 0,0) with only ch2 downloaded -> hidden offline
        comic(
          'p2_fin_ch2',
          '看完仅下第2话',
          [1, 1],
          initialEp: 0,
          initialPage: 0,
          initialRead: {1, 2},
        );
        writePartialDownload('p2_fin_ch2', '看完仅下第2话', [1, 2], [1]);

        // 2) Zero chapters downloaded -> hidden offline
        comic('p2_zero', '零章已下本', [1, 1], withHistory: false);
        writePartialDownload('p2_zero', '零章已下本', [1, 2], []);

        // 3) Non-consecutive [ch3, ch5], never read -> offline opens ch3 page 1; online opens ch1 page 1
        comic('p2_gap', '不连续3和5话', [1, 1, 1, 1, 1], withHistory: false);
        writePartialDownload('p2_gap', '不连续3和5话', [1, 2, 3, 4, 5], [2, 4]);

        // 4) Finished multi-chapter (position reset 0,0) with ch1 downloaded -> opens ch1 offline
        comic(
          'p2_fin_ch1',
          '看完下了第1话',
          [1, 1],
          initialEp: 0,
          initialPage: 0,
          initialRead: {1, 2},
        );
        writePartialDownload('p2_fin_ch1', '看完下了第1话', [1, 2], [0]);

        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('p2_fin_ch2', '看完仅下第2话'));
        favorites.addComic('追更', fav('p2_zero', '零章已下本'));
        favorites.addComic('追更', fav('p2_gap', '不连续3和5话'));
        favorites.addComic('追更', fav('p2_fin_ch1', '看完下了第1话'));

        // Offline: only p2_gap (unread -> opens ch3) and p2_fin_ch1 (ch1 downloaded -> opens ch1) appear
        final savedPages = Map.of(comicPages);
        comicPages.clear();

        await h.open(tester, cur, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['不连续3和5话', '看完下了第1话'],
        );

        // Tap primary button (p2_gap) offline -> opens chapter 3 page 1 cleanly
        await tester.tap(find.text('看下一本'));
        await h.waitForAsyncIo(tester);
        expect(h.logic().data.id, 'p2_gap');
        expect(h.position(), (3, 1));
        expect(h.logic().errorMessage, isNull);
        await h.close(tester);

        // Online: exact same order as 6f467f42, and p2_gap (unread) opens ch1 if tapped online
        comicPages.addAll(savedPages);
        HistoryManager().remove('p2_gap');
        await h.open(tester, cur, ep: 1, page: 1);
        await h.waitForAsyncIo(tester);
        await h.flingPage(tester, '1', forward: true);
        await h.waitForAsyncIo(tester);

        expect(find.text('没有网络, 只显示已下载的'), findsNothing);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['零章已下本', '不连续3和5话', '看完仅下第2话', '看完下了第1话'],
        );
        // Online: tapping p2_gap requests chapter 1 (same as 6f467f42), not chapter 3
        comicPages.remove('p2_gap/c1');
        await tester.tap(find.text('不连续3和5话'));
        await h.waitForAsyncIo(tester);
        expect(h.logic().data.id, 'p2_gap');
        expect(h.logic().order, 1);
        await h.close(tester);
      },
    );

    testWidgets(
      'recheck 3: stale timed-out probe completing during retry does not alter new retry or closed finder',
      (tester) async {
        appdata.settings[9] = '1';
        final cur = comic('stale_cur', '晚回当前本', [1]);
        favorites.createFolder('追更');
        favorites.addComic('追更', fav(cur.id, cur.comicTitle));
        favorites.addComic('追更', fav('stale_on', '晚回在线本'));
        favorites.addComic('追更', fav('stale_loc', '晚回本地本'));
        addDownload('stale_loc', '晚回本地本', pages: 1);

        final gates = <Completer<void>>[];
        customLoadComicInfo = (id) async {
          final g = Completer<void>();
          gates.add(g);
          await g.future;
          // First probe eventually returns success, second probe fails
          if (gates.indexOf(g) == 0) {
            return Res(ComicInfoData(
              '晚回在线本',
              '',
              '',
              '',
              {},
              null,
              null,
              null,
              0,
              null,
              _srcKey,
              id,
            ));
          }
          return const Res.error('still offline');
        };
        addTearDown(() {
          for (final g in gates) {
            if (!g.isCompleted) g.complete();
          }
        });

        await h.open(tester, cur, ep: 1, page: 1);
        await tester.pump(const Duration(milliseconds: 100));
        expect(gates.length, 1);

        // Let the first probe time out at 5s -> offline list shown
        await tester.pump(const Duration(seconds: 6));
        await h.flingPage(tester, '1', forward: true);
        await h.settle(tester);
        expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['晚回本地本'],
        );

        // Double tap Retry -> only one new probe starts (gates.length == 2)
        await tester.tap(find.text('重试'));
        await tester.pump();
        expect(gates.length, 2);
        expect(h.logic().nextBook.isSearching, isTrue);

        // Stale first probe finishes late with success while second probe is still pending
        gates[0].complete();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          h.logic().nextBook.isOffline,
          isTrue,
          reason: '已超时的旧确认晚回来，不能提前把新的重试判成连上网',
        );
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['晚回本地本'],
        );

        // Complete second probe with error -> remains offline cleanly
        gates[1].complete();
        await h.settle(tester);
        expect(h.logic().nextBook.isOffline, isTrue);
        expect(
          h.logic().nextBook.books.map((e) => e.title).toList(),
          ['晚回本地本'],
        );
        await h.close(tester);
      },
    );
  });
}

class _ReviewComicData extends FakeReadingData {
  _ReviewComicData({
    required String id,
    required super.comicTitle,
    required List<int> lengths,
    required super.chapters,
    required this.sourceKeyValue,
    required this.favType,
    required this.histType,
    required this.author,
  }) : super(id, lengths) {
    historyModel = _ReviewHistoryModel(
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

class _ReviewHistoryModel with HistoryMixin {
  _ReviewHistoryModel({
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

class _StubDownloadingItem extends DownloadingItem {
  _StubDownloadingItem(String id)
      : super(() {}, () {}, () async {}, id, type: DownloadType.other);

  @override
  String get cover => '';

  @override
  Stream<DownloadProgress> downloadImage(String link) => const Stream.empty();

  @override
  Future<Map<int, List<String>>> getLinks() async => {};

  @override
  String get title => 'Stub';

  @override
  FutureOr<DownloadedItem> toDownloadedItem() =>
      throw UnimplementedError();

  @override
  Map<String, dynamic> toMap() => toBaseMap();
}
