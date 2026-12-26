import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart' show sqlite3;

/// Minimal valid 1x1 PNG bytes so real file-type / image-save checks work.
final Uint8List kTinyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// Shared fake image provider supporting instant load, delayed load,
/// staggered delay, held (spinning indefinitely until released), and failure.
class FakeImage extends ImageProvider<FakeImage> {
  FakeImage(this.name, [this.delay]);

  final String name;
  final Duration? delay;

  static late ui.Image picture;
  static int loads = 0;

  /// Exact image names (`$id/$ep/$page`) that fail to load.
  static final broken = <String>{};

  /// Prefixes of image names held in loading state until released.
  static final held = <String>{};

  static final Map<String, Completer<void>> _gates = {};

  static void reset() {
    loads = 0;
    broken.clear();
    releaseAll();
    PaintingBinding.instance.imageCache.clear();
  }

  static void hold(String prefix) {
    held.add(prefix);
  }

  static void releasePrefix(String prefix) {
    held.remove(prefix);
    final gate = _gates.remove(prefix);
    if (gate != null && !gate.isCompleted) {
      gate.complete();
    }
  }

  static void releaseAll() {
    held.clear();
    final pending = _gates.values.toList();
    _gates.clear();
    for (final gate in pending) {
      if (!gate.isCompleted) gate.complete();
    }
  }

  @override
  Future<FakeImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(FakeImage key, ImageDecoderCallback decode) {
    loads++;
    final matchedPrefix = held.where(name.startsWith).firstOrNull;
    if (matchedPrefix != null) {
      final gate = _gates.putIfAbsent(matchedPrefix, Completer<void>.new);
      return _SafeDeferredCompleter(gate.future.then((_) {
        if (broken.contains(name)) {
          PaintingBinding.instance.imageCache.evict(key);
          throw 'broken image';
        }
        return ImageInfo(image: picture.clone(), debugLabel: name);
      }));
    }
    if (broken.contains(name)) {
      return _SafeDeferredCompleter(
        Future.delayed(delay ?? Duration.zero, () {
          PaintingBinding.instance.imageCache.evict(key);
          throw 'broken image';
        }),
      );
    }
    final info = ImageInfo(image: picture.clone(), debugLabel: name);
    if (delay == null) {
      return OneFrameImageStreamCompleter(SynchronousFuture(info));
    }
    return _SafeDeferredCompleter(Future.delayed(delay!, () => info));
  }

  @override
  bool operator ==(Object other) => other is FakeImage && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => 'FakeImage($name)';
}

/// Completer that safely ignores late image completions after all listeners
/// have been removed (e.g., when a test releases held images after reader exit).
class _SafeDeferredCompleter extends ImageStreamCompleter {
  _SafeDeferredCompleter(Future<ImageInfo> future) {
    future.then(
      (info) {
        if (hasListeners) {
          setImage(info);
        } else {
          info.dispose();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (hasListeners) {
          reportError(
            context: ErrorDescription('resolving fake image'),
            exception: error,
            stack: stack,
          );
        }
      },
    );
  }
}

/// Configurable fake [ReadingData] with per-chapter error injection, gates,
/// request tracking, and optional per-image delay.
class FakeReadingData extends ReadingData {
  FakeReadingData(
    this.id,
    this.lengths, {
    this.chapters = true,
    this.delay,
    this.imageDelayOf,
    this.comicTitle = 'Comic',
  });

  final List<int> lengths;
  final bool chapters;
  final Duration? delay;
  final Duration? Function(int ep, int page)? imageDelayOf;
  final String comicTitle;

  /// Chapters (1-based) whose URL fetch fails.
  final broken = <int>{};

  /// Chapters (1-based) that return an empty URL list.
  final empty = <int>{};

  /// Every `loadEpNetwork` invocation in call order.
  final requests = <int>[];

  /// Optional global gate blocking `loadEpNetwork`.
  Completer<void>? gate;

  /// Optional per-chapter gate blocking `loadEpNetwork(ep)`.
  final chapterGates = <int, Completer<void>>{};

  /// Image files requested via `loadImageNetwork` (favorite/save/share).
  final loadedImageFiles = <String>[];

  @override
  final String id;

  @override
  String get title => comicTitle;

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
    final chapterGate = chapterGates[ep];
    if (chapterGate != null) {
      await chapterGate.future;
    }
    if (broken.contains(ep)) return const Res.error('no connection');
    if (empty.contains(ep)) return const Res([]);
    return Res([for (int i = 1; i <= lengths[ep - 1]; i++) '$id/$ep/$i']);
  }

