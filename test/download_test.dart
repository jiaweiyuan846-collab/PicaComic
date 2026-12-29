import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/state_controller.dart';
import 'package:pica_comic/library/series.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/pages/download_selection.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final manager = DownloadManager();
  final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
  int added = 0;

  /// Stores a finished download, [pages] per chapter, 0 means no chapters.
  void add(String id, String name, {List<int>? chapters, int pages = 2}) {
    final dir = Directory('${manager.path}/$id')..createSync();
    File('${dir.path}/cover.jpg').writeAsBytesSync(png);
    for (final chapter in chapters ?? [0]) {
      final folder = Directory('${dir.path}/${chapter == 0 ? '' : chapter}')
        ..createSync();
      for (int i = 0; i < pages; i++) {
        File('${folder.path}/$i.png').writeAsBytesSync(png);
      }
    }
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('insert into download values (?,?,?,?,?,?,?)', [
      'src-$id', name, '', ++added, id, 1, //
      jsonEncode({
        'comicSize': 1.0,
        'downloadedEps': [for (final c in chapters ?? [1]) c - 1],
        'chapters': chapters == null
            ? null
            : {for (int i = 1; i <= 3; i++) 'c$i': 'Chapter $i'},
        'id': 'src-$id',
        'name': name,
        'subTitle': '',
        'tags': <String>[],
        'sourceKey': 'src',
        'sourceName': 'Source',
        'cover': '',
        'comicId': id,
      })
    ]);
    db.dispose();
  }

  setUpAll(() async {
    appdata.settings[50] = 'cn';
    root = Directory.systemTemp.createTempSync('pica-download-test-');
    if (Platform.isWindows) {
      open.overrideFor(OperatingSystem.windows,
          () => DynamicLibrary.open('winsqlite3.dll'));
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => root.path);
    await App.init();
    await AppTranslation.init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    await manager.init();
    add('b', '夏日物语 第2话');
    add('x', '另一部漫画');
    add('a', '夏日物语 第1话', chapters: [1, 3]);
    add('d', '夏日物语 第10话');
  });

  tearDown(() => manager.setSeries(['src-a', 'src-b', 'src-d', 'src-x'], null));

  Future<DownloadPageLogic> loaded() async {
    final logic = DownloadPageLogic();
    await logic.load();
    logic.resetSelected();
    return logic;
  }

  List<String> cards(DownloadPageLogic logic) => [
        for (final s in logic.comics)
          s.items.map((e) => e.id.substring(4)).join('+')
      ];

  testWidgets('disposing an older page keeps the live controller registered',
      (tester) async {
    final first = SimpleController();
    final next = SimpleController();
    Widget page(SimpleController controller) => StateBuilder<SimpleController>(
        key: ObjectKey(controller),
        init: controller,
        tag: 'common',
        builder: (_) => const SizedBox());
    await tester.pumpWidget(Column(children: [page(first), page(next)]));
    await tester.pumpWidget(Column(children: [page(next)]));
    expect(StateController.find<SimpleController>(tag: 'common'), same(next));
    expect(first.stateUpdaters, isEmpty);
    await tester.pumpWidget(const SizedBox());
    expect(StateController.findAll<SimpleController>(tag: 'common'), isEmpty);
  });

  test('volumes of one work become one card, by number instead of time',
      () async {
    final logic = await loaded();
    expect(cards(logic), ['a+b+d', 'x']);
    expect(logic.comics.first.title, '夏日物语');
    expect(logic.comics.first.size, 3);
    logic.toggle(0);
    expect(logic.selectedNum, 1);
    expect(logic.selectedComics, hasLength(3));

    logic.keyword = '第10话';
    logic.find();
    expect(cards(logic), ['a+b+d']);
    expect(logic.selectedNum, 0);
  });

  test('a finished download neither ends the selection nor joins it', () async {
    final logic = await loaded();
    logic.selecting = true;
    logic.toggle(1);
    await logic.load();
    expect(logic.selectedComics.single.id, 'src-x');
    logic.toggle(0);
    add('e', '夏日物语 第11话');
    await logic.load();
    expect(cards(logic), ['a+b+d+e', 'x']);
    expect(logic.selectedComics.single.id, 'src-x');
    await manager.delete(['src-e']);
    expect(Directory('${manager.path}/e').existsSync(), isFalse);
    expect(manager.isExists('src-e'), isFalse);
  });

  test('manual series, splitting and the automatic mode', () async {
    manager.setSeries(['src-x', 'src-b'], '合集');
    expect(cards(await loaded()), ['a+x+b+d']);
    manager.setSeries(['src-x', 'src-b'], null);
    manager.setSeries(['src-b'], '');
    expect(cards(await loaded()), ['a+d', 'x', 'b']);
    manager.setSeries(['src-b'], null);
    DownloadPageLogic.mergeSeries = false;
    expect(cards(await loaded()), ['d', 'a', 'x', 'b']);
    DownloadPageLogic.mergeSeries = true;
    expect(cards(await loaded()), ['a+b+d', 'x']);
  });

  test('a series reads through its comics and keeps their histories', () async {
    Series<DownloadedItem> series = (await loaded()).comics.first;
    SeriesReadingData open() => SeriesReadingData(
        series.title, [for (final (_, chapter) in series.chapters) chapter]);
    var data = open();
    expect(data.eps.values, [
      '第1话 · Chapter 1',
      '第1话 · Chapter 3',
      '第2话',
      '第10话',
    ]);
    expect(data.resume, (1, 0));
    for (int order = 1; order <= 4; order++) {
      final res = await data.loadEp(order);
      expect(res.data, hasLength(2), reason: 'chapter $order');
      final image = await data.loadImage(order, 1, '').last;
      expect(image.getFile().existsSync(), isTrue);
    }
    final (comic, ep) = data.resolve(2);
    expect((comic.downloadId, ep), ('src-a', 3));

    final history = comic.ensureHistory()!
      ..ep = 3
      ..page = 2;
    await HistoryManager().saveReadHistory(history, false);
    expect(open().resume, (2, 2));
    expect(HistoryManager().findSync('b'), isNull);
    await Future.delayed(const Duration(milliseconds: 5));
    final last = data.resolve(4).$1.ensureHistory()!;
    await HistoryManager().saveReadHistory(last, false);
    // finished, start again
    expect(open().resume, (1, 0));
    HistoryManager().clearHistory();
  });

  test('only pages are counted and read', () async {
    final dir = '${manager.path}/x';
    final extra = [
      for (final name in ['1.part', '.1-2.part', 'notes.txt', '0.jpg'])
        File('$dir/$name')..writeAsBytesSync([1])
    ];
    File('$dir/0.png').setLastModifiedSync(DateTime(2020));
    expect(await manager.getComicLength('src-x'), 2);
    expect(manager.getImage('src-x', 0, 0).path, endsWith('0.jpg'));
    expect(manager.getImage('src-x', 0, 1).path, endsWith('1.png'));
    expect((await manager.getImageAsync('src-x', 0, 1)).path,
        endsWith('1.png'));
    File('${manager.path}/a/3/2.part').writeAsBytesSync([1]);
    expect(await manager.getEpLength('src-a', 3), 2);
    for (final file in extra) {
      expect(file.existsSync(), isTrue);
      file.deleteSync();
    }
    File('${manager.path}/a/3/2.part').deleteSync();
    // The name is remembered, but the file is gone.
    expect(manager.getImage('src-x', 0, 0).path, endsWith('0.png'));
    expect((await manager.getImageAsync('src-x', 0, 0)).readAsBytesSync(), png);
  });

  testWidgets('the page shows, opens and deletes a series', (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 900));
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const DownloadPage()));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('×3'), findsOneWidget);
    expect(find.text('夏日物语'), findsOneWidget);
    expect(find.text('另一部漫画'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('夏日物语'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('第10话'), findsOneWidget);
    expect(find.text('第1话 · Chapter 3'), findsOneWidget);

    // Take one volume out of the series.
    await tester.tap(find.byType(PopupMenuButton<void Function()>).last);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('移出系列'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(manager.seriesNames, {'src-d': ''});
    expect(find.text('×2'), findsOneWidget);
    manager.setSeries(['src-d'], null);

    await tester.longPress(find.text('另一部漫画'));
    await tester.pump(const Duration(seconds: 1));
    final logic = StateController.find<DownloadPageLogic>();
    expect(logic.selectedComics.single.id, 'src-x');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('the reader moves from one comic to the next', (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 900));
    appdata.settings[9] = '1';
    late Series<DownloadedItem> series;
    await tester.runAsync(() async {
      series = (await loaded()).comics.first;
    });
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold()));
    series.read(2);
    Future<void> waitUntil(bool Function() done) async {
      final watch = Stopwatch()..start();
      while (!done() && watch.elapsed < const Duration(seconds: 10)) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await waitUntil(() {
      final l = StateController.findOrNull<ComicReadingPageLogic>();
      return l != null &&
          !l.isLoading &&
          l.urls.length == 2 &&
          l.pageController.hasClients;
    });
    final logic = StateController.find<ComicReadingPageLogic>();
    expect((logic.order, logic.urls.length), (2, 2));
    logic.jumpToPage(2);
    await waitUntil(() {
      final h = HistoryManager().findSync('a');
      return h?.ep == 3 && h?.page == 2;
    });
    expect(HistoryManager().findSync('a')!.ep, 3);
    expect(HistoryManager().findSync('a')!.page, 2);
    logic.jumpToNextChapter();
    await waitUntil(() =>
        logic.order == 3 &&
        !logic.isLoading &&
        logic.urls.length == 2 &&
        logic.pageController.hasClients);
    expect((logic.order, logic.urls.length), (3, 2));
    logic.jumpToPage(2);
    await waitUntil(() => HistoryManager().findSync('b')?.page == 2);
    expect(HistoryManager().findSync('b')!.page, 2);
    expect(HistoryManager().findSync('a')!.page, 2);
    App.navigatorKey.currentState!.pop();
    await waitUntil(() => StateController.findOrNull<ComicReadingPageLogic>() == null);
    await tester.pump(const Duration(seconds: 2));
    expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('downloaded comics of a series are read without a break',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(500, 900));
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    appdata.settings[9] = '4';
    addTearDown(() => appdata.settings[9] = '1');
    HistoryManager().clearHistory();
    late Series<DownloadedItem> series;
    late DownloadedItem comic;
    await tester.runAsync(() async {
      series = (await loaded()).comics.first;
      comic = (await manager.getComicOrNull('src-a'))!;
    });
    Future<void> waitUntil(bool Function() done) async {
      final watch = Stopwatch()..start();
      while (!done() && watch.elapsed < const Duration(seconds: 10)) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> scrollTo(bool Function() done) async {
      for (int i = 0; i < 30 && !done(); i++) {
        await tester.dragFrom(const Offset(250, 600), const Offset(0, -200));
        await tester.pump(const Duration(milliseconds: 100));
        await waitUntil(() =>
            done() ||
            find.byType(CircularProgressIndicator).evaluate().isEmpty);
      }
      await waitUntil(done);
      expect(done(), isTrue);
    }

    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold()));
    series.read(2);
    await waitUntil(() {
      final l = StateController.findOrNull<ComicReadingPageLogic>();
      return l != null &&
          !l.isLoading &&
          l.urls.length == 2 &&
          l.scrollController.hasClients &&
          l.seen != null &&
          HistoryManager().findSync('a') != null;
    });
    final logic = StateController.find<ComicReadingPageLogic>();
    final view = logic.viewId;
    await scrollTo(() =>
        logic.order == 3 &&
        logic.index == 2 &&
        HistoryManager().findSync('b')?.page == 2);
    expect(logic.viewId, view);
    final a = HistoryManager().findSync('a')!;
    expect((a.ep, a.page), (3, 2));
    expect(a.readEpisode, {3});
    final b = HistoryManager().findSync('b')!;
    expect((b.ep, b.page), (1, 2));
    expect(b.readEpisode, {1});
    App.navigatorKey.currentState!.pop();
    await waitUntil(() => StateController.findOrNull<ComicReadingPageLogic>() == null);
    await tester.pump(const Duration(seconds: 2));

    // Chapter 2 is not downloaded, and its source is not installed.
    comic.read(ep: 1);
    await waitUntil(() {
      final l = StateController.findOrNull<ComicReadingPageLogic>();
      return l != null &&
          !l.isLoading &&
          l.urls.length == 2 &&
          l.scrollController.hasClients;
    });
    final single = StateController.find<ComicReadingPageLogic>();
    expect((single.order, single.urls.length), (1, 2));
    await scrollTo(
        () => find.textContaining('Unknown Comic Source').evaluate().isNotEmpty);
    expect(single.order, 1);
    expect(find.text('重试'), findsOneWidget);
    App.navigatorKey.currentState!.pop();
    await waitUntil(() => StateController.findOrNull<ComicReadingPageLogic>() == null);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('comics are selected in a result list', (tester) async {
    final selection = DownloadSelection();
    CustomComic comic(String id, [String title = 'title']) =>
        CustomComic(title, '', '', id, const [], '', 'src');
    final comics = [comic('1'), comic('2'), comic('3', 'blocked')];
    appdata.blockingKeyword.add('blocked');
    addTearDown(() => appdata.blockingKeyword.remove('blocked'));
    final opened = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        appBar: AppBar(actions: [SelectionButton(selection)]),
        bottomNavigationBar: SelectionBar(selection, comics: () => comics),
        body: Column(children: [
          for (final c in comics)
            SizedBox(
              height: 100,
              child: SelectableComic(
                selection: selection,
                comic: c,
                child: InkWell(
                    onTap: () => opened.add(c.id), child: Text('comic ${c.id}')),
              ),
            ),
        ]),
      ),
    ));
    await tester.tap(find.text('comic 1'));
    expect(opened, ['1']);
    await tester.tap(find.byType(SelectionButton));
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(find.byType(SelectableComic).at(1)));
    await tester.pumpAndSettle();
    expect(opened, ['1']);
    expect(selection.contains(comics[1]), isTrue);
    expect(selection.length, 1);
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(selection.length, 2);
    expect(selection.contains(comics[2]), isFalse);
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(selection.length, 0);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(selection.active, isFalse);
    expect(find.text('全选'), findsNothing);
  });
}
