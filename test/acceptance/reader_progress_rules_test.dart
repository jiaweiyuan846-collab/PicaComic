import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/custom_slider.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

/// Rule 1 & Rule 2 acceptance tests covering progress/read-status integrity
/// across entry points x failure modes x all 6 reading modes.
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // 1. Opening from details / history (brand new & existing record)
  // =========================================================================
  group('open from details or history', () {
    // Baseline: normal load MUST record readEpisode and position.
    for (final mode in ['1', '4', '5']) {
      testWidgets('baseline: brand-new comic records read after image loads (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 4]);
        await h.open(tester, d, ep: 2, page: 1);
        expect(h.position(), (2, 1));
        await h.close(tester);
        h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});
      });
    }

    // Rule 1: Brand-new comic opened at ep 1 or ep 2, URLs arrived, but images
    // keep spinning (held) and user exits -> MUST NOT mark chapter read or
    // save unseen position!
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'rule1: brand-new comic with held image exited before render must not mark read (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 4]);
        FakeImage.hold('${d.id}/2/');
        await h.open(tester, d, ep: 2, page: 1);
        expect(h.position(), (2, 1));
        await h.close(tester);
        // No image of chapter 2 was ever displayed -> must NOT be marked read!
        h.expectDb(
          d,
          ep: 0,
          page: 0,
          maxPage: null,
          readEpisode: const {},
          reason: 'mode $mode: exiting before any image loaded must not record ep 2 as read',
        );
        FakeImage.releaseAll();
        await h.settle(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: null, readEpisode: const {});
      });
    }

    // Rule 1: Brand-new 1-page chapter comic whose image FAILS to load -> exit
    // must NOT mark chapter 1 read!
    for (final mode in ['1', '4', '5']) {
      testWidgets(
          'rule1: brand-new comic whose first image fails to load must not mark read (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([1, 3]);
        FakeImage.broken.add('${d.id}/1/1');
        await h.open(tester, d, ep: 1, page: 1);
        tester.takeException();
        expect(find.text('Retry'), findsOneWidget);
        await h.close(tester, allowImageError: true);
        h.expectDb(
          d,
          ep: 0,
          page: 0,
          maxPage: null,
          readEpisode: const {},
          reason: 'mode $mode: failed first image must not mark chapter 1 read',
        );
      });
    }

    // Rule 2: Existing history preserved when reopening onto failed/held target
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'rule2: reopening with existing history preserves DB when target image fails (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic(
          [5, 5, 5],
          initialEp: 1,
          initialPage: 3,
          initialRead: {1},
          initialMaxPage: 5,
        );
        FakeImage.broken.add('${d.id}/2/1');
        await h.open(tester, d, ep: 2, page: 1);
        tester.takeException();
        await h.close(tester, allowImageError: true);
        h.expectDb(d, ep: 1, page: 3, maxPage: 5, readEpisode: {1});
      });
    }
  });

  // =========================================================================
  // 2. Going back to previous chapter x failure modes x all 6 modes
  // =========================================================================
  group('go back to previous chapter', () {
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'returning to previous chapter keeps current DB while prev images are held (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 4]);
        FakeImage.hold('${d.id}/1/');
        await h.open(tester, d, ep: 2, page: 1);
        h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});

        if (mode == '4') {
          for (int i = 0; i < 6; i++) {
            await h.scroll(tester, -300);
          }
          await h.settle(tester);
        } else {
          await h.flingPage(tester, mode, forward: false);
        }
        expect(h.logic().order, 1, reason: 'mode $mode should navigate into ch 1');
        h.expectDb(
          d,
          ep: 2,
          page: 1,
          maxPage: 4,
          readEpisode: {2},
          reason: 'mode $mode: held prev chapter image must not overwrite ch 2 progress',
        );
        await h.close(tester);
        h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});

        // Release late after exit -> still must not mutate DB
        FakeImage.releaseAll();
        await h.settle(tester);
        h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});

        // Reopen with images working -> returning back updates DB properly
        final d2 = h.reopenData(d);
        await h.open(tester, d2, ep: 2, page: 1);
        if (mode == '4') {
          for (int i = 0; i < 6; i++) {
            await h.scroll(tester, -300);
          }
          await h.settle(tester);
        } else {
          await h.flingPage(tester, mode, forward: false);
        }
        expect(h.logic().order, 1);
        await h.close(tester);
        final snap = h.readDb(d.id)!;
        expect(snap.ep, 1);
        expect(snap.maxPage, 4);
        expect(snap.readEpisode, {1, 2});
      });

      testWidgets(
          'returning to previous chapter with failed URL keeps DB and retries cleanly (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 4]);
        d.broken.add(1);
        await h.open(tester, d, ep: 2, page: 1);
        if (mode == '4') {
          for (int i = 0; i < 4; i++) {
            await h.scroll(tester, -300);
          }
        } else {
          await h.flingPage(tester, mode, forward: false);
        }
        await h.settle(tester);
        expect(find.text('重试'), findsOneWidget);
        expect(d.requests, [2, 1]);
        h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});

        // Retry after recovery
        d.broken.clear();
        await tester.tap(find.text('重试'));
        await h.settle(tester);
        await h.settle(tester);
        if (mode == '4') {
          await h.scroll(tester, -350);
          await h.settle(tester);
        }
        expect(h.logic().order, 1);
        expect(d.requests, [2, 1, 1]);
        await h.close(tester);
        final snap = h.readDb(d.id)!;
        expect(snap.ep, 1);
        expect(snap.readEpisode, {1, 2});
      });
    }
  });

  // =========================================================================
  // 3. Toolbar Prev/Next chapter buttons & Continuous FAB (including pull-up)
  // =========================================================================
  group('prev/next chapter buttons and FAB', () {
    for (final (mode, reversed) in [
      ('1', false),
      ('2', true),
      ('4', false),
      ('6', true),
    ]) {
      testWidgets(
          'toolbar prev/next chapter buttons respect direction and failure modes (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 20, 4]);
        d.broken.add(3);
        await h.open(tester, d, ep: 2, page: 2);
        h.expectDb(d, ep: 2, page: mode == '6' ? 1 : 2, maxPage: 20, readEpisode: {2});

        final nextIcon = reversed ? Icons.first_page : Icons.last_page;
        final prevIcon = reversed ? Icons.last_page : Icons.first_page;

        // Next chapter fails URL fetch -> DB stays at ch 2
        await h.openToolbar(tester);
        await tester.tap(find.byIcon(nextIcon));
        await h.settle(tester);
        expect(find.textContaining('no connection'), findsOneWidget);
        h.expectDb(d, ep: 2, page: mode == '6' ? 1 : 2, maxPage: 20, readEpisode: {2});

        // Retry on error view -> loads ch 3 and updates DB
        d.broken.clear();
        await tester.tap(find.text('重试'));
        await h.settle(tester);
        expect(h.position(), (3, 1));
        h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {2, 3});

        // Prev chapter images held -> tapping prev button must NOT overwrite ch 3
        FakeImage.hold('${d.id}/2/');
        await h.openToolbar(tester);
        await tester.tap(find.byIcon(prevIcon));
        await h.settle(tester);
        expect(h.position(), (2, 1));
        h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {2, 3});
        await h.close(tester);
        h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {2, 3});
      });
    }

    testWidgets(
        'next chapter button on last chapter does not mark finished when last page image is held',
        (tester) async {
      appdata.settings[9] = '4';
      final d = h.createComic([4, 4]);
      FakeImage.hold('${d.id}/2/4');
      await h.open(tester, d, ep: 2, page: 1);
      h.expectDb(d, ep: 2, page: 1, maxPage: 4, readEpisode: {2});

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.last_page));
      await h.settle(tester);
      // Last page image is still held -> must NOT mark finished (0, 0)
      final snap = h.readDb(d.id)!;
      expect(
        (snap.ep, snap.page),
        isNot((0, 0)),
        reason: 'jumping to unseen last page must not clear position as finished',
      );
      await h.close(tester);
    });

    testWidgets(
        'continuous FAB pull-up trigger enters next chapter and preserves DB if broken',
        (tester) async {
      appdata.settings[9] = '4';
      appdata.settings[90] = '0';
      final d = h.createComic([3, 3]);
      d.broken.add(2);
      await h.open(tester, d, ep: 1, page: 1);
      await h.scrollUntil(tester, () => h.logic().showFloatingButtonValue == 1);
      await h.settle(tester);
      final beforeSnap = h.readDb(d.id)!;
      expect(beforeSnap.ep, 1);
      expect(beforeSnap.page, greaterThanOrEqualTo(2));
      expect(beforeSnap.readEpisode, {1});

      // Pull up at bottom so fABValue >= 58 triggers jumpToNextChapter()
      final gesture = await tester.startGesture(const Offset(250, 700));
      await gesture.moveBy(const Offset(0, -240));
      await tester.pump();
      await gesture.up();
      await h.settle(tester);
      expect(h.logic().order, 2);
      expect(find.textContaining('no connection'), findsOneWidget);
      h.expectDb(
        d,
        ep: beforeSnap.ep,
        page: beforeSnap.page,
        maxPage: 3,
        readEpisode: {1},
      );
      await h.close(tester);
      h.expectDb(
        d,
        ep: beforeSnap.ep,
        page: beforeSnap.page,
        maxPage: 3,
        readEpisode: {1},
      );
    });
  });

  // =========================================================================
  // 4. Slider drag & tap onto held / broken / last page
  // =========================================================================
  group('slider drag and tap', () {
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'slider jump onto held page keeps previous DB until image loads (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([2, 10]);
        // Hold pages 7..10 so none of the pages around the slider target are loaded
        for (int p = 7; p <= 10; p++) {
          FakeImage.hold('${d.id}/2/$p');
        }
        await h.open(tester, d, ep: 2, page: 1);
        h.expectDb(d, ep: 2, page: 1, maxPage: 10, readEpisode: {2});

        await h.openToolbar(tester);
        final slider = tester.widget<CustomSlider>(find.byType(CustomSlider));
        slider.onChanged(10);
        await h.settle(tester);
        expect(h.logic().order, 2);
        expect(h.logic().index, greaterThanOrEqualTo(7));
        // Unseen last page MUST NOT finish the comic or overwrite page 1!
        h.expectDb(
          d,
          ep: 2,
          page: 1,
          maxPage: 10,
          readEpisode: {2},
          reason: 'mode $mode: slider to held last page must keep (2, 1)',
        );
        await h.close(tester);
        h.expectDb(d, ep: 2, page: 1, maxPage: 10, readEpisode: {2});
      });

      testWidgets(
          'slider jump onto broken page keeps previous DB until retry succeeds (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([2, 6]);
        FakeImage.broken.add('${d.id}/2/3');
        if (mode == '5' || mode == '6') {
          FakeImage.broken.add('${d.id}/2/4');
        }
        await h.open(tester, d, ep: 2, page: 1);
        tester.takeException();
        h.expectDb(d, ep: 2, page: 1, maxPage: 6, readEpisode: {2});

        await h.openToolbar(tester);
        final slider = tester.widget<CustomSlider>(find.byType(CustomSlider));
        slider.onChanged(3);
        await h.settle(tester);
        tester.takeException();
        h.expectDb(
          d,
          ep: 2,
          page: 1,
          maxPage: 6,
          readEpisode: {2},
          reason: 'mode $mode: slider to broken page must keep (2, 1)',
        );
        await h.close(tester, allowImageError: true);
        h.expectDb(d, ep: 2, page: 1, maxPage: 6, readEpisode: {2});
      });
    }

    testWidgets('reversed mode slider tap maps right-to-left correctly (mode 2 & 6)',
        (tester) async {
      for (final mode in ['2', '6']) {
        appdata.settings[9] = mode;
        final d = h.createComic([2, 6, 2]);
        await h.open(tester, d, ep: 2, page: 1);
        await h.openToolbar(tester);
        final sliderFinder = find.byType(CustomSlider);
        final sliderWidget = tester.widget<CustomSlider>(sliderFinder);
        expect(sliderWidget.reversed, isTrue);
        final r = tester.getRect(sliderFinder);
        // In reversed mode, tapping near the LEFT edge jumps toward the LAST page!
        await tester.tapAt(Offset(r.left + 26, r.center.dy));
        await h.settle(tester);
        expect(h.logic().index, mode == '6' ? 5 : 6);
        await h.close(tester);
      }
    });
  });

  // =========================================================================
  // 5. Auto page turning x failure modes
  // =========================================================================
  group('auto page turning', () {
    for (final mode in ['1', '4', '5']) {
      testWidgets(
          'stops at failed next chapter without marking it read (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[33] = '1';
        final d = h.createComic([4, 3]);
        d.broken.add(2);
        await h.open(tester, d);
        await h.openToolbar(tester);
        await tester.tap(find.byIcon(Icons.timer_sharp));
        await tester.pump();
        expect(h.logic().runningAutoPageTurning, isTrue);

        for (int i = 0; i < 120 && h.logic().runningAutoPageTurning; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(h.logic().runningAutoPageTurning, isFalse);
        expect(h.logic().order, 1);
        expect(d.requests, [1, 2]);
        await h.close(tester);
        final snap = h.readDb(d.id)!;
        expect(snap.ep, 1);
        expect(snap.page, greaterThanOrEqualTo(3));
        expect(snap.maxPage, 4);
        expect(snap.readEpisode, {1});
      });

      testWidgets(
          'advancing over held images does not record unseen pages (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[33] = '1';
        final d = h.createComic([4, 3]);
        FakeImage.hold('${d.id}/2/');
        await h.open(tester, d);
        h.logic().runningAutoPageTurning = true;
        h.logic().autoPageTurning();

        for (int i = 0; i < 120 && h.logic().order < 2; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await h.settle(tester);
        expect(h.logic().order, 2);
        // Chapter 2 images never loaded -> DB MUST stay on ch 1!
        final snap = h.readDb(d.id)!;
        expect(snap.ep, 1, reason: 'mode $mode: held ch 2 must not overwrite ch 1');
        expect(snap.maxPage, 4);
        expect(snap.readEpisode, {1});
        await h.close(tester);
        final afterClose = h.readDb(d.id)!;
        expect((afterClose.ep, afterClose.page, afterClose.maxPage),
            (snap.ep, snap.page, snap.maxPage));
        expect(afterClose.readEpisode, {1});
      });
    }

    testWidgets('stops at end of chapter when autoNextChapter is off',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '0';
      appdata.settings[33] = '1';
      final d = h.createComic([2, 3]);
      await h.open(tester, d);
      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();
      for (int i = 0; i < 60 && h.logic().runningAutoPageTurning; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(h.logic().runningAutoPageTurning, isFalse);
      expect(h.position(), (1, 2));
      expect(d.requests, [1]);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
    });

    testWidgets('exiting while auto page turning leaves no lingering timer or DB write',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[33] = '1';
      final d = h.createComic([5, 5]);
      await h.open(tester, d, ep: 1, page: 2);
      h.logic().runningAutoPageTurning = true;
      h.logic().autoPageTurning();
      await tester.pump(const Duration(milliseconds: 300));
      await h.close(tester);
      // Advance well past auto-turn interval -> must not throw or mutate DB
      await tester.pump(const Duration(seconds: 3));
      h.expectDb(d, ep: 1, page: 2, maxPage: 5, readEpisode: {1});
    });
  });

  // =========================================================================
  // 6. Mode switch, ErrorView switch/back, refresh_(), re-selecting same ch
  // =========================================================================
  group('mode switch, error view, and refresh', () {
    testWidgets(
        'switching reading mode when page 1 is held does not overwrite saved page',
        (tester) async {
      appdata.settings[9] = '4';
      final d = h.createComic([2, 6]);
      FakeImage.hold('${d.id}/2/1');
      await h.open(tester, d, ep: 2, page: 4);
      h.expectDb(d, ep: 2, page: 4, maxPage: 6, readEpisode: {2});

      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.settings));
      await h.settle(tester);
      await tester.tap(find.text('阅读模式'));
      await h.settle(tester);
      await tester.tap(find.widgetWithText(ListTile, '从左至右'));
      await h.settle(tester);
      // Page 1 is held -> DB must still remember page 4, not unseen page 1!
      h.expectDb(d, ep: 2, page: 4, maxPage: 6, readEpisode: {2});
      await h.close(tester);
      h.expectDb(d, ep: 2, page: 4, maxPage: 6, readEpisode: {2});
    });

    testWidgets(
        'error view switch-chapter and back buttons protect history and load chosen chapter',
        (tester) async {
      final d = h.createComic([4, 4, 4]);
      d.broken.add(2);
      await h.open(tester, d, ep: 1, page: 3);
      h.expectDb(d, ep: 1, page: 3, maxPage: 4, readEpisode: {1});

      // Jump to broken ch 2 -> ErrorView appears
      h.logic().jumpToChapter(2);
      await h.settle(tester);
      expect(find.text('切换章节'), findsOneWidget);
      h.expectDb(d, ep: 1, page: 3, maxPage: 4, readEpisode: {1});

      // Tap 切换章节 and pick ch 3 (working) -> must NOT mark broken ch 2 read!
      await tester.tap(find.text('切换章节'));
      await h.settle(tester);
      await tester.tap(find.text('第3话').last);
      await h.settle(tester);
      expect(h.position(), (3, 1));
      h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {1, 3});

      // Jump to broken ch 2 again, then tap ErrorView back button to exit
      h.logic().jumpToChapter(2);
      await h.settle(tester);
      await tester.tap(find.byIcon(Icons.arrow_back));
      await h.settle(tester);
      expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
      h.expectDb(d, ep: 3, page: 1, maxPage: 4, readEpisode: {1, 3});
    });

    testWidgets(
        'refresh_() and re-selecting current chapter preserve DB if reload fails or image held',
        (tester) async {
      final d = h.createComic([5, 5]);
      await h.open(tester, d, ep: 2, page: 3);
      h.expectDb(d, ep: 2, page: 3, maxPage: 5, readEpisode: {2});

      // Re-select ch 2 while ch 2 URL is broken -> ErrorView, DB keeps (2, 3)
      d.broken.add(2);
      h.logic().openEpsView();
      await h.settle(tester);
      await tester.tap(find.text('第2话').last);
      await h.settle(tester);
      expect(find.textContaining('no connection'), findsOneWidget);
      h.expectDb(d, ep: 2, page: 3, maxPage: 5, readEpisode: {2});

      // Recover and tap Retry, then call refresh_() while page 1 is held
      d.broken.clear();
      FakeImage.hold('${d.id}/2/1');
      h.logic().refresh_();
      await h.settle(tester);
      expect(h.position(), (2, 1));
      h.expectDb(d, ep: 2, page: 3, maxPage: 5, readEpisode: {2});
      await h.close(tester);
      h.expectDb(d, ep: 2, page: 3, maxPage: 5, readEpisode: {2});
    });
  });

  testWidgets('a last page taller than the screen is finished at its bottom',
      (tester) async {
    await h.usePicture(tester, 10, 40); // 500x2000 in a viewport of 900
    final d = h.createComic([2]);
    await h.open(tester, d);
    await h.scrollUntil(tester, () => h.position() == (1, 2));
    await h.scroll(tester, 300);
    h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});

    final position = h.logic().scrollController.position;
    await h.scrollUntil(tester, () => position.extentAfter < 1);
    h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1});

    // Looking at the same page again does not take it back
    await h.scroll(tester, -300);
    expect(h.position(), (1, 2));
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
  });
}
