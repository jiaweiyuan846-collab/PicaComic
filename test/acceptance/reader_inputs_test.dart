import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

/// Acceptance tests for all input entry points:
/// tap screen, keyboard, volume keys, mouse wheel, wide-screen corner buttons,
/// and right-click context menu.
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // 1. Tap screen zones (all 6 modes, reversed tap, disabled, error modes)
  // =========================================================================
  group('tap screen turning', () {
    for (final (mode, forwardTap, backwardTap) in [
      ('1', const Offset(450, 450), const Offset(50, 450)),
      ('2', const Offset(50, 450), const Offset(450, 450)),
      ('3', const Offset(250, 820), const Offset(250, 80)),
      ('4', const Offset(250, 820), const Offset(250, 80)),
      ('5', const Offset(450, 450), const Offset(50, 450)),
      ('6', const Offset(50, 450), const Offset(450, 450)),
    ]) {
      testWidgets('tap zones turn forward/backward and center toggles toolbar (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[0] = '1';
        appdata.settings[40] = '25';
        final d = h.createComic([4, 3]);
        await h.open(tester, d);
        expect(h.position(), (1, 1));

        // Tap forward zone
        TapController.lastScrollTime = DateTime(2023);
        await tester.tapAt(forwardTap);
        await h.settle(tester);
        if (mode == '4') {
          expect(h.logic().scrollController.offset, greaterThan(0));
        } else {
          expect(h.logic().index, greaterThan(1));
        }

        // Tap backward zone -> returns to start
        TapController.lastScrollTime = DateTime(2023);
        await tester.tapAt(backwardTap);
        await h.settle(tester);
        if (mode == '4') {
          expect(h.logic().scrollController.offset, closeTo(0, 1));
        } else {
          expect(h.position(), (1, 1));
        }

        // Tap center toggles toolbar
        TapController.lastScrollTime = DateTime(2023);
        await tester.tapAt(const Offset(250, 450));
        await h.settle(tester);
        expect(h.logic().tools, isTrue);

        // While toolbar is open, tapping non-toolbar area closes toolbar rather than turning page
        TapController.lastScrollTime = DateTime(2023);
        await tester.tapAt(const Offset(450, 450));
        await h.settle(tester);
        expect(h.logic().tools, isFalse);
        await h.close(tester);
      });

      testWidgets('tap onto held image does not update DB (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[0] = '1';
        final d = h.createComic([4, 4]);
        FakeImage.hold('${d.id}/2/');
        await h.open(tester, d, ep: 1, page: mode == '5' || mode == '6' ? 3 : 4);
        final expectedPage = mode == '5' || mode == '6' ? 3 : 4;
        h.expectDb(d, ep: 1, page: expectedPage, maxPage: 4, readEpisode: {1});

        for (int i = 0; i < (mode == '4' ? 4 : 1); i++) {
          TapController.lastScrollTime = DateTime(2023);
          await tester.tapAt(forwardTap);
          await h.settle(tester);
        }
        await h.settle(tester);
        expect(h.logic().order, 2);
        h.expectDb(
          d,
          ep: 1,
          page: expectedPage,
          maxPage: 4,
          readEpisode: {1},
          reason: 'mode $mode: tapping into held ch 2 must preserve ch 1 DB',
        );
        await h.close(tester);
        h.expectDb(d, ep: 1, page: expectedPage, maxPage: 4, readEpisode: {1});
      });
    }

    testWidgets('reversed tap setting (settings[70]=1) flips zones in paged and continuous modes',
        (tester) async {
      for (final (mode, expectedForwardTap) in [
        ('1', const Offset(50, 450)), // reversed LTR: left edge goes forward
        ('2', const Offset(450, 450)), // reversed RTL: right edge goes forward
        ('3', const Offset(250, 80)), // reversed TTB: top edge goes forward
        ('4', const Offset(250, 80)), // reversed continuous: top edge should go forward
      ]) {
        appdata.settings[9] = mode;
        appdata.settings[0] = '1';
        appdata.settings[70] = '1';
        final d = h.createComic([4, 2]);
        await h.open(tester, d);
        TapController.lastScrollTime = DateTime(2023);
        await tester.tapAt(expectedForwardTap);
        await h.settle(tester);
        if (mode == '4') {
          expect(
            h.logic().scrollController.offset,
            greaterThan(0),
            reason: 'mode 4 should honor 反转点按翻页 (settings[70]=1)',
          );
        } else {
          expect(h.logic().index, 2, reason: 'mode $mode reversed tap');
        }
        await h.close(tester);
      }
    });

    testWidgets('tap turning disabled (settings[0]=0) only toggles toolbar',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[0] = '0';
      final d = h.createComic([4, 2]);
      await h.open(tester, d);
      await tester.tapAt(const Offset(450, 450));
      await h.settle(tester);
      expect(h.position(), (1, 1));
      expect(h.logic().tools, isTrue);
      await h.close(tester);
    });
  });

  // =========================================================================
  // 2. Keyboard arrows (normal & reversed modes, normal & failure modes)
  // =========================================================================
  group('keyboard turning', () {
    for (final (mode, nextKey, prevKey) in [
      ('1', LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowLeft),
      ('2', LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowRight),
      ('3', LogicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowUp),
      ('4', LogicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowUp),
      ('5', LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowLeft),
      ('6', LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowRight),
    ]) {
      testWidgets('arrow keys turn pages and respect failed/held next chapter (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([2, 3]);
        d.broken.add(2);
        await h.open(tester, d);

        // Turn forward with arrow key
        await tester.sendKeyEvent(nextKey);
        await h.settle(tester);
        final afterForwardOffset =
            mode == '4' ? h.logic().scrollController.offset : 0.0;
        if (mode == '4') {
          expect(afterForwardOffset, greaterThan(0));
        } else if (mode != '5' && mode != '6') {
          expect(h.position(), (1, 2));
        }

        // Turn back with arrow key
        await tester.sendKeyEvent(prevKey);
        await h.settle(tester);
        if (mode == '4') {
          expect(h.logic().scrollController.offset, lessThan(afterForwardOffset));
        } else {
          expect(h.position(), (1, 1));
        }

        // Advance into broken ch 2 via arrow keys -> error shown, ch 2 not read
        for (int i = 0; i < (mode == '4' ? 4 : 3); i++) {
          await tester.sendKeyEvent(nextKey);
          await h.settle(tester);
        }
        expect(find.textContaining('no connection'), findsOneWidget);
        expect(d.requests, [1, 2]);
        await h.close(tester);
        final snap = h.readDb(d.id)!;
        expect(snap.readEpisode, {1});
      });
    }
  });

  // =========================================================================
  // 3. Volume keys (EventChannel on Android)
  // =========================================================================
  group('volume keys', () {
    testWidgets(
        'volume controller wires up/down page turning, respects held images, and cleans up on exit',
        (tester) async {
      // Note: ListenVolumeController.listenVolumeChange() checks Platform.isAndroid/isIOS
      // directly (cannot receive EventChannel on Windows host), so we verify controller
      // wiring, settings[7] lifecycle, and invoking whenDown/whenUp callbacks end-to-end.
      appdata.settings[9] = '1';
      appdata.settings[7] = '1';
      final d = h.createComic([3, 3]);
      FakeImage.hold('${d.id}/1/3');
      await h.open(tester, d);
      expect(h.logic().listenVolume, isNotNull);

      // Volume down -> next page (page 2, loaded)
      h.logic().listenVolume!.whenDown();
      await h.settle(tester);
      expect(h.position(), (1, 2));
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});

      // Volume down -> page 3 (held) -> DB stays at (1, 2)
      h.logic().listenVolume!.whenDown();
      await h.settle(tester);
      expect(h.position(), (1, 3));
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});

      // Volume up -> back to page 2
      h.logic().listenVolume!.whenUp();
      await h.settle(tester);
      expect(h.position(), (1, 2));

      // Turning off settings[7] detaches listener controller
      appdata.settings[7] = '0';
      h.logic().update();
      await h.settle(tester);
      expect(h.logic().listenVolume, isNull);

      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});
    });

    testWidgets('volume controller stays null when settings[7]=0',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[7] = '0';
      final d = h.createComic([3, 3]);
      await h.open(tester, d);
      expect(h.logic().listenVolume, isNull);
      await h.close(tester);
    });
  });

  // =========================================================================
  // 4. Mouse wheel, wide-screen corner buttons, right-click context menu
  // =========================================================================
  group('mouse wheel, wide buttons, and secondary menu', () {
    testWidgets('mouse wheel turns pages in paged mode and preserves DB on held page',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([3, 2]);
      FakeImage.hold('${d.id}/1/3');
      await h.open(tester, d);

      await h.sendMouseWheel(tester, 120);
      expect(h.position(), (1, 2));
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});

      await h.sendMouseWheel(tester, 120);
      expect(h.position(), (1, 3));
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});

      await h.sendMouseWheel(tester, -120);
      expect(h.position(), (1, 2));
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 2, maxPage: 3, readEpisode: {1});
    });

    testWidgets('mouse wheel scrolls in continuous mode and crosses chapters',
        (tester) async {
      appdata.settings[9] = '4';
      final d = h.createComic([2, 2]);
      await h.open(tester, d);
      for (int i = 0; i < 6; i++) {
        await h.sendMouseWheel(tester, 300);
      }
      expect(h.logic().order, 2);
      await h.close(tester);
      final snap = h.readDb(d.id)!;
      expect(snap.readEpisode, {1, 2});
    });

    testWidgets('wide-screen corner buttons turn pages and close button saves DB',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[4] = '1';
      appdata.settings[0] = '0'; // corner buttons active when tap-turn is off
      final d = h.createComic([4, 2]);
      await h.open(tester, d, size: const Size(1200, 700));
      expect(find.byIcon(Icons.keyboard_arrow_right), findsOneWidget);
      expect(find.byIcon(Icons.keyboard_arrow_left), findsOneWidget);
      expect(find.byIcon(Icons.close), findsOneWidget);

      await tester.tap(find.byIcon(Icons.keyboard_arrow_right));
      await h.settle(tester);
      expect(h.position(), (1, 2));

      await tester.tap(find.byIcon(Icons.keyboard_arrow_right));
      await h.settle(tester);
      expect(h.position(), (1, 3));

      await tester.tap(find.byIcon(Icons.keyboard_arrow_left));
      await h.settle(tester);
      expect(h.position(), (1, 2));

      // Tap close button -> exits cleanly and persists (1, 2)
      await tester.tap(find.byIcon(Icons.close));
      await h.settle(tester);
      expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
      h.expectDb(d, ep: 1, page: 2, maxPage: 4, readEpisode: {1});
    });

    testWidgets('right-click context menu opens chapters and exits cleanly',
        (tester) async {
      appdata.settings[9] = '4';
      final d = h.createComic([3, 3]);
      await h.open(tester, d);

      // Right-click triggers PopupMenu with 设置 / 章节 / 退出
      tester.binding.handlePointerEvent(
        const PointerDownEvent(
          position: Offset(250, 450),
          buttons: kSecondaryMouseButton,
          kind: PointerDeviceKind.mouse,
        ),
      );
      await h.settle(tester);
      expect(find.text('章节'), findsOneWidget);
      expect(find.text('退出'), findsOneWidget);

      await tester.tap(find.text('章节'));
      await h.settle(tester);
      await tester.tap(find.text('第2话').last);
      await h.settle(tester);
      expect(h.position(), (2, 1));

      // Right-click -> 退出
      tester.binding.handlePointerEvent(
        const PointerDownEvent(
          position: Offset(250, 450),
          buttons: kSecondaryMouseButton,
          kind: PointerDeviceKind.mouse,
        ),
      );
      await h.settle(tester);
      await tester.tap(find.text('退出'));
      await h.settle(tester);
      expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
      h.expectDb(d, ep: 2, page: 1, maxPage: 3, readEpisode: {1, 2});
    });
  });
}
