import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/components/custom_slider.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

late ui.Image _picture;

/// A page without network. It is shown at once unless [delay] is set.
class FakeImage extends ImageProvider<FakeImage> {
  FakeImage(this.name, [this.delay]);

  final String name;

  final Duration? delay;

  static int loads = 0;

  /// Names of the images which cannot be loaded.
  static final broken = <String>{};

  /// Images whose name begins like this are not loaded before [release].
  static final held = <String>{};

  static Completer<void>? _gate;

  static void release() {
    held.clear();
    _gate?.complete();
    _gate = null;
  }

  @override
  Future<FakeImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(FakeImage key, ImageDecoderCallback decode) {
    loads++;
    if (held.any(name.startsWith)) {
      return OneFrameImageStreamCompleter((_gate ??= Completer()).future.then(
          (_) => ImageInfo(image: _picture.clone(), debugLabel: name)));
    }
    if (broken.contains(name)) {
      return OneFrameImageStreamCompleter(
          Future.delayed(delay ?? Duration.zero, () {
        // It can be tried again, as with [BaseImageProvider].
        PaintingBinding.instance.imageCache.evict(key);
        throw 'broken image';
      }));
    }
    final info = ImageInfo(image: _picture.clone(), debugLabel: name);
    return OneFrameImageStreamCompleter(delay == null
        ? SynchronousFuture(info)
        : Future.delayed(delay!, () => info));
  }

  @override
  bool operator ==(Object other) => other is FakeImage && other.name == name;

  @override
  int get hashCode => name.hashCode;
}

class FakeData extends ReadingData {
  FakeData(this.id, this.lengths, {this.chapters = true, this.delay});

  /// Pages of each chapter.
  final List<int> lengths;

  final bool chapters;

  final Duration? delay;

  /// Chapters which cannot be loaded.
  final broken = <int>{};

  /// How often each chapter was requested.
  final requests = <int>[];

  Completer<void>? gate;

  @override
  final String id;

  @override
  String get title => 'Comic';

  @override
  String get downloadId => id;

  @override
  bool get downloaded => false;

  @override
  ComicType get type => ComicType.other;

  @override
  String get sourceKey => 'fake';

  @override
  bool get hasEp => chapters;

  @override
  Map<String, String>? get eps => chapters
      ? {for (int i = 1; i <= lengths.length; i++) 'c$i': '第$i话'}
      : null;

  @override
  FavoriteType get favoriteType => const FavoriteType(99);

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async {
    requests.add(ep);
    await gate?.future;
    if (broken.contains(ep)) return const Res.error('no connection');
    return Res([for (int i = 1; i <= lengths[ep - 1]; i++) '$id/$ep/$i']);
  }

