import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/app_page_route.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

/// Pre-review acceptance tests for Batch 2 smooth auto-scroll & nearly-one-screen
/// tap scrolling.
///
/// Each defect group pairs a passing baseline (normal flow) with failing test(s)
/// that expose a confirmed bug in the current code without modifying `lib/`.
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(() {
    h.resetSettings();
    appdata.settings[9] = '4'; // topToBottomContinuously
    appdata.settings[90] = '1'; // autoNextChapter
    appdata.settings[91] = '400';
    appdata.settings[92] = '1';
  });
  tearDown(() {
    appdata.settings[91] = '120';
    appdata.settings[92] = '1';
    while (StateController.findOrNull<ComicReadingPageLogic>() != null) {
      StateController.find<ComicReadingPageLogic>()
        ..close()
        ..dispose();
    }
  });
  tearDownAll(h.tearDownAll);

  double offset() => h.logic().scrollController.offset;

  Future<void> run(WidgetTester tester, int milliseconds,
      {int step = 20}) async {
    for (int i = 0; i < milliseconds; i += step) {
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

  Future<double> runUntilStill(WidgetTester tester) async {
    for (int i = 0; i < 60; i++) {
      final before = offset();
      await run(tester, 1000);
      tester.takeException();
      if (offset() == before) return before;
    }
    fail('auto scroll never stopped');
  }

  // =========================================================================
  // Verified baselines (areas checked and confirmed healthy)
  // =========================================================================
  group('verified baselines', () {
    testWidgets(
        'no-chapter comic and mixed-height images scroll cleanly and save DB',
        (tester) async {
      await h.usePicture(tester, 50, 20); // 500x200 short wide image
      final d = h.createComic([6], chapters: false);
      await h.open(tester, d, size: const Size(500, 900));
      await startAutoScroll(tester);
      await runUntilStill(tester);
      expect(h.logic().autoScrolling, isFalse);
      expect(d.requests, [1]);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 6, maxPage: 6, readEpisode: {1});
    });

    testWidgets(
        'long multi-chapter auto-scroll releases far images and avoids duplicate requests',
        (tester) async {
      appdata.settings[91] = '600';
      final d = h.createComic(List.filled(12, 4));
      await h.open(tester, d);
      await startAutoScroll(tester);
      for (int i = 0; i < 120 && h.logic().order < 10; i++) {
        await run(tester, 500, step: 50);
      }
      expect(h.logic().order, greaterThanOrEqualTo(10));
      h.expectNoDuplicateRequests(d);
      expect(PaintingBinding.instance.imageCache.currentSize,
          lessThanOrEqualTo(50));
      await h.close(tester);
    });

    testWidgets(
        'tap-to-scroll keeps double-tap zoom, long-press zoom, and selectImage intact',
        (tester) async {
      appdata.settings[49] = '1'; // double-tap zoom
      appdata.settings[55] = '1'; // long-press zoom
      final d = h.createComic([6]);
      await h.open(tester, d, size: const Size(500, 900));

      // Single tap bottom scrolls ~85% of viewport even with double-tap enabled
      await tester.tapAt(const Offset(250, 820));
      await run(tester, 300);
      expect(offset(), inInclusiveRange(900 * 0.75, 900 * 0.98));

      // Double tap zooms in without scrolling further
      final beforeZoom = offset();
      await tester.tapAt(const Offset(250, 450));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(const Offset(250, 450));
      await run(tester, 300);
      expect(offset(), closeTo(beforeZoom, 2));

      // Long press does not accidentally turn page
      final beforeLong = offset();
      final g = await tester.startGesture(const Offset(250, 820));
      await run(tester, 450);
      await g.up();
      await run(tester, 300);
      expect(offset(), closeTo(beforeLong, 2));

      // selectImage still lists visible loaded pages accurately
      final imgs = await h.offeredImages(tester);
      expect(imgs, isNotEmpty);
      await h.close(tester);
    });

    testWidgets(
        'reversed tap and disabled tap settings work properly with auto-scroll bar',
        (tester) async {
      // Reversed tap in continuous mode
      appdata.settings[70] = '1';
      final d1 = h.createComic([6]);
      await h.open(tester, d1, size: const Size(500, 900));
      await tester.tapAt(const Offset(250, 100)); // top -> forward when reversed
      await h.settle(tester);
      expect(offset(), inInclusiveRange(900 * 0.75, 900 * 0.98));
      await tester.tapAt(const Offset(250, 820)); // bottom -> back when reversed
      await h.settle(tester);
      expect(offset(), closeTo(0, 2));
      await h.close(tester);

      // Tap disabled while auto-scroll bar is collapsed:
      // first tap expands bar without opening toolbar; second tap opens toolbar.
      appdata.settings[70] = '0';
      appdata.settings[0] = '0';
      appdata.settings[91] = '40';
      final d2 = h.createComic([6]);
      await h.open(tester, d2, size: const Size(500, 900));
      await startAutoScroll(tester);
      await run(tester, 3400);
      await tester.tapAt(const Offset(250, 820));
      await run(tester, 300);
      expect(h.logic().tools, isFalse);
      await tester.tapAt(const Offset(250, 820));
      await run(tester, 300);
      expect(h.logic().tools, isTrue);
      await h.close(tester);
    });

    testWidgets(
        'screen rotation with AppPageRoute keeps auto-scroll running cleanly',
        (tester) async {
      final d = h.createComic([10]);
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
        AppPageRoute(builder: (_) => ComicReadingPage(d, 0, 0)),
      );
      await h.settle(tester);

      await startAutoScroll(tester);
      await run(tester, 400);
      expect(offset(), greaterThan(100));

      // Rotate to landscape
      await tester.binding.setSurfaceSize(const Size(900, 500));
      tester.view.physicalSize = const Size(900, 500);
      await run(tester, 400);
      expect(tester.takeException(), isNull);
      expect(h.logic().autoScrolling, isTrue);
      final afterLandscape = offset();
      await run(tester, 400);
      expect(offset(), greaterThan(afterLandscape + 80));

      // Rotate back to portrait
      await tester.binding.setSurfaceSize(const Size(500, 900));
      tester.view.physicalSize = const Size(500, 900);
      await run(tester, 300);
      expect(tester.takeException(), isNull);
      await h.close(tester);
    });
  });

  // =========================================================================
  // Issue #1: Chapter FAB overlaps AutoScrollBar stop button when autoNext=0
  // =========================================================================
  group('Issue #1: chapter FAB overlaps AutoScrollBar stop button', () {
    testWidgets(
        'baseline: stop button stops auto-scroll cleanly in middle of chapter',
        (tester) async {
      appdata.settings[90] = '0';
      final d = h.createComic([5, 5]);
      await h.open(tester, d);
      await startAutoScroll(tester);
      await run(tester, 300);
      await tester.tap(find.byTooltip('停止自动滚动'));
      await tester.pump();
      expect(h.logic().autoScrolling, isFalse);
      expect(h.logic().order, 1);
      await h.close(tester);
    });

    testWidgets(
        'BUG: with autoNextChapter=0 and last page waiting at bottom, next-chapter FAB covers stop button',
        (tester) async {
      appdata.settings[90] = '0';
      final d = h.createComic([3, 3]);
      FakeImage.hold('${d.id}/1/3');
      await h.open(tester, d);
      // Scroll to bottom where page 3 placeholder is visible -> next-chapter FAB appears
      await h.scroll(tester, 1200);
      await h.settle(tester);
      expect(h.logic().showFloatingButtonValue, 1);

      await startAutoScroll(tester);
      await run(tester, 500);
      expect(find.text('等待加载'), findsOneWidget);

      final stopBtn = find.byTooltip('停止自动滚动');
      expect(stopBtn, findsOneWidget);
      await tester.tapAt(tester.getCenter(stopBtn));
      await h.settle(tester);

      expect(
        h.logic().autoScrolling,
        isFalse,
        reason: '章末等图时点击小条停止按钮应停止自动滚动，不能被下一章 FAB 遮挡并直接跳章',
      );
      expect(h.logic().order, 1, reason: '点击停止按钮绝不能误跳到第2章');
      await h.close(tester);
    });

    testWidgets(
        'BUG: with autoNextChapter=0, prev-chapter FAB overlaps AutoScrollBar stop button and hijacks tap',
        (tester) async {
      appdata.settings[90] = '0';
      final d = h.createComic([3, 3]);
      await h.open(tester, d, ep: 2, page: 1);
      await h.scroll(tester, 200);
      await h.scroll(tester, -250);
      await h.settle(tester);
      expect(h.logic().showFloatingButtonValue, -1);

      await startAutoScroll(tester);
      final stopBtn = find.byTooltip('停止自动滚动');
      expect(stopBtn, findsOneWidget);
      await tester.tapAt(tester.getCenter(stopBtn));
      await h.settle(tester);

      expect(
        h.logic().autoScrolling,
        isFalse,
        reason: '点击小条停止按钮应停止自动滚动，而不是被压在上方的上一章 FAB 截胡',
      );
      expect(h.logic().order, 2, reason: '点击停止按钮绝不能误跳到第1章');
      await h.close(tester);
    });
  });

  // =========================================================================
  // Issue #2: Rebuilding AutoScrollBar after collapse wedges _barCollapsed=true
  // =========================================================================
  group(
      'Issue #2: collapsed bar state deadlocks screen taps after chapter switch',
      () {
    testWidgets(
        'baseline: tapping screen opens toolbar when bar is visibly expanded',
        (tester) async {
      appdata.settings[91] = '40';
      final d = h.createComic([10, 10]);
      await h.open(tester, d);
      await startAutoScroll(tester);
      await run(tester, 400);

      await tester.tapAt(const Offset(250, 450));
      await run(tester, 300);
      expect(h.logic().tools, isTrue);
      await h.close(tester);
    });

    testWidgets(
        'BUG: switching chapter via context menu while bar is collapsed locks taps even though new bar is expanded',
        (tester) async {
      appdata.settings[91] = '40';
      final d = h.createComic([10, 10]);
      await h.open(tester, d);
      await startAutoScroll(tester);
      // Wait >3s for bar to collapse
      await run(tester, 3400);
      expect(find.byTooltip('调快').hitTestable(), findsNothing);

      // Right-click menu -> 章节 -> jump to chapter 2
      await tester.tapAt(const Offset(250, 450), buttons: kSecondaryMouseButton);
      await h.settle(tester);
      await tester.tap(find.text('章节'));
      await h.settle(tester);
      await tester.tap(find.text('第2话'));
      await h.settle(tester);

      // New chapter loaded: AutoScrollBar is rebuilt and visibly EXPANDED
      expect(h.logic().order, 2);
      expect(h.logic().autoScrolling, isTrue);
      expect(find.byTooltip('调快').hitTestable(), findsOneWidget);

      // Tapping center of screen while bar is visibly expanded MUST open toolbar
      await tester.tapAt(const Offset(250, 450));
      await run(tester, 300);
      expect(
        h.logic().tools,
        isTrue,
        reason:
            '换章后新小条明明处于展开状态，点屏幕中央应正常打开工具栏，不能被残留的 _barCollapsed=true 永久吞掉',
      );
      await h.close(tester);
    });
  });

  // =========================================================================
  // Issue #3: Waiting at chapter end misses fully displayed pages / short chapters
  // =========================================================================
  group('Issue #3: waiting at chapter end misses seen pages in progress/DB',
      () {
    testWidgets(
        'baseline: normal-height chapter scrolling into held next chapter records last page of chapter 1',
        (tester) async {
      final d = h.createComic([2, 3]);
      FakeImage.hold('${d.id}/2/');
      await h.open(tester, d);
      await startAutoScroll(tester);
      await runUntilStill(tester);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
    });

    testWidgets(
        'BUG: already stopped at chapter end (last page fully visible, next chapter held), starting auto-scroll does not record last page',
        (tester) async {
      final d = h.createComic([2, 3]);
      FakeImage.hold('${d.id}/2/');
      await h.open(tester, d, size: const Size(500, 900));
      // Scroll so page 1 is at top, page 2 is fully visible, and ch2 placeholder is at bottom
      await h.scroll(tester, 550);
      await h.settle(tester);
      expect(h.position(), (1, 1));
      expect(find.byType(CircularProgressIndicator), findsWidgets);

      await startAutoScroll(tester);
      await run(tester, 1000);
      expect(find.text('等待加载'), findsOneWidget);
      await h.close(tester);
      h.expectDb(
        d,
        ep: 1,
        page: 2,
        maxPage: 2,
        readEpisode: {1},
        reason: '第1章末页已完整显示且自动滚动停在章末等下一章时，进度应记到第1话第2页，而不是停在第1页归零',
      );
    });

    testWidgets(
        'BUG: fully displayed short middle chapter (or series book) before held next chapter is omitted from DB',
        (tester) async {
      await h.usePicture(tester, 50, 25); // 500x250 per page
      final book1 = h.createComic([4], title: 'Book 1');
      final book2 = h.createComic([1], title: 'Book 2');
      final book3 = h.createComic([3], title: 'Book 3');
      final series = SeriesReadingData('Test Series', [
        SeriesChapter(book1, 1, 'Vol 1'),
        SeriesChapter(book2, 1, 'Vol 2'),
        SeriesChapter(book3, 1, 'Vol 3'),
      ]);
      FakeImage.hold('${book3.id}/1/');

      await h.open(tester, series, size: const Size(500, 900));
      await startAutoScroll(tester);
      await runUntilStill(tester);
      expect(find.text('等待加载'), findsOneWidget);
      expect(h.visiblePages(tester, book2, 1), {1});

      await h.close(tester);
      h.expectDb(
        book2,
        ep: 1,
        page: 1,
        maxPage: 1,
        readEpisode: {1},
        reason: '停在书3加载前时，屏幕中已完整显示的短书2应被记为已看，不能丢失进度',
      );
    });
  });
}