  @override
  ImageProvider createImageProvider(int ep, int page, String url) {
    expect(url, '$id/$ep/${page + 1}');
    final d = imageDelayOf != null ? imageDelayOf!(ep, page) : delay;
    return FakeImage(url, d);
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    loadedImageFiles.add(url);
    final file = File('${App.dataPath}/source/$id/$ep/${page + 1}.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync([...kTinyPngBytes, ...utf8.encode('|$url')]);
    return Stream.value(DownloadProgress(1, 1, url, file.path));
  }
}

class FakeHistoryModel with HistoryMixin {
  FakeHistoryModel(this.target, {this.title = 'Comic'});

  @override
  final String target;
  @override
  final String title;
  @override
  String? get subTitle => '';
  @override
  String get cover => '';
  @override
  HistoryType get historyType => const HistoryType(99);
}

/// Snapshot read directly from SQLite `history.db` (independent of memory cache).
class DbHistorySnapshot {
  const DbHistorySnapshot({
    required this.ep,
    required this.page,
    required this.maxPage,
    required this.readEpisode,
    required this.timeMs,
  });

  final int ep;
  final int page;
  final int? maxPage;
  final Set<int> readEpisode;
  final int timeMs;

  @override
  String toString() =>
      'DbHistory(ep=$ep, page=$page, maxPage=$maxPage, read=$readEpisode)';
}

/// Shared harness for reader acceptance tests. Uses an isolated temp dir and
/// cleans up after tests.
class ReaderTestHarness {
  late Directory root;
  int _comicSeq = 0;

  Future<void> setUpAll() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    appdata.settings[50] = 'cn';
    root = Directory.systemTemp.createTempSync('pica-reader-exam-');
    if (Platform.isWindows) {
      sqlite_open.open.overrideFor(
        sqlite_open.OperatingSystem.windows,
        () => DynamicLibrary.open('winsqlite3.dll'),
      );
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => root.path,
    );
    await App.init();
    await AppTranslation.init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    await DownloadManager().init();
    FakeImage.picture = await createPicture(10, 14);
  }

  Future<void> tearDownAll() async {
    // The queue is saved a second after the start.
    DownloadManager().dispose();
    await DownloadManager().idle;
    try {
      if (root.existsSync()) {
        root.deleteSync(recursive: true);
      }
    } on FileSystemException {
      // SQLite handle may remain open until process exit on Windows.
    }
  }

  void resetSettings() {
    appdata.settings[0] = '1'; // tap to turn page
    appdata.settings[4] = '0'; // wide-screen corner buttons
    appdata.settings[7] = '0'; // volume keys
    appdata.settings[9] = '4'; // reading mode (default continuous)
    appdata.settings[14] = '0'; // keep screen on
    appdata.settings[18] = '0'; // reduce brightness
    appdata.settings[28] = '2'; // preload count
    appdata.settings[33] = '1'; // auto page turn interval (1s for fast tests)
    appdata.settings[40] = '25'; // tap range %
    appdata.settings[41] = '0'; // BoxFit.contain
    appdata.settings[43] = '1'; // limit image max width
    appdata.settings[49] = '0'; // double tap zoom
    appdata.settings[54] = '0'; // move local favorite on read end
    appdata.settings[55] = '0'; // long press zoom
    appdata.settings[57] = '1'; // show page info
    appdata.settings[70] = '0'; // reverse tap
    appdata.settings[76] = '0'; // orientation lock
    appdata.settings[81] = '0'; // dark background
    appdata.settings[90] = '1'; // auto next chapter
    appdata.implicitData[1] = '0'; // two-page first page single
    FakeImage.reset();
    TapController.ignoreNextTap = false;
    TapController.fingers = 0;
    TapController.onTapUpReplacement = null;
  }

