import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/custom_slider.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

/// Formalized acceptance tests converted from the 13 exploratory probe scripts
/// (audit1..audit4, drawer, edges, matrix, memory, negative, pending, pick500,
/// repro, timed) for scenarios not already asserted in
/// `test/reader_chapters_test.dart`.
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // From audit1.dart: many chapters (100x1 in paged mode)
  testWidgets('probe/audit1: 100 single-page chapters in paged mode stay bounded',
      (tester) async {
    appdata.settings[9] = '1';
    final d = h.createComic(List.filled(100, 1));
    await h.open(tester, d);
    for (int i = 0; i < 99; i++) {
      h.logic().jumpToNextPage();
      await h.settle(tester, steps: 4);
    }
    await h.settle(tester);
    expect(h.position(), (100, 1));
    expect(h.logic().chapters.first.order, 1);
    expect(h.logic().chapters.last.order, 100);
    expect(PaintingBinding.instance.imageCache.currentSize, lessThan(45));
    h.expectNoDuplicateRequests(d);
    expect(d.requests.length, 100);
    await h.close(tester);
    h.expectDb(
      d,
      ep: 0,
      page: 0,
      maxPage: 1,
      readEpisode: {for (int i = 1; i <= 100; i++) i},
    );
  });

  // From audit2.dart: paged matrix across all 5 paged modes x autoNext off/on
  // including boundary protection & no-chapter comics
  for (final mode in ['1', '2', '3', '5', '6']) {
    for (final enabled in [false, true]) {
      testWidgets('probe/audit2: paged mode $mode autoNext=$enabled boundaries and no-chapter',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[90] = enabled ? '1' : '0';
        final two = mode == '5' || mode == '6';

        Future<void> next() async {
          h.logic().jumpToNextPage();
          await h.settle(tester);
        }

        Future<void> prev() async {
          h.logic().jumpToLastPage();
          await h.settle(tester);
        }

        final d = h.createComic([5, 3]);
        await h.open(tester, d);
        await prev();
        expect(h.position(), (1, 1));
        for (int i = 0; i < (two ? 3 : 5); i++) {
          await next();
        }
        expect(h.position(), (2, 1));
        await prev();
        expect(h.position(), (1, enabled ? 5 : 1));
        h.logic().jumpToChapter(2);
        await h.settle(tester);
        for (int i = 0; i < (two ? 2 : 3); i++) {
          await next();
        }
        expect(h.position(), (2, 3));
        expect(h.logic().isBetweenChapters, isFalse);
        await h.close(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1, 2});

        // No-chapter comic in this mode
        final s = h.createComic([3], chapters: false);
        await h.open(tester, s);
        await prev();
        expect(h.position(), (1, 1));
        for (int i = 0; i < (two ? 2 : 3); i++) {
          await next();
        }
        expect(h.position(), (1, 3));
        expect(h.logic().isBetweenChapters, isFalse);
        expect(s.requests, [1]);
        await h.close(tester);
        h.expectDb(s, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
      });
    }
  }

  // From audit2.dart: continuous mode with autoNext=0 (prev FAB, last ch, first ch, no-ep)
  testWidgets('probe/audit2: continuous mode autoNext=0 FAB and no-chapter bounds',
      (tester) async {
    appdata.settings[9] = '4';
    appdata.settings[90] = '0';
    final d = h.createComic([5, 3]);
    await h.open(tester, d, ep: 2);
    // Scroll down slightly and back to top so ScrollUpdateNotification hits minScrollExtent
    await h.scroll(tester, 120);
    await h.scroll(tester, -200);
    await h.settle(tester);
    expect(h.position(), (2, 1));
    expect(h.logic().showFloatingButtonValue, -1);
    expect(find.byIcon(Icons.arrow_back_ios_outlined), findsOneWidget);

    // Scroll to end of last chapter -> no next-chapter FAB, no ch3 request
    for (int i = 0; i < 6; i++) {
      await h.scroll(tester, 400);
    }
    await h.settle(tester);
    expect(h.logic().order, 2);
    expect(h.logic().showFloatingButtonValue, 0);
    expect(d.requests, [2]);

    // Scroll back to top and tap previous-chapter FAB -> enters chapter 1
    for (int i = 0; i < 8; i++) {
      await h.scroll(tester, -400);
    }
    await h.settle(tester);
    expect(h.logic().showFloatingButtonValue, -1);
    await tester.tap(find.byIcon(Icons.arrow_back_ios_outlined));
    await h.settle(tester);
    expect(h.position(), (1, 1));
    expect(d.requests, [2, 1]);

    // At top of first chapter -> no prev FAB
    await h.scroll(tester, -300);
    await h.settle(tester);
    expect(h.logic().showFloatingButtonValue, 0);
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 5, readEpisode: {1, 2});

    // No-chapter comic with autoNext=0 -> no FAB, single request
    final s = h.createComic([3], chapters: false);
    await h.open(tester, s);
    for (int i = 0; i < 6; i++) {
      await h.scroll(tester, 300);
    }
    await h.settle(tester);
    expect(h.logic().showFloatingButtonValue, 0);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(s.requests, [1]);
    await h.close(tester);
  });

  // From audit2.dart: jump away while preload is in-flight, late preload dropped
  testWidgets('probe/audit2: jumping away during preload drops stale chapter and keeps DB clean',
      (tester) async {
    final d = h.createComic([15, 6, 4, 4]);
    await h.open(tester, d);
    final gate = d.chapterGates[2] = Completer<void>();
    h.logic().jumpToPage(11);
    await h.settle(tester);
    expect(d.requests, [1, 2]);

    h.logic().jumpToChapter(3);
    await h.settle(tester);
    expect(h.position(), (3, 1));

    gate.complete();
    await h.settle(tester);
    expect(h.position(), (3, 1));
    expect(h.logic().chapters.first.order, 3);
    expect(h.logic().chapters[2], isNull);
    h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {1, 3});
    await h.close(tester);
    h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {1, 3});
  });

  // From audit2.dart + timed.dart: CustomSlider drag/tap & EpsView reverse + locate
  testWidgets('probe/audit2+timed: slider drag/tap and EpsView reverse locate align accurately',
      (tester) async {
    final d = h.createComic(List.filled(60, 6), delay: const Duration(milliseconds: 300));
    await h.open(tester, d, ep: 25);
    await h.settle(tester);
    await h.scrollUntil(tester, () => h.logic().order == 26);
    await h.settle(tester);
    await h.openToolbar(tester);

    final slider = find.byType(CustomSlider);
    final r = tester.getRect(slider);
    await tester.dragFrom(Offset(r.left + 26, r.center.dy), Offset(r.width - 52, 0));
    await h.settle(tester);
    expect(h.position(), (26, 6));
    h.expectDb(d, ep: 26, page: 6, maxPage: 6, readEpisode: {25, 26});

    await tester.tapAt(Offset(r.left + 26, r.center.dy));
    await h.settle(tester);
    expect(h.position(), (26, 1));
    expect(tester.getTopLeft(h.pageImage(d, 26, 1)).dy, closeTo(0, 1));

    // Open EpsView, reverse list, drag away, tap locate -> 当前 aligns with 第26话
    h.logic().openEpsView();
    await h.settle(tester);
    expect(find.text('当前'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await h.settle(tester);
    await tester.dragFrom(const Offset(200, 690), const Offset(0, -240));
    await h.settle(tester);
    await tester.tap(find.byIcon(Icons.my_location_outlined));
    await h.settle(tester);

    final badgeY = tester.getCenter(find.text('当前')).dy;
    final labelY = tester.getCenter(find.text('第26话').last).dy;
    expect(badgeY, closeTo(labelY, 4));

    await tester.tap(find.text('第25话').last);
    await h.settle(tester);
    await h.settle(tester);
    expect(h.position(), (25, 1));
    await h.close(tester);
    h.expectDb(d, ep: 25, page: 1, maxPage: 6, readEpisode: {25, 26});
  });

  // From audit3.dart: single-first-page spread backward across chapter boundary
  for (final mode in ['5', '6']) {
    testWidgets('probe/audit3: two-page first-single backward into single last page: mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      appdata.implicitData[1] = '1';
      final d = h.createComic([6, 5, 3]);
      await h.open(tester, d, ep: 2);
      h.logic().jumpToLastPage();
      await h.settle(tester);
      await h.settle(tester);
      expect(h.position(), (1, 6));
      expect(h.visiblePages(tester, d, 1), {6});
      h.expectDb(d, ep: 1, page: 6, maxPage: 6, readEpisode: {1, 2});

      h.logic().jumpToNextPage();
      await h.settle(tester);
      await h.settle(tester);
      expect(h.position(), (2, 1));
      expect(h.visiblePages(tester, d, 2), {1});
      await h.close(tester);
      h.expectDb(d, ep: 2, page: 1, maxPage: 5, readEpisode: {1, 2});
    });
  }

  // From audit3.dart: previous chapter failure, retry in place, anchor preserved
  testWidgets('probe/audit3: previous chapter failure retries in place without shifting anchor',
      (tester) async {
    final d = h.createComic([5, 12, 4]);
    d.broken.add(1);
    await h.open(tester, d, ep: 2);
    for (int i = 0; i < 3; i++) {
      await h.scroll(tester, -300);
    }
    await h.settle(tester);
    expect(h.position(), (2, 1));
    expect(d.requests, [2, 1]);
    expect(find.textContaining('上一章加载失败'), findsOneWidget);
    final beforeY = tester.getTopLeft(h.pageImage(d, 2, 1)).dy;

    d.broken.clear();
    await tester.tap(find.text('重试'));
    await h.settle(tester);
    expect(d.requests, [2, 1, 1]);
    expect(find.textContaining('上一章加载失败'), findsNothing);
    expect(tester.getTopLeft(h.pageImage(d, 2, 1)).dy, closeTo(beforeY, 1));

    await h.scroll(tester, -350);
    await h.settle(tester);
    expect(h.position(), (1, 5));
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 5, maxPage: 5, readEpisode: {1, 2});
  });

  // From audit3.dart: late next chapter arriving after turning back stays on previous page
  testWidgets('probe/audit3: late next chapter arrival after turning back does not jump or mark read',
      (tester) async {
    appdata.settings[9] = '1';
    final d = h.createComic([15, 4, 4]);
    await h.open(tester, d);
    final gate = d.chapterGates[2] = Completer<void>();
    h.logic().jumpToPage(15);
    await h.settle(tester);
    h.logic().jumpToNextPage();
    await h.settle(tester);
    expect(h.logic().isBetweenChapters, isTrue);

    h.logic().jumpToLastPage();
    await h.settle(tester);
    expect(h.logic().isBetweenChapters, isFalse);

    gate.complete();
    await h.settle(tester);
    expect(h.position(), (1, 15));
    expect(h.logic().isBetweenChapters, isFalse);
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 15, maxPage: 15, readEpisode: {1});
  });

  // From audit3.dart: scrolling back while prev chapter gated then scrolling down preserves anchor
  testWidgets('probe/audit3: scrolling away while previous chapter loads preserves viewport anchor',
      (tester) async {
    final d = h.createComic([6, 12, 5]);
    await h.open(tester, d, ep: 2);
    final gate = d.chapterGates[1] = Completer<void>();
    await h.scroll(tester, -75);
    expect(d.requests, [2, 1]);
    await h.scroll(tester, 420);
    final beforeY = tester.getTopLeft(h.pageImage(d, 2, 1)).dy;
    final beforePos = h.position();

    gate.complete();
    await h.settle(tester);
    expect(tester.getTopLeft(h.pageImage(d, 2, 1)).dy, closeTo(beforeY, 1));
    expect(h.position(), beforePos);
    await h.close(tester);
  });

  // From audit4.dart: fast key/button races across all 5 paged modes
  for (final mode in ['1', '2', '3', '5', '6']) {
    testWidgets('probe/audit4: fast key races settle cleanly in mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final d = h.createComic([4, 5, 3, 4]);
      await h.open(tester, d, ep: 2);
      final rng = Random(42);
      for (int i = 0; i < 45; i++) {
        for (int j = 0; j < 2; j++) {
          if (rng.nextBool()) {
            h.logic().jumpToNextPage();
          } else {
            h.logic().jumpToLastPage();
          }
        }
        await tester.pump(const Duration(milliseconds: 15));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await h.settle(tester);
      await h.settle(tester);
      expect(h.logic().isBetweenChapters, isFalse);
      expect(h.galleryImage(d, h.logic().order, h.logic().index), findsWidgets);
      h.expectNoDuplicateRequests(d);
      final pos = h.position();
      final isFinished = h.logic().isFinished;
      final len = d.lengths[pos.$1 - 1];
      await h.close(tester);
      final snap = h.readDb(d.id)!;
      if (isFinished || (pos.$1 == 1 && pos.$2 == 1)) {
        expect((snap.ep, snap.page), (0, 0));
      } else {
        expect((snap.ep, snap.page), pos);
      }
      expect(snap.maxPage, len);
      expect(snap.readEpisode, contains(pos.$1));
    });
  }

  // From audit4.dart + negative.dart: slider on negative-index chapter in continuous mode
  testWidgets('probe/negative: slider jumps accurately in negative-index previous chapter',
      (tester) async {
    final d = h.createComic([8, 5, 12, 6]);
    await h.open(tester, d, ep: 2);
    await h.scrollUntil(tester, () => h.logic().order == 1, step: -350);
    expect(h.logic().chapters[1]!.start, lessThan(0));
    await h.openToolbar(tester);

    final slider = find.byType(CustomSlider);
    final r = tester.getRect(slider);
    for (final targetPage in [8, 1, 5, 3, 7]) {
      await tester.tapAt(
        Offset(r.left + 26 + (r.width - 52) * (targetPage - 1) / 7, r.center.dy),
      );
      await tester.pump();
      await tester.pump();
      expect(h.position(), (1, targetPage));
      expect(
        tester.getTopLeft(h.pageImage(d, 1, targetPage)).dy,
        closeTo(0, 1),
        reason: 'target page $targetPage in negative-index chapter 1',
      );
    }
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 7, maxPage: 8, readEpisode: {1, 2});
  });

  // From edges.dart: preload bounded across all 6 modes and preload settings 0/2/15
  for (final mode in ['1', '2', '3', '4', '5', '6']) {
    testWidgets('probe/edges: preload bounded in mode $mode across settings 0/2/15',
        (tester) async {
      appdata.settings[9] = mode;
      for (final preload in ['0', '2', '15']) {
        appdata.settings[28] = preload;
        FakeImage.loads = 0;
        final d = h.createComic(List.filled(100, 1));
        await h.open(tester, d);
        await h.settle(tester);
        expect(
          d.requests.length,
          lessThan(25),
          reason: 'mode=$mode preload=$preload requested=${d.requests.length}',
        );
        h.expectNoDuplicateRequests(d);
        await h.close(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 1, readEpisode: {1});
      }
    });
  }

  // From matrix.dart: toggle autoNext at short chapter and traverse end & back across all 6 modes
  for (final mode in ['1', '2', '3', '4', '5', '6']) {
    testWidgets('probe/matrix: toggle autoNext at short chapter and return in mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final d = h.createComic([3, 1, 1, 3]);

      Future<void> step(bool forward) async {
        if (mode == '4') {
          await h.scroll(tester, forward ? 320 : -320);
        } else {
          await h.flingPage(tester, mode, forward: forward);
        }
        await h.settle(tester);
      }

      Future<void> go(int chapter, bool forward) async {
        for (int i = 0; i < 20 && h.logic().order != chapter; i++) {
          await step(forward);
        }
        expect(h.logic().order, chapter);
        expect(h.logic().visibleImages.map((e) => e.$1.order), contains(chapter));
      }

      Future<void> toggleAutoNext(bool enabled) async {
        await h.openToolbar(tester);
        await tester.tap(find.byIcon(Icons.settings));
        await h.settle(tester);
        final sw = find.descendant(
          of: find.widgetWithText(ListTile, '自动接续下一章'),
          matching: find.byType(Switch),
        );
        await tester.ensureVisible(sw);
        await h.settle(tester);
        await tester.tap(sw);
        await h.settle(tester);
        App.globalBack();
        await h.settle(tester);
        await h.closeToolbar(tester);
        expect(h.logic().autoNextChapter, enabled);
      }

      await h.open(tester, d);
      await step(false);
      expect(h.position(), (1, 1));
      await go(2, true);
      await toggleAutoNext(false);
      expect(h.position(), (2, 1));
      expect(find.byType(ChapterGap), findsNothing);
      if (mode == '4') {
        await step(true);
        expect(h.logic().order, 2);
      } else {
        await step(true);
        expect(h.logic().order, 3);
        await step(false);
        expect(h.logic().order, 2);
      }
      await toggleAutoNext(true);
      expect(h.position(), (2, 1));
      await go(1, false);
      expect(h.position(), (1, 3));
      await go(2, true);
      await go(3, true);
      await go(4, true);
      for (int i = 0; i < 10 && !h.logic().isFinished; i++) {
        await step(true);
      }
      await step(true);
      expect(h.logic().isFinished, isTrue);
      expect(h.position(), (4, 3));
      h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1, 2, 3, 4});

      await go(3, false);
      await go(2, false);
      await go(1, false);
      expect(h.position(), (1, 3));
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 3, maxPage: 3, readEpisode: {1, 2, 3, 4});
    });

    testWidgets('probe/matrix: offline to online recovery without spam in mode $mode',
        (tester) async {
      appdata.settings[9] = mode;
      final d = h.createComic([3, 1, 3]);
      d.broken.add(2);
      await h.open(tester, d);
      h.logic().jumpToPage(3);
      await h.settle(tester);
      for (int i = 0; i < 4; i++) {
        h.logic().jumpToNextPage();
        await h.settle(tester);
      }
      expect(d.requests, [1, 2]);
      expect(find.text('重试'), findsOneWidget);
      final snapBeforeRetry = h.readDb(d.id)!;
      expect(snapBeforeRetry.ep, 1);
      expect(snapBeforeRetry.maxPage, 3);
      expect(snapBeforeRetry.readEpisode, {1});

      // Recover network: must NOT auto-retry until user taps 重试
      d.broken.clear();
      await h.settle(tester);
      expect(d.requests, [1, 2]);

      await tester.tap(find.text('重试'));
      await h.settle(tester);
      for (int i = 0; i < 10 && h.logic().order != 3; i++) {
        h.logic().jumpToNextPage();
        await h.settle(tester);
      }
      expect(h.logic().order, 3);
      expect(d.requests, [1, 2, 2, 3]);
      await h.close(tester);
      h.expectDb(d, ep: 3, page: 1, maxPage: 3, readEpisode: {1, 2, 3});
    });
  }

  // From memory.dart: long continuous session releases cache and returns without refetch
  testWidgets('probe/memory: 30x15 continuous reading bounds cache and returns without duplicate fetch',
      (tester) async {
    final d = h.createComic(List.filled(30, 15));
    await h.open(tester, d);
    int peak = 0;
    for (int step = 0; step < 600 && !h.logic().isFinished; step++) {
      await h.scroll(tester, 700);
      peak = max(peak, PaintingBinding.instance.imageCache.currentSize);
    }
    await h.settle(tester);
    expect(h.position(), (30, 15));
    expect(d.requests.length, 30);
    h.expectNoDuplicateRequests(d);
    expect(peak, lessThan(35));

    // Scroll back 30 steps: chapters stay cached in window, no re-requests
    for (int i = 0; i < 30; i++) {
      await h.scroll(tester, -700);
    }
    await h.settle(tester);
    expect(h.logic().order, lessThan(30));
    expect(d.requests.length, 30);
    await h.close(tester);
    final snap = h.readDb(d.id)!;
    expect(snap.readEpisode.length, 30);
  });

  // From timed.dart: staggered image loads keep top anchor and zero idle layout churn
  testWidgets('probe/timed: staggered image loads keep top anchor with zero idle churn',
      (tester) async {
    final d = h.createComic(
      [16, 8],
      imageDelayOf: (ep, page) =>
          Duration(milliseconds: 2000 + (page % 7) * 144),
    );
    await h.open(tester, d);
    final l = h.logic();
    final changes = <int, int>{};
    int frame = 0;
    int indexWrites = 0;
    void record() {
      changes.update(frame, (v) => v + 1, ifAbsent: () => 1);
    }

    l.itemScrollListener.itemPositions.addListener(record);
    l.addIndexChangeCallback((_) => indexWrites++);
    l.scrollController.jumpTo(965);
    await tester.pump();
    frame++;
    await tester.pump();
    frame++;

    final anchor = h.pageImage(d, 1, 4);
    final y = tester.getTopLeft(anchor).dy;
    double drift = 0;
    for (int j = 0; j < 200; j++) {
      await tester.pump(const Duration(milliseconds: 25));
      frame++;
      drift = max(drift, (tester.getTopLeft(anchor).dy - y).abs());
    }
    final startChanges = changes.length;
    final startWrites = indexWrites;
    for (int j = 0; j < 150; j++) {
      await tester.pump(const Duration(milliseconds: 16));
      frame++;
    }
    expect(changes.length, startChanges, reason: 'spurious layout notifications after idle');
    expect(indexWrites, startWrites, reason: 'spurious index writes after idle');
    expect(changes.values.every((v) => v == 1), isTrue);
    expect(drift, lessThan(1));
    expect(h.position(), (1, 4));
    l.itemScrollListener.itemPositions.removeListener(record);
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 4, maxPage: 16, readEpisode: {1});
  });

  // From timed.dart: series order and resume in BOTH forward and backward directions
  testWidgets('probe/timed: series resume tracks timestamp order forward and backward',
      (tester) async {
    await h.usePicture(tester, 10, 6);
    final books = [
      for (final n in [3, 1, 1, 12, 1]) h.createComic([n]),
    ];

    SeriesReadingData build(bool fresh) => SeriesReadingData(
          'series',
          [
            for (final b in books)
              SeriesChapter(fresh ? h.reopenData(b) : b, 1, b.id),
          ],
        );

    await h.open(tester, build(false), size: const Size(500, 1300));
    h.logic().jumpToPage(2);
    await h.settle(tester);
    final sc = h.logic().scrollController;
    sc.jumpTo(sc.offset + 1400);
    await h.settle(tester);

    final rows = books.map((b) => h.readDb(b.id)!).toList();
    expect(build(true).resume, (4, 1));
    expect(rows[3].timeMs, greaterThan(rows[2].timeMs));
    expect(rows[3].timeMs, greaterThan(rows[1].timeMs));
    await h.close(tester);
    expect(build(true).resume, (4, 1));

    // Reopen and read backward to book 1 page 2 -> resume must move back
    final fresh = build(true);
    final (e, p) = fresh.resume;
    await h.open(tester, fresh, ep: e, page: p, size: const Size(500, 1300));
    expect(h.position(), (4, 1));
    for (int i = 0; i < 25 && h.logic().order > 1; i++) {
      await h.scroll(tester, -210);
      await h.settle(tester);
    }
    h.logic().jumpToPage(2);
    await h.settle(tester);
    final before = h.position();
    await h.close(tester);
    expect(build(true).resume, before);
  });

  // From pick500.dart: tall delayed images offered by favorite button exclude offscreen chapter
  testWidgets('probe/pick500: favorite button offers only visible tall chapter after delayed load',
      (tester) async {
    await h.usePicture(tester, 10, 30);
    final d = h.createComic([1, 1], delay: const Duration(seconds: 2));
    await h.open(tester, d, size: const Size(500, 900));
    for (int i = 0; i < 4; i++) {
      await h.settle(tester);
    }
    expect(tester.getTopLeft(h.pageImage(d, 2, 1)).dy, greaterThanOrEqualTo(900));
    await tester.tapAt(const Offset(250, 450));
    await h.settle(tester);
    await h.settle(tester);
    expect(h.logic().tools, isTrue);

    await tester.tap(find.byIcon(Icons.favorite_outline));
    await h.waitUntil(
      tester,
      () => ImageFavoriteManager.getAll().any((e) => e.id == 'fake-${d.id}'),
    );
    // Only 1 image is on screen -> no multi-choice dialog, directly collects (1, 1)
    expect(find.byType(SimpleDialog), findsNothing);
    final favs = ImageFavoriteManager.getAll()
        .where((e) => e.id == 'fake-${d.id}')
        .toList();
    expect(favs, hasLength(1));
    expect((favs.single.ep, favs.single.page), (1, 1));
    await h.close(tester);
  });
}
