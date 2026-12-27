import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/pair.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

const _key = 'nextmore';

/// More tests for the page shown after the end of a comic, see
/// `test/next/next_book_page_test.dart` for the agreed ones.
void main() {
  final h = ReaderTestHarness();
  final favorites = LocalFavoritesManager();
  String? searchError;
  String? infoError;

  /// The server answers, even if with an error.
  var responds = false;
  final loaded = <String>[];
  var found = <CustomComic>[];
  final searched = <String>[];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
  });

  setUp(() async {
    h.resetSettings();
    appdata.settings[91] = '1000';
    appdata.settings[92] = '1';
    appdata.searchHistory = [];
    searchError = null;
    infoError = null;
    responds = false;
    found = [];
    searched.clear();
    loaded.clear();
    for (final folder in favorites.folderNames.toList()) {
      favorites.deleteFolder(folder);
    }
    final downloads = DownloadManager().getAll();
    if (downloads.isNotEmpty) {
      await DownloadManager().delete([for (final e in downloads) e.id]);
    }
    ComicSource.sources.add(ComicSource.named(
      name: 'S',
      key: _key,
      filePath: '',
      searchPageData: SearchPageData.named(loadPage: (keyword, page, _) async {
        searched.add(keyword);
        appdata.searchHistory.add(keyword);
        if (searchError != null) return Res.error(searchError!);
        return Res(found, subData: 1);
      }),
      loadComicInfo: (id) async {
        loaded.add(id);
        if (responds) AppHttpAdapter.responses++;
        if (infoError != null) return Res.error(infoError!);
        return Res(ComicInfoData(
            'Book $id', '', '', '', {}, null, null, null, 0, null, _key, id));
      },
      loadComicPages: (id, ep) async => const Res.error('no connection'),
    ));
  });

  tearDown(() => ComicSource.sources.removeWhere((s) => s.key == _key));

  tearDownAll(h.tearDownAll);

  _Data comic(String id, List<int> lengths,
      {String author = '', String? title, bool chapters = true}) {
    final data = _Data(id, lengths, title ?? 'Book $id', author, chapters);
    HistoryManager().addHistory(History(HistoryType(_key.hashCode),
        DateTime.now(), data.title, author, '', 0, 0, id, {}, null));
    return data;
  }

  void favorite(String folder, String id) {
    if (!favorites.folderNames.contains(folder)) favorites.createFolder(folder);
    favorites.addComic(
        folder,
        FavoriteItem(
          target: id,
          name: 'Book $id',
          coverPath: '',
          author: '',
          type: FavoriteType(_key.hashCode),
          tags: const [],
        ));
  }

  void download(String id) {
    final manager = DownloadManager();
    final dir = Directory('${manager.path}/$id')..createSync(recursive: true);
    File('${dir.path}/cover.jpg').writeAsBytesSync(kTinyPngBytes);
    File('${dir.path}/0.png').writeAsBytesSync(kTinyPngBytes);
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
      '$_key-$id', 'Book $id', '', 1, id, 1, //
      jsonEncode({
        'comicSize': 1.0, 'downloadedEps': [0], 'chapters': null, //
        'id': '$_key-$id', 'name': 'Book $id', 'subTitle': '',
        'tags': <String>[], 'sourceKey': _key, 'sourceName': 'S',
        'cover': '', 'comicId': id,
      }),
    ]);
    db.dispose();
    manager.libraryChanged();
  }

  final marker = find.text('接着看');

  /// Rests at the end of the list, without having pulled the page out.
  Future<void> toEnd(WidgetTester tester) async {
    final position = h.logic().scrollController.position;
    for (int i = 0; i < 100 && position.extentAfter > 0; i++) {
      await h.scroll(tester, 200);
    }
    await h.settle(tester);
    expect(position.extentAfter, 0);
    expect(h.logic().isAtNextBook, isFalse);
    expect(marker, findsNothing);
  }

  Future<void> pull(WidgetTester tester, double distance) async {
    final gesture = await tester.startGesture(const Offset(250, 700));
    final step = distance / 20;
    for (int i = 0; i < 20; i++) {
      await gesture.moveBy(Offset(0, -step),
          timeStamp: Duration(milliseconds: 50 * (i + 1)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    // Rests before lifting the finger, so that only the distance counts
    await gesture.moveBy(Offset.zero,
        timeStamp: const Duration(milliseconds: 1500));
    await gesture.up(timeStamp: const Duration(milliseconds: 1600));
    await h.settle(tester);
  }

  group('continuous mode', () {
    testWidgets('a short pull springs back, a longer one opens the page',
        (tester) async {
      final d = comic('pull', [4]);
      await h.open(tester, d);
      await toEnd(tester);
      final offset = h.logic().scrollController.offset;

      await pull(tester, 90);
      expect(h.logic().isAtNextBook, isFalse);
      expect(marker, findsNothing);
      expect(h.logic().scrollController.offset, offset);

      await pull(tester, 300);
      expect(h.logic().isAtNextBook, isTrue);
      expect(tester.getTopLeft(marker).dy, lessThan(100));

      // Swiping down returns to the same place
      await pull(tester, -300);
      expect(h.logic().isAtNextBook, isFalse);
      expect(marker, findsNothing);
      expect(h.logic().scrollController.offset, offset);
      await h.close(tester);
      h.expectDb(d, ep: 0, page: 0, maxPage: 4, readEpisode: {1});
    });

    testWidgets('a fling which reaches the end does not open the page',
        (tester) async {
      final d = comic('fling', [4]);
      await h.open(tester, d);
      await tester.flingFrom(
          const Offset(250, 800), const Offset(0, -600), 8000);
      await tester.pumpAndSettle();
      expect(h.logic().scrollController.position.extentAfter, 0);
      expect(h.logic().isAtNextBook, isFalse);
      expect(marker, findsNothing);
      await h.close(tester);
    });

    testWidgets('waits for a last image which is still loading',
        (tester) async {
      final d = comic('held', [4]);
      FakeImage.hold('held/1/4');
      await h.open(tester, d);
      for (int i = 0; i < 12; i++) {
        await h.scroll(tester, 400);
      }
      await h.settle(tester);
      expect(h.logic().isAtNextBook, isFalse);
      await h.close(tester);
      expect(h.readDb('held')!.ep, 1);
    });

    testWidgets('steady auto scroll stops at the end, then the page opens',
        (tester) async {
      favorite('A', 'auto');
      favorite('A', 'auto2');
      final d = comic('auto', [4]);
      await h.open(tester, d);
      h.logic().toggleAutoScroll();
      expect(h.logic().autoScrolling, isTrue);
      for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(h.logic().autoScrolling, isFalse);
      // Time to look at the last screen
      await tester.pump(const Duration(seconds: 2));
      expect(marker, findsNothing);
      await tester.pump(const Duration(seconds: 2));
      await h.settle(tester, steps: 12);
      expect(h.logic().isAtNextBook, isTrue);
      // Stays there, the next comic is not opened by itself
      await tester.pump(const Duration(seconds: 30));
      expect(h.logic().data, d);
      expect(h.logic().isAtNextBook, isTrue);
      await h.close(tester);
      expect(h.readDb('auto2'), isNull);
    });

    testWidgets('a change of the safe area does not keep it from opening',
        (tester) async {
      await h.open(tester, comic('inset', [4]));
      h.logic().toggleAutoScroll();
      for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      tester.view.padding = const FakeViewPadding(bottom: 30);
      await tester.pump(const Duration(seconds: 4));
      await h.settle(tester, steps: 12);
      expect(h.logic().isAtNextBook, isTrue);
      await h.close(tester);
    });

    testWidgets('auto scroll waiting for the next chapter keeps the last page',
        (tester) async {
      final d = comic('wait', [2, 3]);
      FakeImage.hold('wait/2/');
      await h.open(tester, d);
      await h.scroll(tester, 620);
      await h.settle(tester);
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      expect(h.position(), (1, 1));
      h.logic().toggleAutoScroll();
      await h.settle(tester);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
    });

    testWidgets('and the comic before a short one, too', (tester) async {
      await h.usePicture(tester, 50, 25);
      final books = [comic('b1', [4]), comic('b2', [1]), comic('b3', [3])];
      FakeImage.hold('b3/');
      await h.open(
          tester,
          SeriesReadingData('Series',
              [for (final book in books) SeriesChapter(book, 1, book.id)]));
      h.logic().toggleAutoScroll();
      for (int i = 0; i < 200; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await h.close(tester);
      h.expectDb(books[0], ep: 1, page: 4, maxPage: 4, readEpisode: {1});
      h.expectDb(books[1], ep: 1, page: 1, maxPage: 1, readEpisode: {1});
      expect(h.saved(books[0])!.finished, isTrue);
      expect(h.saved(books[1])!.finished, isTrue);
      expect(h.saved(books[2])!.readEpisode, isEmpty);
    });

    Future<void> wheel(WidgetTester tester, double dy) async {
      final mouse = TestPointer(7, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(const Offset(250, 450)));
      await tester.sendEventToBinding(mouse.scroll(Offset(0, dy)));
    }

    final inputs = <String, Future<void> Function(WidgetTester, bool)>{
      'keys': (tester, next) => tester.sendKeyEvent(
          next ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp),
      'the wheel': (tester, next) => wheel(tester, next ? 100 : -100),
    };
    for (final MapEntry(key: name, value: move) in inputs.entries) {
      for (final open in [true, false]) {
        testWidgets(
            open
                ? 'closed with $name it does not open by itself'
                : 'moving with $name keeps it from opening by itself',
            (tester) async {
          await h.open(tester, comic('timer$name$open', [4]));
          h.logic().toggleAutoScroll();
          for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          await h.settle(tester, steps: 3);
          // Opens and closes the page, or goes up and down to the end again.
          for (final next in [open, !open]) {
            await move(tester, next);
            await h.settle(tester, steps: 5);
            if (open) expect(h.logic().isAtNextBook, next);
          }
          await tester.pump(const Duration(seconds: 10));
          await h.settle(tester);
          expect(h.logic().isAtNextBook, isFalse);
          await h.close(tester);
        });
      }
    }

    testWidgets('a touch after auto scroll keeps the last page',
        (tester) async {
      final d = comic('touch', [4]);
      await h.open(tester, d);
      h.logic().toggleAutoScroll();
      for (int i = 0; i < 400 && h.logic().autoScrolling; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final gesture = await tester.startGesture(const Offset(250, 450));
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pump(const Duration(seconds: 20));
      expect(h.logic().isAtNextBook, isFalse);
      await h.close(tester);
    });
  });

  for (final mode in ['1', '4']) {
    testWidgets('only the last chapter ends with the page without auto next '
        'chapter (mode $mode)', (tester) async {
      appdata.settings[9] = mode;
      appdata.settings[90] = '0';
      Future<void> forward() async {
        if (mode == '4') {
          await toEnd(tester);
          await pull(tester, 300);
        } else {
          await h.flingPage(tester, mode);
        }
      }

      await h.open(tester, comic('manual$mode', [1, 1]), ep: 1);
      await forward();
      expect(marker, findsNothing);
      await h.close(tester);

      await h.open(tester, comic('manual2$mode', [1, 1]), ep: 2);
      await forward();
      expect(marker, findsOneWidget);
      await h.close(tester);
    });
  }

  testWidgets('the next comic is not recorded until an image is shown',
      (tester) async {
    appdata.settings[9] = '1';
    favorite('A', 'now');
    favorite('A', 'then');
    final d = comic('now', [1]);
    await h.open(tester, d);
    await h.flingPage(tester, '1');
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('看下一本'));
    await h.waitForAsyncIo(tester);
    expect(h.logic().data.id, 'then');
    expect(find.byType(ComicReadingPage), findsOneWidget);
    h.expectDb(d, ep: 0, page: 0, maxPage: 1, readEpisode: {1});
    // Its pages can not be loaded
    await h.close(tester, allowImageError: true);
    final next = h.readDb('then');
    expect(next == null || next.readEpisode.isEmpty && next.page == 0, isTrue,
        reason: '$next');
  });

  for (final (name, mode, chapters, pages) in [
    ('one chapter', '1', true, 3),
    ('no chapters in two-page mode', '5', false, 4),
  ]) {
    testWidgets('only a comic whose end was seen is called read: $name',
        (tester) async {
      appdata.settings[9] = mode;
      final id = 'seen$mode';
      favorite('A', '${id}now');
      favorite('A', id);
      final book = comic(id, [pages], chapters: chapters);

      Future<void> expectProgress(String text) async {
        final now = comic('${id}now', [1]);
        await h.open(tester, now);
        await h.flingPage(tester, mode);
        await h.waitForAsyncIo(tester);
        expect(find.text('Book $id'), findsOneWidget);
        expect(find.text(text), findsOneWidget);
        await h.close(tester);
      }

      await h.open(tester, book);
      await h.close(tester);
      await expectProgress('看到第1页');

      final again = _Data(id, [pages], book.title, '', chapters);
      await h.open(tester, again);
      for (int page = 1; page < (mode == '5' ? pages ~/ 2 : pages); page++) {
        await h.flingPage(tester, mode);
      }
      await h.close(tester);
      await expectProgress('看过');

      // Having looked at its first page again does not take it back
      await h.open(tester, _Data(id, [pages], book.title, '', chapters));
      await h.close(tester);
      await expectProgress('看过');
    });
  }

  testWidgets('moves out of the chosen folder only', (tester) async {
    appdata.settings[9] = '1';
    favorite('A', 'fav');
    favorite('B', 'fav');
    favorite('B', 'other');
    favorites.createFolder('C');
    await h.open(tester, comic('fav', [1]));
    await h.flingPage(tester, '1');
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('移动收藏'));
    await h.settle(tester);
    await tester.tap(find.widgetWithText(ChoiceChip, 'B'));
    await h.settle(tester);
    await tester.tap(find.widgetWithText(ListTile, 'C'));
    await h.settle(tester);
    expect(find.text('已移到「C」'), findsOneWidget);
    List<String> names(String folder) =>
        [for (final e in favorites.getAllComics(folder)) e.target];
    expect(names('A'), ['fav']);
    expect(names('B'), ['other']);
    expect(names('C'), ['fav']);
    await h.close(tester);
  });

  testWidgets('deletes the last comic of a merged series only',
      (tester) async {
    appdata.settings[9] = '1';
    download('s1');
    download('s2');
    final series = SeriesReadingData('Series', [
      SeriesChapter(comic('s1', [1]), 1, '1'),
      SeriesChapter(comic('s2', [1]), 1, '2'),
    ]);
    await h.open(tester, series);
    await h.flingPage(tester, '1');
    await h.flingPage(tester, '1');
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('删除下载'));
    await h.settle(tester);
    expect(find.textContaining('《Book s2》'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await h.waitForAsyncIo(tester);
    expect(DownloadManager().isExists('$_key-s1'), isTrue);
    expect(File('${DownloadManager().path}/s1/0.png').existsSync(), isTrue);
    expect(DownloadManager().isExists('$_key-s2'), isFalse);
    expect(find.text('已删除下载'), findsOneWidget);
    await h.close(tester);
  });

  group('without a network', () {
    List<String> shown() =>
        [for (final book in h.logic().nextBook.books) book.title];

    /// The next one in the folder is not downloaded, the last one is.
    Future<void> open(WidgetTester tester, {int online = 1}) async {
      appdata.settings[9] = '1';
      final data = comic('current', [1]);
      favorite('F', 'current');
      for (int i = 0; i < online; i++) {
        favorite('F', 'online$i');
      }
      favorite('F', 'local');
      download('local');
      await h.open(tester, data);
      await h.waitForAsyncIo(tester);
      await h.flingPage(tester, '1');
      await h.waitForAsyncIo(tester);
      expect(marker, findsOneWidget);
    }

    testWidgets('only downloaded comics are shown, the others follow later',
        (tester) async {
      infoError = 'no connection';
      await open(tester);
      expect(shown(), ['Book local']);
      expect(find.text('没有网络, 只显示已下载的'), findsOneWidget);
      final place = tester.getRect(find.text('看下一本'));

      await tester.tap(find.text('重试'));
      await h.waitForAsyncIo(tester);
      expect(shown(), ['Book local']);

      infoError = null;
      await tester.tap(find.text('重试'));
      await h.waitForAsyncIo(tester);
      expect(shown(), ['Book local', 'Book online0']);
      expect(find.text('没有网络, 只显示已下载的'), findsNothing);
      expect(tester.getRect(find.text('看下一本')), place);

      await tester.tap(find.text('看下一本'));
      await h.waitForAsyncIo(tester);
      expect(h.logic().data.title, 'Book local');
      await h.close(tester);
    });

    testWidgets('a downloaded comic is found behind many others',
        (tester) async {
      infoError = 'no connection';
      await open(tester, online: 35);
      expect(shown(), ['Book local']);
      await h.close(tester);
    });

    testWidgets('a removed comic does not count, the order stays',
        (tester) async {
      infoError = '404';
      responds = true;
      await open(tester);
      expect(shown(), ['Book online0', 'Book local']);
      await h.close(tester);
    });

    testWidgets('losing it later moves nothing, and shows what can be read',
        (tester) async {
      await open(tester);
      expect(shown(), ['Book online0', 'Book local']);
      expect(loaded, ['online0']);

      infoError = 'no connection';
      await tester.tap(find.text('看下一本'));
      await h.waitForAsyncIo(tester);
      await h.settle(tester);
      expect(shown(), ['Book online0', 'Book local']);
      expect(find.text('打开失败, 这些已下载的可以直接看'), findsOneWidget);
      final sheet = find.byType(BottomSheet);
      expect(find.descendant(of: sheet, matching: find.text('Book online0')),
          findsNothing);
      await tester
          .tap(find.descendant(of: sheet, matching: find.text('Book local')));
      await h.settle(tester);
      await h.waitForAsyncIo(tester);
      expect(h.logic().data.title, 'Book local');
      await h.close(tester);
    });
  });

  test('only one left at its very end starts over', () {
    (int, int) start(String id, int ep, int page, bool finished,
        {int eps = 2,
        int pages = 5,
        bool chapters = true,
        String mode = '1',
        bool singleFirst = false}) {
      appdata.settings[9] = mode;
      appdata.implicitData[1] = singleFirst ? '1' : '0';
      final data = _Data(id, List.filled(eps, pages), id, '', chapters);
      HistoryManager().addHistory(History(HistoryType(_key.hashCode),
          DateTime.now(), id, '', '', ep, page, id, {1, ep}, pages)
        ..finished = finished);
      return data.start;
    }

    expect(start('end', 2, 5, true), (1, 0));
    expect(start('unfinished', 2, 5, false), (2, 5));
    expect(start('earlier', 1, 5, true), (1, 5));
    expect(start('again', 2, 3, true), (2, 3));
    expect(start('plain', 1, 5, true, chapters: false), (1, 0));
    // Two-page layout [1,2], [3,4], [5]: page 4 is not on the last spread.
    expect(start('spread-4of5', 1, 4, true, chapters: false, mode: '5'),
        (1, 4));
    expect(start('spread-5of5', 1, 5, true, chapters: false, mode: '5'),
        (1, 0));
    expect(
        start('spread-3of4', 1, 3, true, pages: 4, chapters: false, mode: '5'),
        (1, 0));
    // First screen single [1], [2,3], [4,5]: page 4 shares the last spread.
    expect(
        start('spread-single-4of5', 1, 4, true,
            chapters: false, mode: '5', singleFirst: true),
        (1, 0));
    expect(
        start('spread-single-3of5', 1, 3, true,
            chapters: false, mode: '5', singleFirst: true),
        (1, 3));
    // First screen single [1], [2,3], [4]: page 3 is not on the last spread.
    expect(
        start('spread-single-3of4', 1, 3, true,
            pages: 4, chapters: false, mode: '5', singleFirst: true),
        (1, 3));
    expect(start('page', 1, 4, true, chapters: false), (1, 4));
  });

  for (final mode in ['1', '5', '6']) {
    testWidgets(
        're-reading single page 4 of 5 then opening next keeps page 4 '
        '(mode=$mode, singleFirst=false)', (tester) async {
      appdata.settings[9] = '1';
      final book = h.createComic([5], chapters: false);
      await h.open(tester, book, ep: 1, page: 5);
      await h.close(tester);
      expect(h.saved(book)?.finished, isTrue);

      await h.open(tester, h.reopenData(book), ep: 1, page: 4);
      await h.close(tester);
      final stored = h.saved(book)!;
      expect((stored.page, stored.maxPage, stored.finished), (4, 5, true));

      appdata.settings[9] = mode;
      appdata.implicitData[1] = '0';
      await h.open(tester, h.createComic([1]), ep: 1);
      h.logic().jumpToNextPage();
      await h.settle(tester);
      expect(h.logic().isAtNextBook, isTrue);
      final widget =
          tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
      widget.openNext(h.logic(), h.reopenData(book));
      await h.settle(tester);
      final pages = h.logic().visibleImages.map((e) => e.$2 + 1).toList();
      expect(pages, contains(4));
      await h.close(tester);
      final after = h.readDb(book.id)!;
      expect((after.ep, after.page), isNot((0, 0)));
    });
  }

  for (final mode in ['5', '6']) {
    testWidgets(
        're-reading single page 4 of 5 then opening next starts over when '
        'first screen is single (mode=$mode)', (tester) async {
      appdata.settings[9] = '1';
      final book = h.createComic([5], chapters: false);
      await h.open(tester, book, ep: 1, page: 5);
      await h.close(tester);
      await h.open(tester, h.reopenData(book), ep: 1, page: 4);
      await h.close(tester);

      appdata.settings[9] = mode;
      appdata.implicitData[1] = '1';
      await h.open(tester, h.createComic([1]), ep: 1);
      h.logic().jumpToNextPage();
      await h.settle(tester);
      final widget =
          tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
      widget.openNext(h.logic(), h.reopenData(book));
      await h.settle(tester);
      final pages = h.logic().visibleImages.map((e) => e.$2 + 1).toList();
      expect(pages, [1]);
      await h.close(tester);
    });
  }

  group('the panel of a download', () {
    Future<void> openPanel(WidgetTester tester, String text) async {
      const size = Size(500, 900);
      await tester.binding.setSurfaceSize(size);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (context, child) => OverlayWidget(child!),
        home: const DownloadPage(),
      ));
      await h.waitForAsyncIo(tester);
      await tester.tap(find.text(text));
      await h.waitForAsyncIo(tester);
    }

    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    }

    testWidgets('closes below the next comic, which stays open',
        (tester) async {
      appdata.settings[9] = '1';
      for (final id in ['first', 'second']) {
        download(id);
        favorite('F', id);
      }
      await openPanel(tester, 'Book first');
      await tester.tap(find.text('阅读'));
      await h.waitForAsyncIo(tester);
      await h.flingPage(tester, '1');
      await h.waitForAsyncIo(tester);
      await tester.tap(find.text('删除下载'));
      await h.settle(tester);
      await tester.tap(find.text('确认'));
      await h.waitForAsyncIo(tester);
      await tester.tap(find.text('看下一本'));
      await h.waitForAsyncIo(tester);
      expect(h.logic().data.title, 'Book second');
      expect(find.text('阅读', skipOffstage: false), findsNothing);

      App.navigatorKey.currentState!.pop();
      await h.waitForAsyncIo(tester);
      expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
      expect(find.text('Book first'), findsNothing);
      expect(find.text('Book second'), findsOneWidget);
      await leave(tester);
    });

    testWidgets('of a series lists what is left', (tester) async {
      download('s 第1卷');
      download('s 第2卷');
      await openPanel(tester, 'Book s');
      expect(find.text('继续阅读'), findsOneWidget);

      await tester.runAsync(() async {
        await DownloadManager().delete(['$_key-s 第1卷']);
        await StateController.find<DownloadPageLogic>().reload();
      });
      await h.settle(tester);
      expect(find.text('继续阅读'), findsNothing);
      expect(find.text('阅读'), findsOneWidget);
      expect(find.text('Book s 第2卷'), findsWidgets);
      expect(find.textContaining('第1卷'), findsNothing);
      await leave(tester);
    });
  });

  Future<void> openFolder(WidgetTester tester) async {
    final page = StateController.put(FavoritesPageController())
      ..current = 'F'
      ..isNetwork = false;
    addTearDown(page.dispose);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(
        body: ComicsPageView(
          folder: 'F',
          onClick: (_) => true,
          onLongPressed: (_) {},
          selectedComics: const [],
        ),
      ),
    ));
  }

  testWidgets('a folder shows other comics of the same number', (tester) async {
    favorite('F', 'old');
    await openFolder(tester);
    expect(find.text('Book old'), findsOneWidget);
    favorites.deleteComicWithTarget('F', 'old', FavoriteType(_key.hashCode));
    favorite('F', 'new');
    favorites.updateUI();
    await tester.pump();
    await tester.pump();
    expect(find.text('Book old'), findsNothing);
    expect(find.text('Book new'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a folder reloads once when many comics are moved',
      (tester) async {
    for (final id in ['a', 'b', 'c', 'stays']) {
      favorite('F', id);
    }
    favorites.createFolder('G');
    await openFolder(tester);
    var reloads = 0;
    StateController.find(tag: 'ComicsPageView F')
        .stateUpdaters
        .add(Pair(null, () => reloads++));
    Future<void> move(List<String> ids) async {
      for (final id in ids) {
        favorites.moveComic('F', 'G', id, FavoriteType(_key.hashCode));
      }
      await tester.pump();
      await tester.pump();
    }

    await move(['a', 'b']);
    expect(reloads, 1);
    expect(find.text('Book a'), findsNothing);
    expect(find.text('Book b'), findsNothing);
    expect(find.text('Book c'), findsOneWidget);
    // Later changes are shown, too
    await move(['c']);
    expect(reloads, 2);
    expect(find.text('Book c'), findsNothing);
    expect(find.text('Book stays'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('searches the author after opening, and again after a failure',
      (tester) async {
    appdata.settings[9] = '1';
    searchError = 'offline';
    CustomComic result(String id, String author) =>
        CustomComic('Book $id', author, '', id, const [], '', _key);
    found = [result('mine', 'Someone'), result('unrelated', 'Nobody')];
    await h.open(tester, comic('search', [1], author: 'Someone'));
    await h.waitForAsyncIo(tester);
    expect(searched, isEmpty);
    await h.flingPage(tester, '1');
    await h.waitForAsyncIo(tester);
    expect(searched, ['Someone']);
    expect(find.textContaining('同作者加载失败'), findsOneWidget);

    searchError = null;
    await tester.tap(find.text('重试'));
    await h.waitForAsyncIo(tester);
    expect(find.text('Book mine'), findsOneWidget);
    expect(find.text('Book unrelated'), findsNothing);
    expect(find.textContaining('加载失败'), findsNothing);
    expect(appdata.searchHistory, isEmpty);
    await h.close(tester);
    expect(h.readDb('mine'), isNull);
  });
}

class _Data extends FakeReadingData {
  _Data(super.id, super.lengths, String title, this.author, bool chapters)
      : super(comicTitle: title, chapters: chapters) {
    historyModel = _Model(id, title, author);
  }

  final String author;

  @override
  String get sourceKey => _key;

  @override
  String get downloadId => '$_key-$id';

  @override
  FavoriteType get favoriteType => FavoriteType(_key.hashCode);
}

class _Model with HistoryMixin {
  _Model(this.target, this.title, this.subTitle);

  @override
  final String target;

  @override
  final String title;

  @override
  final String subTitle;

  @override
  String get cover => '';

  @override
  HistoryType get historyType => HistoryType(_key.hashCode);
}