  @override
  ImageProvider createImageProvider(int ep, int page, String url) {
    // The chapter and the page must belong to the image.
    expect(url, '$id/$ep/${page + 1}');
    return FakeImage(url, delay);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    final file = File('${App.dataPath}/source/$ep/${page + 1}.png')
      ..createSync(recursive: true)
      ..writeAsStringSync(url);
    return Stream.value(DownloadProgress(1, 1, url, file.path));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  int comics = 0;

  setUpAll(() async {
    appdata.settings[50] = 'cn';
    root = Directory.systemTemp.createTempSync('pica-reader-test-');
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => root.path);
    await App.init();
    await AppTranslation.init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    await DownloadManager().init();
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
        const Rect.fromLTWH(0, 0, 10, 14), Paint()..color = Colors.blue);
    _picture = await recorder.endRecording().toImage(10, 14);
  });

  setUp(() {
    appdata.settings[90] = '1';
    appdata.settings[9] = '4';
    appdata.settings[28] = '2';
    appdata.settings[43] = '1';
    appdata.settings[49] = '0';
    appdata.settings[55] = '0';
    appdata.implicitData[1] = '0';
    FakeImage.loads = 0;
    FakeImage.broken.clear();
    FakeImage.release();
    PaintingBinding.instance.imageCache.clear();
  });

  FakeData comic(List<int> lengths, {bool chapters = true, Duration? delay}) {
    final data =
        FakeData('comic${++comics}', lengths, chapters: chapters, delay: delay);
    HistoryManager().addHistory(History(
        const HistoryType(99), DateTime.now(), 'Comic', '', '', 0, 0, data.id));
    return data;
  }

  ComicReadingPageLogic logic() => StateController.find();

  (int, int) position() => (logic().order, logic().index);

  History saved(FakeData data) => HistoryManager().findSync(data.id)!;

  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Every page is as wide as the screen and 700 high, the screen is 900 high.
  Future<void> open_(WidgetTester tester, ReadingData data,
      {int page = 0,
      int ep = 0,
      Size size = const Size(500, 900)}) async {
    await tester.binding.setSurfaceSize(size);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (context, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.navigatorKey.currentState!.push(
        MaterialPageRoute(builder: (_) => ComicReadingPage(data, page, ep)));
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    App.navigatorKey.currentState!.pop();
    await settle(tester);
    expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }

  Finder pageImage(FakeData data, int ep, int page) => find.byWidgetPredicate(
      (widget) =>
          widget is ComicImage &&
          widget.image == FakeImage('${data.id}/$ep/$page'),
      skipOffstage: false);

  Finder galleryImage(FakeData data, int ep, int page) =>
      find.byWidgetPredicate((widget) =>
          widget is PhotoView &&
              widget.imageProvider == FakeImage('${data.id}/$ep/$page') ||
          widget is ComicImage &&
              widget.image == FakeImage('${data.id}/$ep/$page'));

  Future<void> scroll(WidgetTester tester, double offset) async {
    await tester.dragFrom(const Offset(250, 450), Offset(0, -offset));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
  }

  /// Pulls the list until [done], a screen has to be enough each time.
  Future<void> scrollUntil(WidgetTester tester, bool Function() done,
      {double step = 300}) async {
    for (int i = 0; i < 100 && !done(); i++) {
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await scroll(tester, step);
    }
    expect(done(), isTrue, reason: 'stopped at ${position()}');
  }

  group('chapter window', () {
    late List<int> requests;
    late Set<int> broken;
    late int changes;
    late ChapterWindow window;
    const lengths = [3, 2, 4, 1];

    setUp(() {
      requests = [];
      broken = {};
      changes = 0;
      window = ChapterWindow(
        count: 4,
        fetch: (order) async {
          requests.add(order);
          if (broken.contains(order)) throw 'broken';
          return Res(List.generate(lengths[order - 1], (i) => '$order-$i'));
        },
        onChange: () => changes++,
      );
    });

    Future<void> openAt(int order) async =>
        window.open(order, (await window.load(order)).data);

    List<String> layout() => [
          for (int i = window.first.start - 1; i <= window.last.end; i++)
            switch (window.pageAt(i)) {
              (final chapter, final page) => chapter.urls[page],
              null => '|${window.chapterAfterGap(i)}',
            }
        ];

    test('indices stay when chapters are added on both sides', () async {
      await openAt(2);
      final chapter = window[2]!;
      expect(layout(), ['|2', '2-0', '2-1', '|3']);
      await window.extend(3);
      await window.extend(1);
      expect(layout(), [
        '|1', '1-0', '1-1', '1-2', '|2', '2-0', '2-1', //
        '|3', '3-0', '3-1', '3-2', '3-3', '|4',
      ]);
      expect(identical(window[2], chapter), isTrue);
      expect((chapter.start, window.first.start), (0, -4));
      expect(changes, 2);
      // nothing before the first and after the last chapter
      await window.extend(0);
      await window.extend(4);
      await window.extend(5);
      expect(window.last.order, 4);
      expect(requests, [2, 3, 1, 4]);
    });

    test('a chapter is requested once and only next to the others', () async {
      await openAt(1);
      await Future.wait([window.extend(2), window.extend(2), window.load(2)]);
      expect(requests, [1, 2]);
      expect(window.last.order, 2);
      await window.extend(4);
      expect(window[4], isNull);
      expect((await window.load(2)).data, ['2-0', '2-1']);
      expect(requests, [1, 2]);
    });

    test('a failure is kept until the user tries again', () async {
      await openAt(1);
      broken.add(2);
      await window.extend(2);
      expect(window.errorOf(2), 'broken');
      await window.extend(2);
      expect(requests, [1, 2]);
      broken.clear();
      await window.extend(2, retry: true);
      expect(window.errorOf(2), isNull);
      expect(window.last.order, 2);
    });

    test('an empty chapter is an error', () async {
      final empty = ChapterWindow(
          count: 1, fetch: (_) async => const Res([]), onChange: () {});
      expect((await empty.load(1)).error, isTrue);
    });

    test('results which arrive after a jump are dropped', () async {
      await openAt(1);
      final late_ = window.extend(2);
      final epoch = window.epoch;
      await openAt(4);
      await late_;
      expect((window.first.order, window.last.order), (4, 4));
      expect(window.epoch, isNot(epoch));
      // opening a loaded chapter keeps the others
      await window.extend(3);
      final current = window.epoch;
      await openAt(3);
      expect((window.first.order, window.last.order), (3, 4));
      expect(window.epoch, current);
    });
  });

  testWidgets('scrolling goes on with the next chapter', (tester) async {
    final data = comic([4, 3, 3]);
    await open_(tester, data);
    expect(position(), (1, 1));
    final view = logic().viewId;
    await scrollUntil(tester, () => logic().order == 2);
    expect(position(), (2, 1));
    expect(logic().viewId, view);
    expect(logic().urls, hasLength(3));
    expect(find.text('第2话 : 1/3'), findsWidgets);
    expect((saved(data).ep, saved(data).page, saved(data).maxPage), (2, 1, 3));
    expect(saved(data).readEpisode, {1, 2});
    await scrollUntil(tester, () => position() == (3, 2));
    expect(saved(data).readEpisode, {1, 2, 3});
    expect(data.requests, [1, 2, 3]);
    await close(tester);
    expect((saved(data).ep, saved(data).page), (3, 2));

    // and continues there
    await open_(tester, data, page: 2, ep: 3);
    expect(position(), (3, 2));
    expect(tester.getTopLeft(pageImage(data, 3, 2)).dy, 0);
    await close(tester);
    expect((saved(data).ep, saved(data).page), (3, 2));
  });

  testWidgets('the gap names the new chapter', (tester) async {
    final data = comic([2, 2]);
    await open_(tester, data);
    await scroll(tester, 700);
    expect(find.byType(ChapterGap), findsWidgets);
    expect(find.text('第2话'), findsOneWidget);
    final gap = tester.getRect(find.byType(ChapterGap).first);
    expect(gap.top, tester.getRect(pageImage(data, 1, 2)).bottom);
    expect(gap.bottom, tester.getRect(pageImage(data, 2, 1)).top);
    expect(gap.height, lessThan(100));
    await close(tester);
  });

  testWidgets('scrolling back shows the end of the previous chapter',
      (tester) async {
    final data = comic([5, 4], delay: const Duration(milliseconds: 150));
    await open_(tester, data, page: 0, ep: 2);
    expect(position(), (2, 1));
    // the previous chapter is not requested before it is needed
    expect(data.requests, [2]);
    final gate = data.gate = Completer();
    await scroll(tester, -60);
    expect(data.requests, [2, 1]);
    final top = tester.getTopLeft(pageImage(data, 2, 1)).dy;
    expect(top, 60);
    gate.complete();
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getTopLeft(pageImage(data, 2, 1)).dy, top);
    }
    expect(position(), (2, 1));
    await scroll(tester, -200);
    expect(position(), (1, 5));
    expect((saved(data).ep, saved(data).page, saved(data).maxPage), (1, 5, 5));
    expect(find.text('第1话 : 5/5'), findsWidgets);
    expect(logic().urls, hasLength(5));
    await scroll(tester, 400);
    expect(position(), (2, 1));
    await close(tester);
  });

  testWidgets('images loaded out of sight do not move the visible ones',
      (tester) async {
    final data = comic([12, 8], delay: const Duration(seconds: 1));
    await open_(tester, data, page: 0, ep: 2);
    await settle(tester);
    await scroll(tester, -60);
    await tester.pump();
    // Several pages are passed before their images are there.
    for (int i = 0; i < 4; i++) {
      await scroll(tester, -400);
    }
    expect(logic().order, 1);
    Finder? visible;
    for (int page = 12; page > 0 && visible == null; page--) {
      final finder = pageImage(data, 1, page);
      if (finder.evaluate().isEmpty) continue;
      final rect = tester.getRect(finder);
      if (rect.top < 900 && rect.bottom >= 900) visible = finder;
    }
    final bottom = tester.getRect(visible!).bottom;
    final below = tester.getRect(pageImage(data, 1, 12)).bottom;
    await settle(tester);
    await settle(tester);
    expect(tester.getRect(visible).bottom, closeTo(bottom, 1));
    // The pages below did grow.
    expect(tester.getRect(pageImage(data, 1, 12)).bottom,
        greaterThan(below + 300));
    await close(tester);
  });

  testWidgets('a failed chapter can be loaded again in place', (tester) async {
    final data = comic([3, 3]);
    data.broken.add(2);
    await open_(tester, data);
    for (int i = 0; i < 12; i++) {
      await scroll(tester, 300);
    }
    expect(find.textContaining('no connection'), findsOneWidget);
    expect(logic().order, 1);
    expect(logic().isLoading, isFalse);
    // this chapter can still be read
    await scroll(tester, -900);
    expect(position().$1, 1);
    expect(pageImage(data, 1, 2), findsOneWidget);
    await scroll(tester, 2000);
    await settle(tester);
    data.broken.clear();
    final last = tester.getRect(pageImage(data, 1, 3));
    await tester.tap(find.text('重试'));
    await settle(tester);
    expect(logic().tools, isFalse);
    expect(find.textContaining('no connection'), findsNothing);
    expect(tester.getRect(pageImage(data, 1, 3)), last);
    await scrollUntil(tester, () => logic().order == 2);
    await close(tester);
  });

  testWidgets('the last chapter ends the comic', (tester) async {
    final data = comic([2, 3]);
    await open_(tester, data, page: 0, ep: 2);
    expect(find.text('已读完'), findsNothing);
    for (int i = 0; i < 12; i++) {
      await scroll(tester, 300);
    }
    expect(find.text('已读完'), findsOneWidget);
    expect(position(), (2, 3));
    expect(logic().isFinished, isTrue);
    // finished comics have no position
    expect((saved(data).ep, saved(data).page), (0, 0));
    await close(tester);
  });

  testWidgets('a comic without chapters ends, too', (tester) async {
    final data = comic([4], chapters: false);
    await open_(tester, data);
    expect(find.byType(ChapterGap), findsNothing);
    for (int i = 0; i < 12; i++) {
      await scroll(tester, 300);
    }
    expect(find.text('已读完'), findsOneWidget);
    expect(position(), (1, 4));
    expect(data.requests, [1]);
    await close(tester);
  });

  testWidgets('fast scrolling in both directions', (tester) async {
    final data = comic([3, 1, 6, 2, 4, 5]);
    await open_(tester, data, page: 0, ep: 3);
    final random = Random(7);
    for (int i = 0; i < 160; i++) {
      final up = i % 40 < 14;
      final gesture = await tester.startGesture(const Offset(250, 450));
      final distance = 200.0 + random.nextInt(500);
      await gesture.moveBy(Offset(0, up ? 40 : -40));
      await gesture.moveBy(Offset(0, up ? distance : -distance));
      if (random.nextBool()) {
        await tester.pump(const Duration(milliseconds: 8));
      }
      await gesture.up();
      await tester.pump(Duration(milliseconds: random.nextInt(60)));
      await tester.pump();
      // The page at the top of the screen is the current one.
      final (order, index) = position();
      final chapter = logic().chapters[order]!;
      expect(logic().urls, same(chapter.urls));
      final visible = logic()
          .itemScrollListener
          .itemPositions
          .value
          .map((e) => e.index)
          .reduce(min);
      final target = logic().chapters.pageAt(visible);
      if (target != null && !logic().isFinished) {
        expect((target.$1.order, target.$2 + 1), (order, index));
      }
    }
    expect(tester.takeException(), isNull);
    expect(data.requests.toSet().length, data.requests.length,
        reason: 'every chapter is loaded once');
    await settle(tester);
    final (order, index) = position();
    if (!logic().isFinished) {
      expect((saved(data).ep, saved(data).page), (order, index));
    }
    await close(tester);
  });

  testWidgets('images of read chapters are released', (tester) async {
    final data = comic(List.filled(12, 15));
    await open_(tester, data);
    int most = 0;
    for (int i = 0; i < 300 && logic().order < 12; i++) {
      await scroll(tester, 700);
      most = max(most, PaintingBinding.instance.imageCache.currentSize);
    }
    expect(logic().order, 12);
    expect(FakeImage.loads, greaterThan(160));
    expect(most, lessThan(30));
    expect(tester.widgetList(find.byType(ComicImage)).length, lessThan(12));
    await close(tester);
  });

  testWidgets('jumping, the slider and turning by key stay in the chapter',
      (tester) async {
    final data = comic([5, 5, 5]);
    await open_(tester, data);
    await scrollUntil(tester, () => logic().order == 2);
    logic().jumpToPage(4);
    await tester.pump();
    await tester.pump();
    expect(position(), (2, 4));
    expect(tester.getTopLeft(pageImage(data, 2, 4)).dy, 0);
    logic().jumpToNextPage();
    await tester.pump();
    expect(tester.getTopLeft(pageImage(data, 2, 4)).dy, -600);
    logic().jumpToLastPage();
    await tester.pump();
    expect(tester.getTopLeft(pageImage(data, 2, 4)).dy, 0);
    logic().jumpToPage(1);
    await tester.pump();
    logic().jumpToLastPage();
    await tester.pump();
    await tester.pump();
    expect(position(), (1, 5));
    logic().jumpToChapter(3);
    await settle(tester);
    expect(position(), (3, 1));
    expect(tester.getTopLeft(pageImage(data, 3, 1)).dy, 0);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('pages turn automatically through the chapters', (tester) async {
    appdata.settings[33] = '1';
    for (final mode in ['1', '4', '5']) {
      appdata.settings[9] = mode;
      final data = comic([3, 2]);
      await open_(tester, data);
      logic().runningAutoPageTurning = true;
      logic().autoPageTurning();
      for (int i = 0; i < 200 && logic().runningAutoPageTurning; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(logic().runningAutoPageTurning, isFalse);
      expect(position(), (2, mode == '5' ? 1 : 2), reason: 'mode $mode');
      await close(tester);
    }
    appdata.settings[33] = '5';
  });

  testWidgets('auto page turning stops when hidden or paused, not inactive',
      (tester) async {
    appdata.settings[9] = '1';
    appdata.settings[33] = '1';
    final data = comic([4, 3]);
    await open_(tester, data);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    // Losing focus (inactive) keeps turning.
    logic().runningAutoPageTurning = true;
    logic().autoPageTurning();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(logic().runningAutoPageTurning, isTrue);
    expect(position(), (1, 2));

    // Hidden and paused stop turning and stay stopped after resuming.
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      logic().runningAutoPageTurning = true;
      logic().autoPageTurning();
      tester.binding.handleAppLifecycleStateChanged(state);
      expect(logic().runningAutoPageTurning, isFalse, reason: '$state');
      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(position(), (1, 2), reason: '$state');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (int i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(logic().runningAutoPageTurning, isFalse, reason: 'after $state');
      expect(position(), (1, 2), reason: 'after $state');
    }

    await close(tester);
    expect((saved(data).ep, saved(data).page), (1, 2));
    expect(saved(data).readEpisode, {1});
    appdata.settings[33] = '5';
  });

  testWidgets('without the setting the chapter ends with a button',
      (tester) async {
    appdata.settings[90] = '0';
    final data = comic([3, 3]);
    await open_(tester, data);
    await scrollUntil(tester, () => logic().showFloatingButtonValue == 1);
    await settle(tester);
    expect(find.byType(ChapterGap), findsNothing);
    expect(logic().order, 1);
    expect(data.requests, [1]);
    await tester.tap(find.byIcon(Icons.arrow_forward_ios));
    await settle(tester);
    expect(position(), (2, 1));

    // It can be changed while reading.
    logic().jumpToPage(2);
    await tester.pump();
    appdata.settings[90] = '1';
    logic().restartView();
    await settle(tester);
    expect(position(), (2, 2));
    expect(tester.getTopLeft(pageImage(data, 2, 2)).dy, 0);
    for (int i = 0; i < 3; i++) {
      await scroll(tester, -400);
      await settle(tester);
    }
    expect(position().$1, 1);
    appdata.settings[90] = '0';
    logic().restartView();
    await settle(tester);
    expect(position().$1, 1);
    expect(find.byType(ChapterGap), findsNothing);
    await close(tester);
  });

  for (final (mode, name, forward) in [
    ('1', 'left to right', const Offset(-400, 0)),
    ('2', 'right to left', const Offset(400, 0)),
    ('3', 'top to bottom', const Offset(0, -700)),
    ('5', 'two pages', const Offset(-400, 0)),
    ('6', 'two pages reversed', const Offset(400, 0)),
  ]) {
    testWidgets('turning pages enters the next chapter: $name', (tester) async {
      appdata.settings[9] = mode;
      final twoPage = mode == '5' || mode == '6';
      final data = comic([4, 5, 2]);
      await open_(tester, data);
      Future<void> turn(Offset offset) async {
        await tester.fling(find.byType(PhotoViewGallery), offset, 1500);
        for (int i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.byType(CircularProgressIndicator), findsNothing);
        }
      }

      expect(position(), (1, 1));
      for (int i = 0; i < (twoPage ? 1 : 3); i++) {
        await turn(forward);
      }
      expect(position(), (1, twoPage ? 3 : 4));
      await turn(forward);
      expect(position(), (2, 1));
      expect(galleryImage(data, 2, 1), findsWidgets);
      expect(find.text('第2话'), findsOneWidget);
      expect(saved(data).readEpisode, {1, 2});
      expect((saved(data).ep, saved(data).page), (2, 1));
      expect(data.requests, contains(2));

      await turn(-forward);
      expect(position(), (1, twoPage ? 3 : 4));
      expect(galleryImage(data, 1, 4), findsWidgets);
      expect((saved(data).ep, saved(data).page), (1, twoPage ? 3 : 4));
      expect(data.requests.where((e) => e == 1), hasLength(1));

      // to the end of the comic
      await turn(forward);
      for (int i = 0; i < (twoPage ? 3 : 5); i++) {
        await turn(forward);
      }
      expect(position(), (3, 1));
      if (!twoPage) await turn(forward);
      await tester.pump(const Duration(seconds: 3));
      await tester.fling(find.byType(PhotoViewGallery), forward, 1500);
      await tester.pump();
      expect(find.text('已读完'), findsWidgets);
      await settle(tester);
      await settle(tester);
      expect(position(), (3, twoPage ? 1 : 2));
      expect(logic().isBetweenChapters, isFalse);
      expect(logic().isFinished, isTrue);

      // and before its beginning
      logic().jumpToChapter(1);
      await settle(tester);
      await tester.fling(find.byType(PhotoViewGallery), -forward, 1500);
      await settle(tester);
      await settle(tester);
      expect(position(), (1, 1));
      expect(logic().isBetweenChapters, isFalse);
      await close(tester);
    });
  }

  testWidgets('a page waits for the next chapter', (tester) async {
    appdata.settings[9] = '1';
    final data = comic([2, 2]);
    data.broken.add(2);
    await open_(tester, data);
    const forward = Offset(-400, 0);
    final gallery = find.byType(PhotoViewGallery);
    await tester.fling(gallery, forward, 1500);
    await settle(tester);
    await tester.fling(gallery, forward, 1500);
    await settle(tester);
    expect(find.textContaining('no connection'), findsOneWidget);
    expect(position(), (1, 2));
    expect(logic().isBetweenChapters, isTrue);
    // back to the page before, not to the one before that
    logic().jumpToLastPage();
    await settle(tester);
    expect(galleryImage(data, 1, 2), findsWidgets);
    expect(logic().isBetweenChapters, isFalse);
    logic().jumpToNextPage();
    await settle(tester);
    data.broken.clear();
    final gate = data.gate = Completer();
    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('no connection'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(position(), (1, 2));
    gate.complete();
    await settle(tester);
    expect(position(), (2, 1));
    expect(galleryImage(data, 2, 1), findsWidgets);
    await close(tester);
  });

  testWidgets('without the setting pages turn as before', (tester) async {
    appdata.settings[9] = '1';
    appdata.settings[90] = '0';
    final data = comic([2, 3]);
    await open_(tester, data);
    final gallery = find.byType(PhotoViewGallery);
    for (int i = 0; i < 2; i++) {
      await tester.fling(gallery, const Offset(-400, 0), 1500);
      await settle(tester);
    }
    expect(position(), (2, 1));
    await tester.fling(gallery, const Offset(400, 0), 1500);
    await settle(tester);
    expect(position(), (1, 1));
    await close(tester);
  });

  testWidgets('a collected image keeps its chapter and page', (tester) async {
    final data = comic([2, 2]);
    await open_(tester, data);
    // page 2 of the first chapter and page 1 of the second one are visible
    await scroll(tester, 900);
    expect(position(), (1, 2));
    logic().tools = true;
    logic().update();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    Future<void> collect(String chapter) async {
      final before = ImageFavoriteManager.getAll()
          .where((e) => e.id == 'fake-${data.id}')
          .length;
      await tester.tap(find.byIcon(Icons.favorite_outline));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.descendant(
          of: find.byType(SimpleDialog), matching: find.text(chapter)));
      final watch = Stopwatch()..start();
      while (ImageFavoriteManager.getAll()
                  .where((e) => e.id == 'fake-${data.id}')
                  .length <=
              before &&
          watch.elapsed < const Duration(seconds: 10)) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 300));
      }
    }

    await collect('第2话');
    // The toast covers the button.
    await tester.pump(const Duration(seconds: 3));
    await collect('第1话');
    final images = ImageFavoriteManager.getAll()
        .where((e) => e.id == 'fake-${data.id}')
        .toList();
    expect({for (final e in images) (e.ep, e.page)}, {(2, 1), (1, 2)});
    for (final image in images) {
      expect(image.otherInfo['url'], '${data.id}/${image.ep}/${image.page}');
      expect(
          File('${App.dataPath}/images/${image.imagePath}').readAsStringSync(),
          image.otherInfo['url']);
    }
    await close(tester);
  });

  testWidgets('enhanced images replace the page they belong to',
      (tester) async {
    final data = comic([3, 3]);
    await open_(tester, data);
    await scrollUntil(tester, () => logic().order == 2);
    final page = ComicReadingPage(data, 0, 1);
    StateController.remove<ComicReadingPageLogic>();
    final first = logic().chapters[1]!, second = logic().chapters[2]!;
    final bytes = Uint8List(1);
    logic().hd.chapter = logic().chapters.epoch;
    logic().hd.ready[second.start + 1] = bytes;
    logic().hdEnabled = true;
    expect(page.createImageProvider(logic(), second, 1), MemoryImage(bytes));
    expect(page.createImageProvider(logic(), first, 1),
        FakeImage('${data.id}/1/2'));
    expect(page.createImageProvider(logic(), second, 0),
        FakeImage('${data.id}/2/1'));
    logic().hdEnabled = false;
    logic().hd.reset();
    await close(tester);
  });

  // A drag which moves nothing is fine, a chapter which never comes is not.
  Future<void> scrollToEnd(WidgetTester tester) async {
    for (int i = 0; i < 40; i++) {
      await scroll(tester, 400);
    }
    await settle(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('已读完'), findsOneWidget);
  }

  group('short chapters', () {
    testWidgets('of one page are passed one after another', (tester) async {
      final data = comic([1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
      await open_(tester, data);
      // Only what comes soon is loaded.
      expect(data.requests.length, inInclusiveRange(3, 7));
      final seen = <int>{};
      for (int i = 0; i < 40; i++) {
        await scroll(tester, 400);
        seen.add(logic().order);
      }
      await scrollToEnd(tester);
      expect(seen, {for (int i = 1; i <= 12; i++) i});
      expect(position(), (12, 1));
      expect(data.requests, [for (int i = 1; i <= 12; i++) i]);
      expect(saved(data).readEpisode, {for (int i = 1; i <= 12; i++) i});
      expect((saved(data).ep, saved(data).page), (0, 0));
      // and back
      for (int i = 0; i < 40 && position() != (1, 1); i++) {
        await scroll(tester, -400);
      }
      expect(position(), (1, 1));
      expect((saved(data).maxPage, data.requests.length), (1, 12));
      await close(tester);
    });

    testWidgets('are read when the last ones share a screen', (tester) async {
      final data = comic([3, 1, 1]);
      await open_(tester, data, size: const Size(500, 1700));
      await scrollToEnd(tester);
      expect(position(), (3, 1));
      expect(saved(data).readEpisode, {1, 2, 3});
      await close(tester);
    });

    testWidgets('may show the whole comic at once', (tester) async {
      final data = comic([1, 1, 1]);
      await open_(tester, data, size: const Size(500, 2600));
      await settle(tester);
      expect(find.text('已读完'), findsOneWidget);
      expect(data.requests, [1, 2, 3]);
      expect(position(), (3, 1));
      expect(logic().isFinished, isTrue);
      expect(saved(data).readEpisode, {1, 2, 3});
      await close(tester);
    });

    testWidgets('do not stop turning automatically', (tester) async {
      appdata.settings[33] = '1';
      for (final mode in ['1', '3', '4', '5']) {
        appdata.settings[9] = mode;
        final data = comic([6, 1, 1, 5]);
        await open_(tester, data);
        logic().runningAutoPageTurning = true;
        logic().autoPageTurning();
        for (int i = 0; i < 400 && logic().runningAutoPageTurning; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(logic().runningAutoPageTurning, isFalse, reason: 'mode $mode');
        expect(position(), (4, 5), reason: 'mode $mode');
        expect(saved(data).readEpisode, {1, 2, 3, 4});
        await close(tester);
      }
      appdata.settings[33] = '5';
    });

    for (final atEnd in [false, true]) {
      testWidgets(
          'follow when the setting is turned on '
          '${atEnd ? 'at the end' : 'at the beginning'}', (tester) async {
        appdata.settings[90] = '0';
        final data = comic([3, 1, 1, 2]);
        await open_(tester, data);
        for (int i = 0; atEnd && i < 5; i++) {
          await tester.dragFrom(const Offset(250, 450), const Offset(0, -250));
          await tester.pump();
        }
        expect(data.requests, [1]);
        expect(logic().showFloatingButtonValue, atEnd ? 1 : 0);
        appdata.settings[90] = '1';
        logic().restartView();
        await settle(tester);
        expect(find.byType(FloatingActionButton), findsNothing);
        expect(logic().showFloatingButtonValue, 0);
        await scrollToEnd(tester);
        expect(position(), (4, 2));
        expect(data.requests, [1, 2, 3, 4]);
        // off and on again, in the middle
        logic().jumpToChapter(2);
        await settle(tester);
        appdata.settings[90] = '0';
        logic().restartView();
        await settle(tester);
        expect(position(), (2, 1));
        expect(find.byType(ChapterGap), findsNothing);
        appdata.settings[90] = '1';
        logic().restartView();
        await scrollToEnd(tester);
        expect(position(), (4, 2));
        expect(data.requests.toSet().length, data.requests.length);
        await close(tester);
      });
    }

    for (final mode in ['1', '2', '3', '5', '6']) {
      testWidgets('turn quickly in both directions: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.implicitData[1] = '1';
        final data = comic([1, 3, 1, 1, 2, 1]);
        await open_(tester, data);
        final gallery = find.byType(PhotoViewGallery);
        final forward = switch (mode) {
          '3' => const Offset(0, -700),
          '2' || '6' => const Offset(400, 0),
          _ => const Offset(-400, 0)
        };
        final random = Random(3);
        for (int i = 0; i < 90; i++) {
          final back = i % 30 >= 20;
          await tester.fling(gallery, back ? -forward : forward, 2500);
          for (int j = random.nextInt(5); j > 0; j--) {
            await tester.pump(const Duration(milliseconds: 40));
          }
          expect(logic().urls, same(logic().chapters[logic().order]!.urls));
          expect(logic().index, inInclusiveRange(1, logic().length));
        }
        for (int i = 0; i < 40 && !logic().isFinished; i++) {
          logic().jumpToNextPage();
          await settle(tester);
        }
        expect(logic().order, 6);
        expect(saved(data).readEpisode, {1, 2, 3, 4, 5, 6});
        expect(data.requests.toSet().length, data.requests.length);
        await close(tester);
      });
    }
  });

  /// Pages of [ep] which can be seen now.
  Set<int> visiblePages(WidgetTester tester, FakeData data, int ep) => {
        for (int i = 1; i <= data.lengths[ep - 1]; i++)
          for (final element in galleryImage(data, ep, i).evaluate())
            if (tester.view.physicalSize.width > 0 &&
                tester
                    .getRect(find.byWidget(element.widget))
                    .deflate(1)
                    .overlaps(Offset.zero & tester.view.physicalSize))
              i
      };

  /// What is offered to be collected, saved and shared.
  Future<List<(int, int)>> offered(WidgetTester tester,
      [int choose = 0]) async {
    final page = tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
    (ReaderChapter, int)? result;
    page.selectImage().then((value) => result = value);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final choices = find.descendant(
        of: find.byType(SimpleDialog), matching: find.byType(ListTile));
    final count = choices.evaluate().length;
    final images = <(int, int)>[];
    if (count == 0) {
      if (result case final image?) images.add((image.$1.order, image.$2 + 1));
    } else {
      for (int i = 0; i < count; i++) {
        final tile = tester.widget<ListTile>(choices.at(i));
        // The chapter is named only if there are several of them.
        final chapter = (tile.subtitle as Text?)?.data;
        final eps = logic().data.eps?.values.toList();
        images.add((
          chapter == null ? logic().order : eps!.indexOf(chapter) + 1,
          int.parse((tile.title as Text).data!)
        ));
      }
      await tester.tap(choices.at(choose));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect((result!.$1.order, result!.$2 + 1), images[choose]);
    }
    return images;
  }

  for (final mode in ['5', '6']) {
    testWidgets('zooming after turning back to a chapter: mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final data = comic([6, 6]);
      await open_(tester, data, ep: 2);
      logic().jumpToLastPage();
      await settle(tester);
      await settle(tester);
      expect(position(), (1, 5));
      expect(visiblePages(tester, data, 1), {5, 6});
      final controller = logic().photoViewControllers[3]!;
      final scale = controller.scale!;
      appdata.settings[55] = '1';
      final gesture = await tester.startGesture(const Offset(180, 340));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      await settle(tester);
      expect(controller.scale, greaterThan(scale * 1.5));
      await gesture.up();
      await tester.pump();
      expect(tester.takeException(), isNull);
      await settle(tester);
      expect(controller.scale, closeTo(scale, 0.01));

      appdata.settings[55] = '0';
      appdata.settings[49] = '1';
      Future<void> doubleTap() async {
        await tester.tapAt(const Offset(180, 340));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(const Offset(180, 340));
        await tester.pump(const Duration(milliseconds: 300));
        await settle(tester);
      }

      await doubleTap();
      expect(tester.takeException(), isNull);
      expect(controller.scale, greaterThan(scale * 1.5));
      await doubleTap();
      expect(controller.scale, closeTo(scale, 0.01));
      appdata.settings[49] = '0';
      await close(tester);
    });

    for (final single in ['0', '1']) {
      testWidgets(
          'pages, history and images agree: mode $mode, '
          'first page ${single == '1' ? 'alone' : 'not alone'}',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.implicitData[1] = single;
        for (final length in [6, 7]) {
          final spreads = [
            if (single == '1') {1},
            for (int i = single == '1' ? 2 : 1; i <= length; i += 2)
              {i, if (i < length) i + 1}
          ];
          final data = comic([2, length, 2]);
          for (int page = 1; page <= length; page++) {
            final reason = 'page $page of $length';
            final spread = spreads.firstWhere((e) => e.contains(page));
            await open_(tester, data, ep: 2, page: page);
            expect(visiblePages(tester, data, 2), spread, reason: reason);
            expect(position(), (2, spread.first), reason: reason);
            await close(tester);
            expect((saved(data).ep, saved(data).page), (2, spread.first),
                reason: reason);

            // the same with the slider
            await open_(tester, data, ep: 2);
            logic().tools = true;
            logic().update();
            await settle(tester);
            await settle(tester);
            tester
                .widget<CustomSlider>(find.byType(CustomSlider))
                .onChanged(page.toDouble());
            await settle(tester);
            expect(visiblePages(tester, data, 2), spread, reason: reason);
            expect(position(), (2, spread.first), reason: reason);
            expect((saved(data).ep, saved(data).page), (2, spread.first),
                reason: reason);
            await close(tester);
          }
          // Both images can be collected.
          for (final spread in spreads) {
            await open_(tester, data, ep: 2, page: spread.first);
            for (int i = 0; i < spread.length; i++) {
              expect(await offered(tester, i),
                  [for (final page in spread) (2, page)]);
            }
            await close(tester);
          }
        }
      });
    }

    testWidgets('the first page can be shown alone while reading: mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final data = comic([7]);
      await open_(tester, data, page: 3, ep: 1);
      expect(visiblePages(tester, data, 1), {3, 4});
      logic().tools = true;
      logic().update();
      await settle(tester);
      await settle(tester);
      await tester.tap(find.byIcon(Icons.settings));
      await settle(tester);
      Future<void> toggle() async {
        final tile = find.ancestor(
            of: find.text('首页显示单张图片'), matching: find.byType(ListTile));
        tester
            .widget<Switch>(
                find.descendant(of: tile, matching: find.byType(Switch)))
            .onChanged!(appdata.implicitData[1] != '1');
        await settle(tester);
      }

      await toggle();
      expect(visiblePages(tester, data, 1), {2, 3});
      expect(position(), (1, 2));
      await toggle();
      expect(visiblePages(tester, data, 1), {1, 2});
      expect(position(), (1, 1));
      App.globalBack();
      await settle(tester);
      await close(tester);
    });
  }

  testWidgets('the last two pages finish the comic', (tester) async {
    appdata.settings[9] = '5';
    final data = comic([2, 4]);
    await open_(tester, data, ep: 2);
    logic().jumpToNextPage();
    await settle(tester);
    expect(visiblePages(tester, data, 2), {3, 4});
    expect(logic().isFinished, isTrue);
    expect((saved(data).ep, saved(data).page), (0, 0));
    await close(tester);
  });

  group('the position is kept', () {
    void expectSaved(FakeData data, int ep, int page, int max, Set<int> read) {
      final history = saved(data);
      expect((history.ep, history.page, history.maxPage), (ep, page, max));
      expect(history.readEpisode, read);
      // not only in the memory
      final row = HistoryManager()
          .getAll()
          .firstWhere((element) => element.target == data.id);
      expect((row.ep, row.page, row.maxPage), (ep, page, max));
      expect(row.readEpisode, read);
    }

    for (final mode in ['1', '4', '5']) {
      testWidgets('until a chosen chapter is shown: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        // The second chapter is long, the third one is not loaded in advance.
        final data = comic([5, 30, 4]);
        data.broken.add(3);
        await open_(tester, data, page: 1, ep: 1);
        logic().jumpToPage(3);
        await settle(tester);
        expect(position(), (1, 3));
        expectSaved(data, 1, 3, 5, {1});

        // it fails
        logic().jumpToChapter(3);
        await settle(tester);
        expect(find.textContaining('no connection'), findsOneWidget);
        expectSaved(data, 1, 3, 5, {1});
        await close(tester);
        expectSaved(data, 1, 3, 5, {1});

        // the reader is closed too early
        data.broken.clear();
        await open_(tester, data, page: 3, ep: 1);
        final gate = data.gate = Completer();
        logic().jumpToChapter(3);
        await settle(tester);
        expectSaved(data, 1, 3, 5, {1});
        await close(tester);
        gate.complete();
        await settle(tester);
        expectSaved(data, 1, 3, 5, {1});

        // it succeeds after another try
        data.broken.add(3);
        await open_(tester, data, page: 3, ep: 1);
        logic().jumpToChapter(3);
        await settle(tester);
        data.broken.clear();
        await tester.tap(find.text('重试'));
        await settle(tester);
        expect(position(), (3, 1));
        expectSaved(data, 3, 1, 4, {1, 3});
        await close(tester);
        expectSaved(data, 3, 1, 4, {1, 3});
      });
    }

    testWidgets('if the reader cannot show anything', (tester) async {
      final data = comic([5, 4]);
      await open_(tester, data, page: 2, ep: 2);
      await close(tester);
      expectSaved(data, 2, 2, 4, {2});
      data.broken.add(1);
      await open_(tester, data, page: 1, ep: 1);
      await close(tester);
      expectSaved(data, 2, 2, 4, {2});
    });

    /// Images of the chapter which is entered are still loading.
    void hold(FakeData data, [Object page = '']) =>
        FakeImage.held.add('${data.id}/2/$page');

    /// Images which are loaded now must not change anything any more.
    Future<void> loadLate(WidgetTester tester) async {
      FakeImage.release();
      await settle(tester);
    }

    /// How often [data] was written to the database after this call.
    int Function() countWrites(FakeData data) {
      final db = sqlite3.open('${App.dataPath}/history.db');
      db.execute('create table writes (target text);');
      db.execute('create trigger count_writes after update on history '
          'begin insert into writes values (new.target); end;');
      addTearDown(() {
        db.execute('drop trigger count_writes;');
        db.execute('drop table writes;');
        db.dispose();
      });
      return () => db.select('select count(*) as n from writes '
          'where target = ?;', [data.id]).first['n'] as int;
    }

    for (final mode in ['1', '4', '5']) {
      testWidgets('until the image of a chosen chapter is shown: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        final data = comic([6, 5, 3]);
        hold(data);
        await open_(tester, data, page: 3, ep: 1);
        expectSaved(data, 1, 3, 6, {1});
        logic().openEpsView();
        await settle(tester);
        await tester.tap(find.text('第2话').last);
        // The reader does not wait.
        await tester.pump();
        expect(position(), (2, 1));
        await settle(tester);
        expect(position(), (2, 1));
        expect(find.byType(CircularProgressIndicator), findsWidgets);
        expectSaved(data, 1, 3, 6, {1});
        await close(tester);
        expectSaved(data, 1, 3, 6, {1});
        await loadLate(tester);
        expectSaved(data, 1, 3, 6, {1});
      });

      testWidgets('while the image fails, then changed once: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        var data = comic([6, 1, 5]);
        FakeImage.broken.add('${data.id}/2/1');
        Future<void> choose() async {
          logic().jumpToChapter(2);
          await settle(tester);
          // reported by the one who loads images in advance
          tester.takeException();
          expect(position(), (2, 1));
          expect(find.text('Retry'), findsOneWidget);
          expectSaved(data, 1, 3, 6, {1});
        }

        await open_(tester, data, page: 3, ep: 1);
        tester.takeException();
        await choose();
        await close(tester);
        expectSaved(data, 1, 3, 6, {1});

        // Everything is read again from the database.
        data = FakeData(data.id, data.lengths);
        await open_(tester, data, page: saved(data).page, ep: saved(data).ep);
        tester.takeException();
        expect(position(), (1, 3));
        await choose();
        final writes = countWrites(data);
        FakeImage.broken.clear();
        hold(data);
        await tester.tap(find.text('Retry'));
        await settle(tester);
        expectSaved(data, 1, 3, 6, {1});
        expect(writes(), 0);
        FakeImage.release();
        await settle(tester);
        await settle(tester);
        expect(find.text('Retry'), findsNothing);
        expectSaved(data, 2, 1, 1, {1, 2});
        expect(writes(), 1);
        await close(tester);
        expectSaved(data, 2, 1, 1, {1, 2});
      });
    }

    for (final mode in ['1', '4']) {
      testWidgets('when another chapter is chosen before: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        final data = comic([6, 5, 3]);
        hold(data);
        await open_(tester, data, page: 3, ep: 1);
        logic().jumpToChapter(2);
        await settle(tester);
        logic().jumpToChapter(3);
        await settle(tester);
        expect(position(), (3, 1));
        expectSaved(data, 3, 1, 3, {1, 3});
        await loadLate(tester);
        expectSaved(data, 3, 1, 3, {1, 3});
        await close(tester);
        expectSaved(data, 3, 1, 3, {1, 3});
      });
    }

    testWidgets('until an image is shown after scrolling to it',
        (tester) async {
      var data = comic([5, 6, 2]);
      hold(data);
      await open_(tester, data, page: 4, ep: 1);
      for (int i = 0; i < 6; i++) {
        await scroll(tester, 320);
      }
      await settle(tester);
      expect(position(), (2, 2));
      expectSaved(data, 1, 5, 5, {1});
      await close(tester);
      expectSaved(data, 1, 5, 5, {1});
      await loadLate(tester);
      expectSaved(data, 1, 5, 5, {1});

      data = FakeData(data.id, data.lengths);
      await open_(tester, data, page: saved(data).page, ep: saved(data).ep);
      expect(position(), (1, 5));
      await scrollUntil(tester, () => logic().order == 2);
      expectSaved(data, 2, 1, 6, {1, 2});
      await close(tester);
    });

    for (final (mode, last, forward) in [
      ('1', 4, const Offset(-400, 0)),
      ('5', 3, const Offset(-400, 0)),
      ('6', 3, const Offset(400, 0)),
    ]) {
      testWidgets('until an image is shown after turning to it: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        final data = comic([4, 4]);
        hold(data);
        Future<void> turn() async {
          await tester.fling(find.byType(PhotoViewGallery), forward, 1500);
          await settle(tester);
          await settle(tester);
          expect(position(), (2, 1));
        }

        await open_(tester, data, page: 4, ep: 1);
        expectSaved(data, 1, last, 4, {1});
        await turn();
        expectSaved(data, 1, last, 4, {1});
        await close(tester);
        expectSaved(data, 1, last, 4, {1});
        await loadLate(tester);
        expectSaved(data, 1, last, 4, {1});

        await open_(tester, data, page: last, ep: 1);
        await turn();
        expectSaved(data, 2, 1, 4, {1, 2});
        await close(tester);
      });
    }

    testWidgets('although a short chapter cannot reach the top',
        (tester) async {
      final data = comic([6, 1]);
      hold(data);
      for (final wait in [false, true]) {
        await open_(tester, data, page: 3, ep: 1);
        logic().jumpToChapter(2);
        await settle(tester);
        // The last page of the first chapter is above it.
        expect(tester.getTopLeft(pageImage(data, 2, 1)).dy, greaterThan(0));
        expectSaved(data, 1, 3, 6, {1});
        expect(position(), (2, 1));
        if (wait) {
          final writes = countWrites(data);
          FakeImage.release();
          await settle(tester);
          expect(position(), (2, 1));
          // This was the last page of the comic.
          expectSaved(data, 0, 0, 1, {1, 2});
          expect(writes(), 1);
        }
        await close(tester);
      }
      expectSaved(data, 0, 0, 1, {1, 2});
    });

    testWidgets('when the comic is opened at another chapter', (tester) async {
      final data = comic([6, 5, 3]);
      await open_(tester, data, page: 3, ep: 1);
      await close(tester);
      hold(data);
      await open_(tester, data, ep: 2);
      expect(position(), (2, 1));
      expectSaved(data, 1, 3, 6, {1});
      await close(tester);
      expectSaved(data, 1, 3, 6, {1});
    });

    testWidgets('until both of the last two pages are shown', (tester) async {
      appdata.settings[9] = '5';
      final data = comic([2, 4]);
      hold(data, 4);
      await open_(tester, data, ep: 2);
      logic().jumpToNextPage();
      await settle(tester);
      expectSaved(data, 2, 3, 4, {2});
      FakeImage.release();
      await settle(tester);
      expectSaved(data, 0, 0, 4, {2});
      await close(tester);
    });
  });

  for (final mode in ['1', '4', '5']) {
    testWidgets('a failed chapter is not requested again: mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final data = comic([15, 2]);
      data.broken.add(2);
      await open_(tester, data);
      for (int i = 2; i <= 15; i++) {
        logic().jumpToPage(i);
        await settle(tester);
      }
      for (int i = 14; i > 4; i--) {
        logic().jumpToPage(i);
        await settle(tester);
      }
      expect(data.requests, [1, 2]);
      logic().jumpToPage(15);
      await settle(tester);
      if (mode != '4') logic().jumpToNextPage();
      await settle(tester);
      for (int i = 0; mode == '4' && i < 3; i++) {
        await scroll(tester, 400);
      }
      expect(data.requests, [1, 2]);
      data.broken.clear();
      await tester.tap(find.text('重试'));
      await settle(tester);
      expect(data.requests, [1, 2, 2]);
      expect(logic().chapters[2], isNotNull);
      await close(tester);
    });
  }

  testWidgets('nothing is loaded after the reader was closed',
      (tester) async {
    // while the first chapter is loading
    final data = comic([3, 3, 3]);
    var gate = data.gate = Completer();
    await open_(tester, data);
    var old = logic();
    await close(tester);
    gate.complete();
    await settle(tester);
    expect(data.requests, [1]);
    expect(old.urls, isEmpty);
    expect(old.chapters.isEmpty, isTrue);

    // while the next one is
    data.gate = null;
    data.requests.clear();
    await open_(tester, data);
    gate = data.gate = Completer();
    logic().chapters.clear();
    logic().jumpToChapter(1);
    await settle(tester);
    data.requests.clear();
    old = logic();
    await close(tester);
    gate.complete();
    await settle(tester);
    expect(data.requests, isEmpty);
    expect(old.chapters.isEmpty, isTrue);
    await old.chapters.extend(2);
    expect(data.requests, isEmpty);
  });

  for (final mode in ['1', '3', '6']) {
    testWidgets('there is no image to collect at a failed chapter: mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final data = comic([2, 2]);
      data.broken.add(2);
      await open_(tester, data);
      for (int i = 0; i < 2; i++) {
        logic().jumpToNextPage();
        await settle(tester);
      }
      expect(find.textContaining('no connection'), findsOneWidget);
      expect(await offered(tester), isEmpty);
      logic().tools = true;
      logic().update();
      await settle(tester);
      await settle(tester);
      for (final icon in [
        Icons.favorite_outline,
        Icons.save_alt,
        Icons.share
      ]) {
        await tester.tap(find.byIcon(icon));
        final watch = Stopwatch()..start();
        while (find.text('屏幕上没有图片').evaluate().isEmpty &&
            watch.elapsed < const Duration(seconds: 10)) {
          await tester
              .runAsync(() => Future.delayed(const Duration(milliseconds: 20)));
          await settle(tester);
        }
        expect(find.text('屏幕上没有图片'), findsWidgets);
        // The toast covers the buttons.
        await tester.pump(const Duration(seconds: 3));
        await settle(tester);
      }
      expect(
          ImageFavoriteManager.getAll().where((e) => e.id == 'fake-${data.id}'),
          isEmpty);
      // The page before can be collected.
      logic().jumpToLastPage();
      await settle(tester);
      await tester.pump(const Duration(seconds: 3));
      expect(await offered(tester),
          mode == '6' ? [(1, 1), (1, 2)] : [(1, 2)]);
      await close(tester);
    });
  }

  testWidgets('settings change while reading', (tester) async {
    final data = comic([4, 1, 1, 6]);
    await open_(tester, data);
    final options = ['从左至右', '从右至左', '从上至下', '从上至下(连续)', '双页', '双页(反向)'];
    Future<void> openSettings() async {
      logic().tools = true;
      logic().update();
      await settle(tester);
      await settle(tester);
      await tester.tap(find.byIcon(Icons.settings));
      await settle(tester);
    }

    for (final mode in [1, 4, 5, 2, 6, 3, 4]) {
      await openSettings();
      await tester.tap(find.text('阅读模式'));
      await settle(tester);
      await tester.tap(find.widgetWithText(ListTile, options[mode - 1]));
      await settle(tester);
      expect(logic().readingMethod.index, mode - 1);
      expect(position(), (1, 1));
      expect(visiblePages(tester, data, 1), contains(1));

      // The next chapters follow only while the setting is on.
      logic().jumpToPage(3);
      await settle(tester);
      for (final on in [false, true]) {
        await openSettings();
        final toggle = find.descendant(
            of: find.widgetWithText(ListTile, '自动接续下一章'),
            matching: find.byType(Switch));
        await tester.ensureVisible(toggle);
        await settle(tester);
        await tester.tap(toggle);
        await settle(tester);
        App.globalBack();
        await settle(tester);
        logic().tools = false;
        logic().update();
        await settle(tester);
        expect(logic().autoNextChapter, on);
        expect(position(), (1, 3), reason: 'mode $mode');
        expect(visiblePages(tester, data, 1), contains(3));
      }
      for (int i = 0; i < 20 && !logic().isFinished; i++) {
        logic().jumpToNextPage();
        await settle(tester);
      }
      expect(logic().order, 4, reason: 'mode $mode');
      expect(visiblePages(tester, data, 4), contains(6), reason: 'mode $mode');
      logic().jumpToChapter(1);
      await settle(tester);
    }
    expect(data.requests.toSet().length, data.requests.length);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('the slider reaches the end of the last chapter',
      (tester) async {
    final data = comic([2, 4]);
    await open_(tester, data, ep: 2);
    logic().jumpToPage(4);
    await settle(tester);
    // The page is at the bottom, the one before is at the top.
    expect(tester.getTopLeft(pageImage(data, 2, 4)).dy, greaterThan(0));
    expect(position(), (2, 4));
    logic().jumpToPage(3);
    await settle(tester);
    expect(position(), (2, 3));
    // Going on where nothing moves any more
    await scroll(tester, 400);
    await scroll(tester, 400);
    expect(position(), (2, 4));
    await close(tester);
  });

  /// Shows all pages with another aspect ratio.
  Future<void> usePicture(WidgetTester tester, int width, int height) async {
    final old = _picture;
    addTearDown(() => _picture = old);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
        Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
        Paint()..color = Colors.blue);
    _picture = (await tester
        .runAsync(() => recorder.endRecording().toImage(width, height)))!;
  }

  group('images which are not loaded', () {
    const delay = Duration(seconds: 2);

    for (final (name, width, height, second) in [
      ('usual', 10, 14, true),
      ('long', 10, 30, false),
    ]) {
      testWidgets('are not read, then $name ones are out of the screen',
          (tester) async {
        await usePicture(tester, width, height);
        final data = comic([1, 1], delay: delay);
        await open_(tester, data, size: const Size(500, 844));
        // Both placeholders fit into the screen.
        expect(find.byType(CircularProgressIndicator), findsNWidgets(2));
        expect(logic().scrollController.position.maxScrollExtent, 0);
        expect(position(), (1, 1));
        expect(logic().isFinished, isFalse);
        // Nothing was shown yet.
        expect(saved(data).readEpisode, isEmpty);

        for (int i = 0; i < 4; i++) {
          await settle(tester);
        }
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.getTopLeft(pageImage(data, 2, 1)).dy < 844, second);
        expect(position(), (1, 1));
        expect(logic().isFinished, isFalse);
        expect(saved(data).readEpisode, {1});
        expect(await offered(tester), [(1, 1), if (second) (2, 1)]);
        await close(tester);
        expect(saved(data).readEpisode, {1});

        // They are read when they are seen.
        await open_(tester, data, size: const Size(500, 844));
        for (int i = 0; i < 4; i++) {
          await settle(tester);
        }
        await scrollToEnd(tester);
        expect(position(), (2, 1));
        await close(tester);
        expect(saved(data).readEpisode, {1, 2});
      });
    }

    testWidgets('are read when the whole comic fits after that',
        (tester) async {
      await usePicture(tester, 10, 6);
      final data = comic([1, 1], delay: delay);
      await open_(tester, data);
      expect(position(), (1, 1));
      expect(saved(data).readEpisode, isEmpty);
      for (int i = 0; i < 4; i++) {
        await settle(tester);
      }
      expect(position(), (2, 1));
      expect(logic().isFinished, isTrue);
      expect(await offered(tester), [(1, 1), (2, 1)]);
      await close(tester);
      expect(saved(data).readEpisode, {1, 2});
      expect((saved(data).ep, saved(data).page), (0, 0));
    });

    for (final failed in [1, 2]) {
      testWidgets('because chapter $failed failed are not read',
          (tester) async {
        await usePicture(tester, 10, 6);
        final data = comic([1, 1], delay: delay);
        final name = '${data.id}/$failed/1';
        FakeImage.broken.add(name);
        await open_(tester, data);
        for (int i = 0; i < 4; i++) {
          await settle(tester);
        }
        expect(find.text('broken image'), findsOneWidget);
        // reported by the one who loads images in advance
        expect(tester.takeException(), anyOf(isNull, 'broken image'));
        expect(position(), (1, 1));
        // A chapter whose image failed was not seen.
        final read = failed == 1 ? <int>{} : {1};
        expect(saved(data).readEpisode, read);
        await close(tester);
        expect(saved(data).readEpisode, read);

        await open_(tester, data);
        for (int i = 0; i < 4; i++) {
          await settle(tester);
        }
        expect(tester.takeException(), anyOf(isNull, 'broken image'));
        FakeImage.broken.clear();
        await tester.tap(find.text('Retry'));
        for (int i = 0; i < 4; i++) {
          await settle(tester);
        }
        expect(position(), (2, 1));
        await close(tester);
        expect(saved(data).readEpisode, {1, 2});
      });
    }

    testWidgets('are not read by scrolling over them', (tester) async {
      final data = comic([3, 1, 1], delay: const Duration(seconds: 4));
      await open_(tester, data);
      for (int i = 0; i < 6; i++) {
        await scroll(tester, 450);
      }
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      expect(saved(data).readEpisode, isEmpty);
      for (int i = 0; i < 6; i++) {
        await settle(tester);
      }
      // Only what is at the top or was passed is read.
      final order = logic().order;
      expect(order, lessThan(3));
      expect(saved(data).readEpisode, {for (int i = 1; i <= order; i++) i});
      await scrollToEnd(tester);
      await close(tester);
      expect(saved(data).readEpisode, {1, 2, 3});
    });

    testWidgets('keep the size of the image they replace', (tester) async {
      final data = comic([2, 2]);
      await open_(tester, data);
      final size = tester.getSize(pageImage(data, 1, 1));
      final second = tester.getRect(pageImage(data, 1, 2));
      logic().hd.chapter = logic().chapters.epoch;
      logic().hd.ready[0] = Uint8List(1);
      logic().hdEnabled = true;
      logic().update();
      await tester.pump();
      final enhanced = find.byWidgetPredicate(
          (widget) => widget is ComicImage && widget.image is MemoryImage);
      expect(tester.getSize(enhanced), size);
      expect(tester.getRect(pageImage(data, 1, 2)), second);
      expect(position(), (1, 1));
      logic().hdEnabled = false;
      logic().hd.reset();
      logic().update();
      await settle(tester);
      await close(tester);
    });
  });

  group('every comic of a series keeps what was shown', () {
    SeriesReadingData series(List<FakeData> comics) =>
        SeriesReadingData('series', [
          for (final (i, data) in comics.indexed) SeriesChapter(data, 1, '$i')
        ]);

    /// Reads everything again from the database.
    SeriesReadingData reopen(List<FakeData> comics) =>
        series([for (final data in comics) FakeData(data.id, data.lengths)]);

    void expectSaved(List<FakeData> comics, List<(int, int, int?)> positions,
        Set<int> read) {
      for (final (i, data) in comics.indexed) {
        final history = saved(data);
        expect((history.ep, history.page, history.maxPage), positions[i],
            reason: 'comic $i');
        expect(history.readEpisode, read.contains(i) ? {1} : isEmpty,
            reason: 'comic $i');
      }
    }

    testWidgets('when short ones are passed at once', (tester) async {
      await usePicture(tester, 10, 6);
      final comics = [
        comic([6]),
        comic([1]),
        comic([1])
      ];
      await open_(tester, series(comics), size: const Size(500, 900));
      for (int i = 0; i < 28; i++) {
        await scroll(tester, 110);
      }
      await settle(tester);
      expect(position(), (3, 1));
      // the second one was never at the top
      expect(tester.getTopLeft(pageImage(comics[1], 1, 1)).dy, greaterThan(0));
      expectSaved(comics, [(1, 6, 6), (1, 1, 1), (0, 0, 1)], {0, 1, 2});
      await close(tester);
      expectSaved(comics, [(1, 6, 6), (1, 1, 1), (0, 0, 1)], {0, 1, 2});
      // The series was finished.
      expect(reopen(comics).resume, (1, 0));
    });

    testWidgets('and goes on with the last one', (tester) async {
      await usePicture(tester, 10, 6);
      final comics = [
        comic([3]),
        comic([1]),
        comic([1]),
        comic([12]),
        comic([1])
      ];
      await open_(tester, series(comics), size: const Size(500, 1300));
      logic().jumpToPage(2);
      await settle(tester);
      expect(position(), (1, 2));
      expectSaved(
          comics,
          [(1, 2, 3), (0, 0, null), (0, 0, null), (0, 0, null), (0, 0, null)],
          {0});
      // More than two comics in one step
      final controller = logic().scrollController;
      controller.jumpTo(controller.offset + 1400);
      await settle(tester);
      expect(position(), (4, 1));
      expectSaved(comics,
          [(1, 2, 3), (1, 1, 1), (1, 1, 1), (1, 1, 12), (0, 0, null)], {0, 1, 2, 3});
      expect(reopen(comics).resume, (4, 1));
      await close(tester);
      expect(reopen(comics).resume, (4, 1));
      expect(saved(comics[4]).readEpisode, isEmpty);
    });

    testWidgets('but not placeholders', (tester) async {
      final comics = [
        for (final length in [1, 1, 1])
          comic([length], delay: const Duration(seconds: 2))
      ];
      await open_(tester, series(comics), size: const Size(500, 1300));
      // All placeholders are on the screen.
      expect(logic().scrollController.position.maxScrollExtent, 0);
      // Nothing was shown yet.
      expectSaved(comics, [(0, 0, null), (0, 0, null), (0, 0, null)], {});
      final first = [(1, 1, 1), (0, 0, null), (0, 0, null)];
      for (int i = 0; i < 4; i++) {
        await settle(tester);
      }
      expectSaved(comics, first, {0});
      await close(tester);
      expectSaved(comics, first, {0});
      expect(reopen(comics).resume, (1, 1));
    });

    for (final mode in ['1', '4']) {
      testWidgets('but not the next one while it is loading: mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        final comics = [
          comic([5]),
          comic([8]),
          comic([3])
        ];
        FakeImage.held.add('${comics[1].id}/');
        await open_(tester, series(comics), page: 5, ep: 1);
        if (mode == '1') {
          await tester.fling(
              find.byType(PhotoViewGallery), const Offset(-400, 0), 1500);
          await settle(tester);
        } else {
          for (int i = 0; i < 4; i++) {
            await scroll(tester, 320);
          }
        }
        await settle(tester);
        expect(logic().order, 2);
        final first = [(1, 5, 5), (0, 0, null), (0, 0, null)];
        expectSaved(comics, first, {0});
        await close(tester);
        expectSaved(comics, first, {0});
        expect(reopen(comics).resume, (1, 5));
        FakeImage.release();
        await settle(tester);
        expectSaved(comics, first, {0});
      });
    }

    testWidgets('and goes on with a passed one while the next one is loading',
        (tester) async {
      await usePicture(tester, 10, 6);
      final comics = [
        comic([6]),
        comic([1]),
        comic([3])
      ];
      FakeImage.held.add('${comics[2].id}/');
      await open_(tester, series(comics), page: 6, ep: 1);
      // The second one is not at the top at any time.
      final controller = logic().scrollController;
      controller.jumpTo(controller.offset + 800);
      await settle(tester);
      expect(position(), (3, 1));
      final positions = [(1, 6, 6), (1, 1, 1), (0, 0, null)];
      expectSaved(comics, positions, {0, 1});
      await close(tester);
      expectSaved(comics, positions, {0, 1});
      expect(reopen(comics).resume, (2, 1));
    });
  });
}
