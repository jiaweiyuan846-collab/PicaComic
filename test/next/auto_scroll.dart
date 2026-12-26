import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import '../acceptance/reader_test_harness.dart';

/// Batch 2 acceptance tests: uniform continuous auto-scroll & nearly-one-screen
/// tap scrolling in `ReadingMethod.topToBottomContinuously` (settings[9] == '4').
///
/// NOTE: File intentionally does NOT end in `_test.dart` until Batch 2 starts.
/// Run explicitly with:
///   flutter test --no-pub test/next/auto_scroll.dart
///
/// Agreed UI & Settings contract (documented in `docs/acceptance-reader.md`):
/// - Toolbar button tooltip in continuous mode: `自动滚动`
/// - ReadingSettings tile title: `自动滚动速度` (containing a `Slider`, unit `px/s`)
/// - `appdata.settings[91]`: speed string in logical `px/s` (default `"120"`,
///   recommended range `20`..`600`)
/// - Tap bottom/top edge in continuous mode: scrolls `75%..98%` of viewport height
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(() {
    h.resetSettings();
    appdata.settings[9] = '4'; // topToBottomContinuously
    appdata.settings[90] = '1'; // autoNextChapter
    appdata.settings[0] = '1'; // tap to turn page
  });
  tearDownAll(h.tearDownAll);

  Future<void> toggleAutoScroll(WidgetTester tester) async {
    await h.openToolbar(tester);
    final btn = find.byTooltip('自动滚动');
    expect(
      btn,
      findsOneWidget,
      reason: '连续模式工具栏应提供 Tooltip 为“自动滚动”的开关按钮',
    );
    await tester.tap(btn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    if (h.logic().tools) {
      await h.closeToolbar(tester);
    }
  }

  Future<void> setSpeedInSettings(WidgetTester tester, double targetPxPerSec) async {
    await h.openToolbar(tester);
    await tester.tap(find.byIcon(Icons.settings));
    await h.settle(tester);

    final tile = find.widgetWithText(ListTile, '自动滚动速度');
    expect(
      tile,
      findsOneWidget,
      reason: '连续模式阅读设置中应提供标题为“自动滚动速度”的调节项',
    );
    await tester.ensureVisible(tile);
    await h.settle(tester);

    final sliderFinder = find.descendant(of: tile, matching: find.byType(Slider));
    expect(sliderFinder, findsOneWidget);
    final slider = tester.widget<Slider>(sliderFinder);
    final clamped = targetPxPerSec.clamp(slider.min, slider.max);
    slider.onChanged!(clamped);
    await h.settle(tester);

    // Trailing text should display the px/s unit.
    expect(
      find.descendant(of: tile, matching: find.textContaining('px/s')),
      findsOneWidget,
      reason: '自动滚动速度设置项应显示 px/s 单位',
    );

    App.globalBack();
    await h.settle(tester);
    if (h.logic().tools) {
      await h.closeToolbar(tester);
    }
  }

  Future<void> pumpFrames(
    WidgetTester tester,
    int count, {
    Duration step = const Duration(milliseconds: 50),
  }) async {
    for (int i = 0; i < count; i++) {
      await tester.pump(step);
    }
  }

  // =========================================================================
  // 1. Tap screen scrolls nearly one viewport height (not hardcoded 600px)
  // =========================================================================
  testWidgets('tap screen in continuous mode scrolls nearly one viewport height',
      (tester) async {
    for (final screenHeight in [900.0, 600.0]) {
      final d = h.createComic([8]);
      await h.open(tester, d, size: Size(500, screenHeight));
      expect(h.logic().scrollController.offset, 0);

      // Tap bottom zone -> forward nearly one screen (75%..98% of height)
      await tester.tapAt(Offset(250, screenHeight * 0.9));
      await h.settle(tester);
      final deltaDown = h.logic().scrollController.offset;
      expect(
        deltaDown,
        inInclusiveRange(screenHeight * 0.75, screenHeight * 0.98),
        reason: '屏高 $screenHeight 下点屏向后应滚动将近一屏 (75%~98%)，实测 $deltaDown',
      );

      // Tap top zone -> back nearly one screen to top
      await tester.tapAt(Offset(250, screenHeight * 0.1));
      await h.settle(tester);
      expect(
        h.logic().scrollController.offset,
        closeTo(0, 2),
        reason: '屏高 $screenHeight 下点屏向前应滚回顶部',
      );
      await h.close(tester);
    }
  });

  // =========================================================================
  // 2. Smooth uniform auto-scroll + adjustable speed + chains auto-next-chapter
  // =========================================================================
  testWidgets('smooth auto-scroll advances steadily and chains into next chapter',
      (tester) async {
    final d = h.createComic([2, 2]);
    await h.open(tester, d);
    await toggleAutoScroll(tester);
    await setSpeedInSettings(tester, 200);

    // Sample displacement over 10 frames (500ms at 200px/s ~= 100px, smooth per frame)
    final samples = <double>[h.logic().scrollController.offset];
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      samples.add(h.logic().scrollController.offset);
    }
    final stepDeltas = [
      for (int i = 1; i < samples.length; i++) samples[i] - samples[i - 1],
    ];
    // Every frame moves forward smoothly (not 0, 0, ..., 600 jump)
    expect(stepDeltas.every((delta) => delta > 0 && delta < 40), isTrue,
        reason: '应平滑匀速滚动而非大步跳跃，帧位移=$stepDeltas');
    expect(samples.last - samples.first, inInclusiveRange(60, 140),
        reason: '200px/s 滚 0.5s 应前进约 100px，实测 ${samples.last - samples.first}');

    // Keep scrolling until it crosses into chapter 2 and stops at end of comic
    for (int i = 0; i < 400 && !h.logic().isFinished; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(h.logic().order, 2);
    expect(h.logic().isFinished, isTrue);
    final endOffset = h.logic().scrollController.offset;
    await pumpFrames(tester, 10);
    expect(h.logic().scrollController.offset, closeTo(endOffset, 1));
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1, 2});
  });

  // =========================================================================
  // 3. Reaches unloaded image -> MUST stop and MUST NOT record unseen page
  // =========================================================================
  testWidgets('stops when scrolling reaches an unloaded image and keeps DB clean',
      (tester) async {
    final d = h.createComic([2, 3]);
    FakeImage.hold('${d.id}/2/');
    await h.open(tester, d);
    await setSpeedInSettings(tester, 400);
    await toggleAutoScroll(tester);

    // Scroll until chapter 2 placeholder comes into view
    for (int i = 0; i < 200; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.byType(CircularProgressIndicator).evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    // Must stop once reaching the unloaded image (must NOT scroll past it)
    await pumpFrames(tester, 4);
    final stoppedAt = h.logic().scrollController.offset;
    await pumpFrames(tester, 20);
    expect(
      h.logic().scrollController.offset,
      closeTo(stoppedAt, 1),
      reason: '滚到未加载图片时必须停住，不得继续向下滚',
    );
    await h.close(tester);
    // Chapter 2 was never shown -> MUST NOT be recorded as read!
    h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
  });

  testWidgets('stops when scrolling reaches a broken image and keeps DB clean',
      (tester) async {
    final d = h.createComic([2, 3]);
    FakeImage.broken.add('${d.id}/2/1');
    await h.open(tester, d);
    tester.takeException();
    await setSpeedInSettings(tester, 400);
    await toggleAutoScroll(tester);

    for (int i = 0; i < 200; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      tester.takeException();
      if (find.text('broken image').evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.text('broken image'), findsOneWidget);
    await pumpFrames(tester, 4);
    final stoppedAt = h.logic().scrollController.offset;
    await pumpFrames(tester, 20);
    expect(
      h.logic().scrollController.offset,
      closeTo(stoppedAt, 1),
      reason: '滚到加载失败图片时必须停住，不得继续向下滚',
    );
    await h.close(tester, allowImageError: true);
    h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
  });

  // =========================================================================
  // 4. Next chapter fails to load -> MUST stop and keep previous chapter DB
  // =========================================================================
  testWidgets('stops when next chapter fails to load and does not mark it read',
      (tester) async {
    final d = h.createComic([2, 3]);
    d.broken.add(2);
    await h.open(tester, d);
    await setSpeedInSettings(tester, 400);
    await toggleAutoScroll(tester);

    for (int i = 0; i < 200; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      if (find.textContaining('no connection').evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.textContaining('no connection'), findsOneWidget);
    await pumpFrames(tester, 4);
    final stoppedAt = h.logic().scrollController.offset;
    await pumpFrames(tester, 20);
    expect(
      h.logic().scrollController.offset,
      closeTo(stoppedAt, 1),
      reason: '下一章加载失败时必须停住',
    );
    expect(d.requests, [1, 2]);
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
  });

  // =========================================================================
  // 5. Switched to background -> MUST stop immediately and not advance DB
  // =========================================================================
  testWidgets('stops immediately when app goes to background', (tester) async {
    final d = h.createComic([10, 5]);
    await h.open(tester, d);
    await setSpeedInSettings(tester, 300);
    await toggleAutoScroll(tester);
    await pumpFrames(tester, 10);
    final beforeBg = h.logic().scrollController.offset;
    expect(beforeBg, greaterThan(50));

    // App enters background
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final afterPauseOffset = h.logic().scrollController.offset;
    final afterPauseDb = h.readDb(d.id)!;

    // Advance 3 seconds while in background -> zero movement, zero DB change
    await pumpFrames(tester, 60);
    expect(
      h.logic().scrollController.offset,
      closeTo(afterPauseOffset, 1),
      reason: '切到后台后必须停住滚动，不得继续推进位置',
    );
    final afterWaitDb = h.readDb(d.id)!;
    expect((afterWaitDb.ep, afterWaitDb.page), (afterPauseDb.ep, afterPauseDb.page));
    expect(afterWaitDb.readEpisode, afterPauseDb.readEpisode);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await h.close(tester);
  });

  // =========================================================================
  // 6. Press-and-hold pauses auto-scroll, release resumes it
  // =========================================================================
  testWidgets('press-and-hold pauses auto-scroll and release resumes it',
      (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await setSpeedInSettings(tester, 240);
    await toggleAutoScroll(tester);
    await pumpFrames(tester, 10);
    expect(h.logic().scrollController.offset, greaterThan(50));

    // Press and hold without moving
    final gesture = await tester.startGesture(const Offset(250, 450));
    await tester.pump(const Duration(milliseconds: 50));
    final heldOffset = h.logic().scrollController.offset;
    await pumpFrames(tester, 20);
    expect(
      h.logic().scrollController.offset,
      closeTo(heldOffset, 1),
      reason: '按住屏幕期间应暂停自动滚动',
    );

    // Release -> resumes scrolling
    await gesture.up();
    await pumpFrames(tester, 15);
    expect(
      h.logic().scrollController.offset,
      greaterThan(heldOffset + 80),
      reason: '松开手指后应恢复自动滚动',
    );
    await h.close(tester);
  });

  // =========================================================================
  // 7. Changing speed mid-scroll takes effect immediately
  // =========================================================================
  testWidgets('changing speed mid-scroll alters scroll rate', (tester) async {
    final d = h.createComic([12]);
    await h.open(tester, d);
    await setSpeedInSettings(tester, 80);
    await toggleAutoScroll(tester);

    final slowStart = h.logic().scrollController.offset;
    await pumpFrames(tester, 20); // 1 second at ~80px/s
    final slowDelta = h.logic().scrollController.offset - slowStart;
    expect(slowDelta, greaterThan(20));

    // Change speed mid-scroll to 320px/s
    await setSpeedInSettings(tester, 320);
    final fastStart = h.logic().scrollController.offset;
    await pumpFrames(tester, 20); // 1 second at ~320px/s
    final fastDelta = h.logic().scrollController.offset - fastStart;
    expect(
      fastDelta,
      greaterThan(slowDelta * 2.2),
      reason: '中途调快速度后滚动速率应明显增加 (slow=$slowDelta, fast=$fastDelta)',
    );
    await h.close(tester);
  });

  // =========================================================================
  // 8. Exiting while auto-scrolling cleans up cleanly and saves DB
  // =========================================================================
  testWidgets('exiting while auto-scrolling leaves no error or late DB write',
      (tester) async {
    final d = h.createComic([10, 5]);
    await h.open(tester, d);
    await setSpeedInSettings(tester, 300);
    await toggleAutoScroll(tester);
    await pumpFrames(tester, 30); // scrolls past page 1 onto page 2+
    expect(h.logic().index, greaterThan(1));
    final exitPos = h.position();

    await h.close(tester);
    // Pump extra time after close -> must not throw or mutate DB
    await pumpFrames(tester, 30);
    expect(tester.takeException(), isNull);
    h.expectDb(d, ep: exitPos.$1, page: exitPos.$2, maxPage: 10, readEpisode: {1});
  });
}