  Future<ui.Image> createPicture(int width, int height) async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
      Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      Paint()..color = Colors.blue,
    );
    return recorder.endRecording().toImage(width, height);
  }

  Future<void> usePicture(WidgetTester tester, int width, int height) async {
    final old = FakeImage.picture;
    addTearDown(() => FakeImage.picture = old);
    FakeImage.picture = (await tester.runAsync(() => createPicture(width, height)))!;
  }

  /// Creates a comic with an initial empty history row (simulating details page
  /// calling `History.createIfNull` before pushing `ComicReadingPage`).
  FakeReadingData createComic(
    List<int> lengths, {
    bool chapters = true,
    Duration? delay,
    Duration? Function(int ep, int page)? imageDelayOf,
    bool withHistory = true,
    int initialEp = 0,
    int initialPage = 0,
    Set<int> initialRead = const {},
    int? initialMaxPage,
    String? title,
  }) {
    final id = 'exam_comic_${++_comicSeq}';
    final data = FakeReadingData(
      id,
      lengths,
      chapters: chapters,
      delay: delay,
      imageDelayOf: imageDelayOf,
      comicTitle: title ?? 'Comic $_comicSeq',
    )..historyModel = FakeHistoryModel(id, title: title ?? 'Comic $_comicSeq');
    if (withHistory) {
      HistoryManager().addHistory(
        History(
          const HistoryType(99),
          DateTime.now(),
          data.title,
          '',
          '',
          initialEp,
          initialPage,
          data.id,
          Set<int>.from(initialRead),
          initialMaxPage,
        ),
      );
    }
    return data;
  }

  /// Creates a fresh [FakeReadingData] instance for the same comic ID so it
  /// reads history anew from SQLite.
  FakeReadingData reopenData(
    FakeReadingData prev, {
    Duration? delay,
    Duration? Function(int ep, int page)? imageDelayOf,
  }) {
    return FakeReadingData(
      prev.id,
      prev.lengths,
      chapters: prev.chapters,
      delay: delay ?? prev.delay,
      imageDelayOf: imageDelayOf ?? prev.imageDelayOf,
      comicTitle: prev.comicTitle,
    )..historyModel = prev.historyModel;
  }

  ComicReadingPageLogic logic() => StateController.find<ComicReadingPageLogic>();

  (int, int) position() => (logic().order, logic().index);

  History? saved(FakeReadingData data) => HistoryManager().findSync(data.id);

  /// Queries SQLite directly to ensure persisted state (not just memory).
  DbHistorySnapshot? readDb(String targetId) {
    final db = sqlite3.open('${App.dataPath}/history.db');
    try {
      final rows = db.select(
        'SELECT ep, page, max_page, readEpisode, time FROM history WHERE target = ?',
        [targetId],
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      final rawRead = (row['readEpisode'] as String?) ?? '';
      final readSet = <int>{};
      for (final part in rawRead.split(',')) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) {
          readSet.add(int.parse(trimmed));
        }
      }
      return DbHistorySnapshot(
        ep: row['ep'] as int,
        page: row['page'] as int,
        maxPage: row['max_page'] as int?,
        readEpisode: readSet,
        timeMs: row['time'] as int,
      );
    } finally {
      db.dispose();
    }
  }

  void expectDb(
    FakeReadingData data, {
    required int ep,
    required int page,
    required int? maxPage,
    required Set<int> readEpisode,
    String? reason,
  }) {
    final snap = readDb(data.id);
    expect(snap, isNotNull, reason: reason ?? 'history row missing for ${data.id}');
    expect(
      (snap!.ep, snap.page, snap.maxPage),
      (ep, page, maxPage),
      reason: reason ?? 'DB position mismatch for ${data.id}: $snap',
    );
    expect(
      snap.readEpisode,
      readEpisode,
      reason: reason ?? 'DB readEpisode mismatch for ${data.id}: $snap',
    );
    final mem = HistoryManager().findSync(data.id);
    expect(mem, isNotNull);
    expect((mem!.ep, mem.page, mem.maxPage), (ep, page, maxPage), reason: reason);
    expect(mem.readEpisode, readEpisode, reason: reason);
  }

  void expectNoDuplicateRequests(FakeReadingData data, {String? reason}) {
    expect(
      data.requests.toSet().length,
      data.requests.length,
      reason: reason ?? 'duplicate chapter requests: ${data.requests}',
    );
  }

  Future<void> settle(WidgetTester tester, {int steps = 8}) async {
    for (int i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(
    WidgetTester tester,
    ReadingData data, {
    int page = 0,
    int ep = 0,
    Size size = const Size(500, 900),
  }) async {
    await tester.binding.setSurfaceSize(size);
    tester.view.physicalSize = size;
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
      MaterialPageRoute(builder: (_) => ComicReadingPage(data, page, ep)),
    );
    await settle(tester);
  }

  Future<void> close(WidgetTester tester, {bool allowImageError = false}) async {
    App.navigatorKey.currentState!.pop();
    await settle(tester);
    expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
    final err = tester.takeException();
    if (!allowImageError) {
      expect(err, isNull);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }

  Finder pageImage(FakeReadingData data, int ep, int page) =>
      find.byWidgetPredicate(
        (widget) =>
            widget is ComicImage &&
            widget.image == FakeImage('${data.id}/$ep/$page'),
        skipOffstage: false,
      );

  Finder galleryImage(FakeReadingData data, int ep, int page) =>
      find.byWidgetPredicate(
        (widget) =>
            (widget is PhotoView &&
                widget.imageProvider == FakeImage('${data.id}/$ep/$page')) ||
            (widget is ComicImage &&
                widget.image == FakeImage('${data.id}/$ep/$page')),
      );

  Set<int> visiblePages(WidgetTester tester, FakeReadingData data, int ep) => {
        for (int i = 1; i <= data.lengths[ep - 1]; i++)
          for (final element in galleryImage(data, ep, i).evaluate())
            if (tester.view.physicalSize.width > 0 &&
                tester
                    .getRect(find.byWidget(element.widget))
                    .deflate(1)
                    .overlaps(Offset.zero & tester.view.physicalSize))
              i
      };

  Future<void> scroll(WidgetTester tester, double offset) async {
    await tester.dragFrom(const Offset(250, 450), Offset(0, -offset));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    TapController.lastScrollTime = DateTime(2023);
  }

  Future<void> waitForAsyncIo(WidgetTester tester, {int rounds = 6}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 250));
    }
  }

  /// Waits in real time until [done] becomes true or [timeout] elapses,
  /// pumping the widget tree between checks so real file/DB I/O and image
  /// decoding can finish reliably even under heavy CPU load.
  Future<void> waitUntil(
    WidgetTester tester,
    bool Function() done, {
    Duration timeout = const Duration(seconds: 10),
    Duration step = const Duration(milliseconds: 20),
    Duration pump = const Duration(milliseconds: 100),
  }) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < timeout) {
      await tester.runAsync(() => Future.delayed(step));
      await tester.pump(pump);
    }
  }

  Future<void> scrollUntil(
    WidgetTester tester,
    bool Function() done, {
    double step = 300,
    int maxSteps = 100,
    bool allowSpinner = false,
  }) async {
    for (int i = 0; i < maxSteps && !done(); i++) {
      if (!allowSpinner) {
        expect(find.byType(CircularProgressIndicator), findsNothing);
      }
      await scroll(tester, step);
    }
    expect(done(), isTrue, reason: 'scrollUntil stopped at ${position()}');
  }

  Future<void> flingPage(
    WidgetTester tester,
    String mode, {
    bool forward = true,
  }) async {
    final offset = switch (mode) {
      '3' => const Offset(0, -680),
      '2' || '6' => const Offset(410, 0),
      _ => const Offset(-410, 0),
    };
    await tester.fling(
      find.byType(PhotoViewGallery),
      forward ? offset : -offset,
      1500,
    );
    await settle(tester);
    await settle(tester);
  }

  Future<void> openToolbar(WidgetTester tester) async {
    if (!logic().tools) {
      logic().tools = true;
      logic().update(['ToolBar']);
      await settle(tester);
    }
  }

  Future<void> closeToolbar(WidgetTester tester) async {
    if (logic().tools) {
      logic().tools = false;
      logic().update(['ToolBar']);
      await settle(tester);
    }
  }

  Future<List<(int, int)>> offeredImages(
    WidgetTester tester, {
    int choose = 0,
  }) async {
    final page = tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
    (ReaderChapter, int)? result;
    page.selectImage().then((value) => result = value);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final choices = find.descendant(
      of: find.byType(SimpleDialog),
      matching: find.byType(ListTile),
    );
    final count = choices.evaluate().length;
    final images = <(int, int)>[];
    if (count == 0) {
      if (result case final image?) {
        images.add((image.$1.order, image.$2 + 1));
      }
    } else {
      for (int i = 0; i < count; i++) {
        final tile = tester.widget<ListTile>(choices.at(i));
        final chapter = (tile.subtitle as Text?)?.data;
        final eps = logic().data.eps?.values.toList();
        images.add((
          chapter == null ? logic().order : eps!.indexOf(chapter) + 1,
          int.parse((tile.title as Text).data!),
        ));
      }
      await tester.tap(choices.at(choose));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect((result!.$1.order, result!.$2 + 1), images[choose]);
    }
    return images;
  }

  /// Sends a mouse wheel scroll event at the center of the reader.
  Future<void> sendMouseWheel(WidgetTester tester, double dy) async {
    final center = Offset(
      tester.view.physicalSize.width / 2,
      tester.view.physicalSize.height / 2,
    );
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: center,
        scrollDelta: Offset(0, dy),
        kind: PointerDeviceKind.mouse,
      ),
    );
    await settle(tester);
  }
}
