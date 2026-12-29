import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/keep_screen_on.dart';

import 'reader_test_harness.dart';

/// Auto scroll beyond `test/next/auto_scroll_test.dart`: going on after a wait,
/// the bar shown while scrolling, and everything that must stop or pause it.
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(() {
    h.resetSettings();
    appdata.settings[91] = '400';
  });
  tearDown(() => appdata.settings[91] = '120');
  tearDownAll(h.tearDownAll);

  double offset() => h.logic().scrollController.offset;

  Future<void> run(WidgetTester tester, int milliseconds, {int step = 20}) async {
    for (int i = 0; i < milliseconds; i += step) {
      await tester.pump(Duration(milliseconds: step));
    }
  }

  Future<void> start(WidgetTester tester) async {
    await h.openToolbar(tester);
    await tester.tap(find.byTooltip('自动滚动'));
    await tester.pump();
    expect(h.logic().autoScrolling, isTrue);
    expect(h.logic().tools, isFalse, reason: '开始后应收起工具栏');
  }

  /// Runs until the position stays the same for a second.
  Future<double> runUntilStill(WidgetTester tester) async {
    for (int i = 0; i < 60; i++) {
      final before = offset();
      await run(tester, 1000);
      tester.takeException();
      if (offset() == before) return before;
    }
    fail('auto scroll never stopped');
  }

  testWidgets('goes on by itself once the image is there', (tester) async {
    final d = h.createComic([2, 3]);
    FakeImage.hold('${d.id}/2/');
    await h.open(tester, d);
    await start(tester);
    final waitingAt = await runUntilStill(tester);
    expect(h.logic().autoScrolling, isTrue);
    expect(find.text('等待加载'), findsOneWidget);
    expect(h.readDb(d.id)!.readEpisode, {1});

    FakeImage.releaseAll();
    await run(tester, 500);
    expect(offset(), greaterThan(waitingAt + 100));
    expect(find.text('400px/s'), findsOneWidget);
    await runUntilStill(tester);
    expect(h.logic().autoScrolling, isFalse);
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1, 2});
  });

  testWidgets('goes on after a failed image was retried', (tester) async {
    final d = h.createComic([3, 2]);
    FakeImage.broken.add('${d.id}/1/3');
    await h.open(tester, d);
    tester.takeException();
    await start(tester);
    final waitingAt = await runUntilStill(tester);
    expect(h.logic().autoScrolling, isTrue);

    // Still broken: it must neither go on nor count the page.
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    await run(tester, 1000);
    tester.takeException();
    expect(offset(), waitingAt);
    expect(h.position().$1, 1);
    expect(h.position().$2, lessThan(3));

    FakeImage.broken.clear();
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    await run(tester, 1000);
    expect(offset(), greaterThan(waitingAt + 100));
    expect(h.logic().tools, isFalse, reason: '点重试不能同时点开工具栏');
    await h.close(tester, allowImageError: true);
  });

  testWidgets('goes on after the failed next chapter was retried',
      (tester) async {
    final d = h.createComic([2, 2]);
    d.broken.add(2);
    await h.open(tester, d);
    await start(tester);
    final waitingAt = await runUntilStill(tester);
    expect(d.requests, [1, 2], reason: '不能自己反复重试');
    expect(h.readDb(d.id)!.readEpisode, {1});

    d.broken.clear();
    await tester.tap(find.widgetWithText(TextButton, '重试'));
    await run(tester, 1000);
    expect(d.requests, [1, 2, 2]);
    expect(offset(), greaterThan(waitingAt + 100));
    await runUntilStill(tester);
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1, 2});
  });

  testWidgets('stops at the end of the chapter without auto next chapter',
      (tester) async {
    appdata.settings[90] = '0';
    final d = h.createComic([3, 3]);
    await h.open(tester, d);
    await start(tester);
    await runUntilStill(tester);
    expect(h.logic().autoScrolling, isFalse);
    expect(find.byType(AutoScrollBar), findsNothing);
    expect(d.requests, [1]);
    await h.close(tester);
    h.expectDb(d, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
  });

  testWidgets('the chapter button is away while scrolling, back once it stops',
      (tester) async {
    appdata.settings[90] = '0';
    final button = find.byIcon(Icons.arrow_forward_ios).hitTestable();
    final d = h.createComic([3, 3]);
    FakeImage.hold('${d.id}/1/3');
    await h.open(tester, d);
    await h.scroll(tester, 5000);
    await h.settle(tester);
    expect(button, findsOneWidget);

    // Pulling up must not change the chapter either, with nothing to see.
    await start(tester);
    await h.settle(tester);
    expect(button, findsNothing);
    await tester.timedDragFrom(const Offset(250, 600), const Offset(0, -300),
        const Duration(milliseconds: 300));
    await h.settle(tester);
    expect(h.logic().order, 1);
    expect(h.logic().autoScrolling, isTrue);

    // Stopped by hand.
    await tester.tap(find.byTooltip('停止自动滚动'));
    await run(tester, 1100);
    expect(button, findsOneWidget);

    // Stopped by the end of the chapter.
    FakeImage.releaseAll();
    await h.settle(tester);
    await h.scroll(tester, -600);
    await start(tester);
    await runUntilStill(tester);
    expect(h.logic().autoScrolling, isFalse);
    await run(tester, 1100);
    await tester.tap(button);
    await h.settle(tester);
    expect(h.logic().order, 2);
    await h.close(tester);
  });

  for (final autoNext in ['0', '1']) {
    testWidgets('a double tap on stop stays in the chapter, auto next $autoNext',
        (tester) async {
      appdata.settings[90] = autoNext;
      final button = find.byIcon(Icons.arrow_forward_ios).hitTestable();
      final d = h.createComic([3, 3]);
      if (autoNext == '0') FakeImage.hold('${d.id}/1/3');
      await h.open(tester, d);
      // Waiting at the end, where the button for the next chapter belongs.
      if (autoNext == '0') await h.scroll(tester, 5000);
      await h.settle(tester);
      await start(tester);
      await run(tester, 300);

      final stop = tester.getCenter(find.byTooltip('停止自动滚动'));
      await tester.tapAt(stop);
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.logic().autoScrolling, isFalse);
      final stoppedAt = offset();
      for (int i = 0; i < 3; i++) {
        await tester.tapAt(stop);
        await run(tester, 150);
      }
      expect(h.logic().order, 1);
      expect(offset(), stoppedAt, reason: '多余的点按也不能翻页');
      expect(h.logic().tools, isFalse);
      expect(button, findsNothing);

      await run(tester, 700);
      if (autoNext == '0') {
        expect(button, findsOneWidget);
        await tester.tapAt(stop);
        await h.settle(tester);
        expect(h.logic().order, 2);
      } else {
        expect(button, findsNothing);
        await tester.tapAt(stop);
        await run(tester, 300);
        expect(offset(), greaterThan(stoppedAt), reason: '之后点按照常翻页');
      }
      await h.close(tester);
    });
  }

  for (final setting in ['0', '1']) {
    testWidgets('the screen stays on while reading by itself, setting $setting',
        (tester) async {
      appdata.settings[14] = setting;
      addTearDown(() => appdata.settings[14] = '1');
      final d = h.createComic([10]);
      await h.open(tester, d);
      final logic = h.logic();
      final before = setting == '1';
      expect(logic.keepScreenOn, before);

      await start(tester);
      expect(logic.keepScreenOn, isTrue);
      await tester.tap(find.byTooltip('停止自动滚动'));
      expect(logic.keepScreenOn, before);

      await start(tester);
      logic.runningAutoPageTurning = true;
      expect(logic.autoScrolling, isFalse);
      expect(logic.keepScreenOn, isTrue);
      logic.stopAutoReading();
      expect(logic.keepScreenOn, before);

      await start(tester);
      await h.close(tester);
      expect(logic.keepScreenOn, before);
    });
  }

  group('the display of Windows', () {
    const required = 0x80000003, released = 0x80000000;
    final system = setThreadExecutionState;
    final calls = <int>[];

    setUp(() {
      calls.clear();
      setThreadExecutionState = (flags) {
        calls.add(flags);
        return released;
      };
    });
    tearDown(() => setThreadExecutionState = system);

    test('the system accepts the calls', () {
      expect(system(required), isNot(0));
      // It answers with the state before, which is the one just requested.
      expect(system(released), required);
      expect(system(released), released);
    });

    final stops = <String, Future<void> Function(WidgetTester)>{
      'the stop button': (tester) =>
          tester.tap(find.byTooltip('停止自动滚动')),
      'the background': (tester) async {
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        expect(calls, [required, released], reason: '不能等到回到前台');
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      },
      'auto page turning': (tester) async =>
          h.logic().runningAutoPageTurning = true,
      'the next comic': (tester) async {
        final page = tester
            .widget<ComicReadingPage>(find.byType(ComicReadingPage));
        page.openNext(h.logic(), h.createComic([4]));
      },
      'leaving': (tester) => h.close(tester),
    };
    for (final MapEntry(key: name, value: stop) in stops.entries) {
      testWidgets('is kept on until $name', (tester) async {
        await h.open(tester, h.createComic([10]));
        await run(tester, 500);
        expect(calls, isEmpty, reason: '阅读时常亮的设置在电脑上不起作用');
        await start(tester);
        await run(tester, 1000);
        expect(calls, [required], reason: '不必每帧请求');
        await stop(tester);
        expect(calls, [required, released]);
        await run(tester, 1000);
        if (StateController.findOrNull<ComicReadingPageLogic>() != null) {
          await h.close(tester);
        }
        expect(calls, [required, released]);
      });
    }

    testWidgets('is released at the end and by a long wait', (tester) async {
      final d = h.createComic([2, 2]);
      FakeImage.hold('${d.id}/2/');
      await h.open(tester, d);
      await start(tester);
      await runUntilStill(tester);
      expect(h.logic().autoScrolling, isTrue);
      expect(calls, [required], reason: '短暂等图时不能息屏');
      await run(tester, 10000, step: 100);
      expect(calls, [required, released]);

      FakeImage.releaseAll();
      await run(tester, 500);
      expect(calls, [required, released, required]);
      await runUntilStill(tester);
      expect(h.logic().autoScrolling, isFalse);
      expect(calls, [required, released, required, released]);
      await h.close(tester);
    });
  }, skip: !App.isWindows);

  testWidgets('auto scroll waits while privacy covers an inactive app',
      (tester) async {
    final previous = appdata.settings[13];
    appdata.settings[13] = '1';
    addTearDown(() {
      appdata.settings[13] = previous;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await h.open(tester, h.createComic([10]));
    await start(tester);
    await run(tester, 500);
    final before = offset();
    expect(before, greaterThan(0));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    OverlayWidget.addOverlay(OverlayEntry(
        builder: (_) => const ColoredBox(color: Colors.black)));
    await run(tester, 4000);
    final covered = offset();
    OverlayWidget.removeAll();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await run(tester, 200);
    final resumed = offset();
    await h.close(tester);
    expect(covered, before);
    expect(resumed - before, inInclusiveRange(40, 100));
  });

  testWidgets('stays off after the background, inactive does not stop it',
      (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    final binding = tester.binding;
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.paused]) {
      await start(tester);
      await run(tester, 200);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      final inactiveAt = offset();
      await run(tester, 200);
      expect(offset(), greaterThan(inactiveAt + 40));

      binding.handleAppLifecycleStateChanged(state);
      expect(h.logic().autoScrolling, isFalse);
      final stoppedAt = offset();
      await run(tester, 1000);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await run(tester, 1000);
      expect(offset(), stoppedAt);
      expect(find.byType(AutoScrollBar), findsNothing);
    }
    await h.close(tester);
  });

  testWidgets('one tap on the bar stops it, others change the speed',
      (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 200);
    await tester.tap(find.byTooltip('调快'));
    await tester.pump();
    expect(appdata.settings[91], '420');
    expect(find.text('420px/s'), findsOneWidget);
    await tester.tap(find.byTooltip('调慢'));
    await tester.tap(find.byTooltip('调慢'));
    await tester.pump();
    expect(appdata.settings[91], '380');
    final from = offset();
    await run(tester, 1000);
    expect(offset() - from, closeTo(380, 20));

    final stoppedAt = offset();
    await tester.tap(find.byTooltip('停止自动滚动'));
    await run(tester, 1000);
    expect(h.logic().autoScrolling, isFalse);
    expect(offset(), closeTo(stoppedAt, 10), reason: '点停止不能同时翻一屏');
    expect(h.logic().tools, isFalse);
    await h.close(tester);
  });

  Rect bar(WidgetTester tester) => tester.getRect(find
      .descendant(
          of: find.byType(AutoScrollBar), matching: find.byType(Material))
      .first);

  testWidgets('the bar shrinks to the stop button and a tap brings it back',
      (tester) async {
    appdata.settings[91] = '40';
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 300);
    final open = bar(tester);
    final stop = tester.getRect(find.byTooltip('停止自动滚动'));

    // Using it keeps it open.
    await run(tester, 2000);
    await tester.tap(find.byTooltip('调快'));
    await run(tester, 2000);
    expect(bar(tester), open);
    final press = await tester
        .startGesture(tester.getCenter(find.byTooltip('调快')), pointer: 9);
    await run(tester, 4000);
    expect(bar(tester), open);
    await press.up();
    await run(tester, 2800);
    expect(bar(tester), open);

    // It shrinks step by step, the stop button stays where it was.
    final widths = <double>[];
    for (int i = 0; i < 30; i++) {
      await run(tester, 20);
      widths.add(bar(tester).width);
    }
    expect(widths.toSet().length, greaterThan(4), reason: '$widths');
    for (int i = 1; i < widths.length; i++) {
      expect(widths[i], lessThanOrEqualTo(widths[i - 1]));
    }
    expect(bar(tester).size, const Size(48, 48));
    expect(tester.getRect(find.byTooltip('停止自动滚动')), stop);
    expect(find.byTooltip('调快').hitTestable(), findsNothing);
    expect(h.logic().autoScrolling, isTrue);

    // The first tap only opens it, at the edge and in the middle.
    for (final y in [850.0, 450.0]) {
      final before = offset();
      await tester.tapAt(Offset(100, y));
      await run(tester, 300);
      expect(bar(tester), open);
      expect(offset() - before, lessThan(30), reason: '不能同时翻页');
      expect(h.logic().tools, isFalse);
      await run(tester, 3400);
      expect(bar(tester).width, 48);
    }

    // While it is open, taps do what they always do.
    await tester.tapAt(const Offset(100, 450));
    await run(tester, 300);
    await tester.tapAt(const Offset(100, 450));
    await run(tester, 300);
    expect(h.logic().tools, isTrue);
    await h.closeToolbar(tester);
    expect(bar(tester), open);

    await run(tester, 3400);
    await tester.tap(find.byTooltip('停止自动滚动'));
    await tester.pump();
    expect(h.logic().autoScrolling, isFalse);
    await h.close(tester);
  });

  testWidgets('moving the mouse opens the bar', (tester) async {
    appdata.settings[91] = '40';
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 3400);
    expect(bar(tester).width, 48);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(100, 100));
    await mouse.moveTo(const Offset(120, 120));
    await run(tester, 300);
    final open = bar(tester);
    expect(open.width, greaterThan(150));
    // Resting on the bar keeps it open, resting elsewhere does not.
    await mouse.moveTo(open.centerLeft + const Offset(20, 0));
    await run(tester, 4000);
    expect(bar(tester), open);
    await mouse.moveTo(const Offset(100, 100));
    await run(tester, 3400);
    expect(bar(tester).width, 48);
    await mouse.removePointer();
    await h.close(tester);
  });

  testWidgets('waiting and failed show only their state and the stop button',
      (tester) async {
    for (final broken in [false, true]) {
      final d = h.createComic([2, 3]);
      if (broken) {
        FakeImage.broken.add('${d.id}/2/1');
      } else {
        FakeImage.hold('${d.id}/2/');
      }
      await h.open(tester, d);
      tester.takeException();
      await start(tester);
      await runUntilStill(tester);
      await run(tester, 4000);
      expect(find.text(broken ? '重试' : '等待加载').hitTestable(), findsOneWidget);
      expect(find.byTooltip('调快').hitTestable(), findsNothing);
      expect(find.byTooltip('调慢').hitTestable(), findsNothing);
      expect(bar(tester).width, inInclusiveRange(100, 140));
      expect(bar(tester).left, greaterThan(300), reason: '不能压住中间的章节标题');
      await h.close(tester, allowImageError: true);
    }
  });

  testWidgets('the distance depends on the time, not on the frame rate',
      (tester) async {
    appdata.settings[91] = '120';
    final distances = <double>[];
    for (final step in [8, 16, 40]) {
      final d = h.createComic([10]);
      await h.open(tester, d);
      await start(tester);
      final from = offset();
      await run(tester, 1600, step: step);
      distances.add(offset() - from);
      await h.close(tester);
    }
    for (final distance in distances) {
      expect(distance, closeTo(192, 6), reason: '$distances');
    }
  });

  testWidgets('scrolling does not rebuild the reader in every frame',
      (tester) async {
    appdata.settings[91] = '100';
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 100);
    // Another build of the reader would bring a new widget.
    final reader = tester.widget(find.byType(KeyboardListener));
    final from = offset();
    await run(tester, 800, step: 16);
    expect(offset(), greaterThan(from + 60));
    expect(tester.widget(find.byType(KeyboardListener)), same(reader));
    await h.close(tester);
  });

  testWidgets('waits while a sheet or the toolbar is open', (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 200);

    await tester.tapAt(const Offset(250, 450));
    await run(tester, 400);
    expect(h.logic().tools, isTrue);
    expect(find.byTooltip('停止自动滚动'), findsNothing);
    final toolbarAt = offset();
    await run(tester, 600);
    expect(offset(), toolbarAt);

    await tester.tap(find.byIcon(Icons.settings));
    await h.settle(tester);
    expect(find.byType(AutoScrollSpeedSetting), findsOneWidget);
    await h.closeToolbar(tester);
    expect(offset(), toolbarAt, reason: '被设置挡住时不能滚过去');
    App.globalBack();
    await h.settle(tester);
    expect(offset(), greaterThan(toolbarAt + 100));
    await h.close(tester);
  });

  testWidgets('holding neither turns the page nor zooms', (tester) async {
    appdata.settings[55] = '1'; // long press zoom
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 200);
    // The zone which turns the page
    final gesture = await tester.startGesture(const Offset(250, 850));
    await run(tester, 100);
    final heldAt = offset();
    await run(tester, 1000);
    expect(offset(), heldAt);
    expect(h.logic().photoViewController!.scale ?? 1, 1);
    await gesture.up();
    await run(tester, 100);
    expect(offset(), inInclusiveRange(heldAt + 10, heldAt + 80));
    expect(h.logic().tools, isFalse);
    await h.close(tester);
  });

  testWidgets('dragging moves the page and it goes on from there',
      (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 2000);
    final gesture = await tester.startGesture(const Offset(250, 300));
    await run(tester, 100);
    final heldAt = offset();
    for (int i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, 30));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(offset(), lessThan(heldAt - 200));
    await run(tester, 200);
    final draggedTo = offset();
    await gesture.up();
    await run(tester, 1000);
    expect(offset(), greaterThan(draggedTo + 200));
    await h.close(tester);
  });

  group('the page confirmed while waiting', () {
    /// Auto scroll waits below [last], which never reached the top.
    Future<void> waitAt(WidgetTester tester, (int, int) last) async {
      appdata.settings[91] = '100';
      h.logic().toggleAutoScroll();
      for (int i = 0; i < 400 && h.position() != last; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await run(tester, 500);
      expect(h.position(), last);
      expect(find.text('等待加载'), findsOneWidget);
      appdata.settings[91] = '20';
    }

    /// The images are there, and it moves on a little.
    Future<void> load(WidgetTester tester) async {
      final before = offset();
      FakeImage.releaseAll();
      await run(tester, 2000);
      expect(offset() - before, inInclusiveRange(10, 60));
    }

    /// Waits below page 2 of chapter 1.
    Future<FakeReadingData> openWaiting(WidgetTester tester) async {
      final d = h.createComic([2, 4]);
      FakeImage.hold('${d.id}/2/');
      await h.open(tester, d);
      await waitAt(tester, (1, 2));
      return d;
    }

    testWidgets('stays until the next chapter is at the top', (tester) async {
      final d = await openWaiting(tester);
      await load(tester);
      expect(h.position(), (1, 2));
      expect(h.readDb(d.id)!.page, 2);

      appdata.settings[91] = '400';
      final seen = <(int, int)>[];
      for (int i = 0; i < 200 && h.position() != (2, 2); i++) {
        await run(tester, 40);
        if (seen.lastOrNull != h.position()) seen.add(h.position());
      }
      expect(seen, [(1, 2), (2, 1), (2, 2)]);
      await h.close(tester);
      h.expectDb(d, ep: 2, page: 2, maxPage: 4, readEpisode: {1, 2});
    });

    testWidgets('stays in the later comic of a series', (tester) async {
      await h.usePicture(tester, 50, 25);
      final books = [
        h.createComic([4]),
        h.createComic([1]),
        h.createComic([4]),
      ];
      final series = SeriesReadingData('Series',
          [for (final book in books) SeriesChapter(book, 1, book.id)]);
      FakeImage.hold('${books[2].id}/');
      await h.open(tester, series);
      await waitAt(tester, (2, 1));
      await load(tester);
      await h.close(tester);
      h.expectDb(books[0], ep: 1, page: 4, maxPage: 4, readEpisode: {1});
      h.expectDb(books[1], ep: 1, page: 1, maxPage: 1, readEpisode: {1});
      expect(series.resume, (2, 1));
    });

    testWidgets('stays after two short chapters in a row', (tester) async {
      await h.usePicture(tester, 50, 20);
      final d = h.createComic([4, 1, 1, 6]);
      FakeImage.hold('${d.id}/4/');
      await h.open(tester, d);
      await waitAt(tester, (3, 1));
      await load(tester);
      await h.close(tester);
      h.expectDb(d, ep: 3, page: 1, maxPage: 1, readEpisode: {1, 2, 3});
    });

    for (final loaded in [false, true]) {
      final when = loaded ? 'after' : 'while';
      testWidgets('stays when stopped $when waiting, then read by hand',
          (tester) async {
        final d = await openWaiting(tester);
        if (loaded) await load(tester);
        await tester.tap(find.byTooltip('停止自动滚动'));
        await run(tester, 1100);
        expect(h.position(), (1, 2));
        FakeImage.releaseAll();
        await h.settle(tester);
        expect(h.position(), (1, 2));

        // Going on, with the finger moving back a little when it is lifted.
        final finger = await tester.startGesture(const Offset(250, 600));
        for (final dy in [-30.0, -30.0, -30.0, 4.0]) {
          await finger.moveBy(Offset(0, dy));
          await tester.pump(const Duration(milliseconds: 100));
        }
        await finger.up();
        await h.settle(tester);
        expect(h.position(), (1, 2));
        await h.scroll(tester, 900);
        await h.settle(tester);
        expect(h.position().$1, 2);
        await h.close(tester);
        expect(h.readDb(d.id)!.ep, 2);
      });

      testWidgets('stays in the background and when leaving $when waiting',
          (tester) async {
        final d = await openWaiting(tester);
        if (loaded) await load(tester);
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await h.settle(tester);
        expect(h.logic().autoScrolling, isFalse);
        expect(h.readDb(d.id)!.page, 2);
        await h.close(tester);
        h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
      });

      testWidgets('stays when the screen turns $when waiting', (tester) async {
        final d = await openWaiting(tester);
        if (loaded) await load(tester);
        await tester.binding.setSurfaceSize(const Size(900, 500));
        tester.view.physicalSize = const Size(900, 500);
        await h.settle(tester);
        await h.close(tester);
        h.expectDb(d, ep: 1, page: 2, maxPage: 2, readEpisode: {1});
      });
    }

    final back = <String, Future<void> Function(WidgetTester)>{
      'dragging': (tester) => h.scroll(tester, -150),
      'a short flick': (tester) => tester.flingFrom(
          const Offset(250, 450), const Offset(0, 21), 1500),
      'the wheel': (tester) async {
        final mouse = TestPointer(7, PointerDeviceKind.mouse);
        await tester
            .sendEventToBinding(mouse.hover(const Offset(250, 450)));
        await tester
            .sendEventToBinding(mouse.scroll(const Offset(0, -100)));
      },
      'a key': (tester) => tester.sendKeyEvent(LogicalKeyboardKey.arrowUp),
      'the slider': (tester) async => h.logic().jumpToPage(1, true),
      'the chapter list': (tester) async => h.logic().jumpToChapter(1),
    };
    for (final MapEntry(key: name, value: goBack) in back.entries) {
      testWidgets('is left by going back with $name', (tester) async {
        final d = await openWaiting(tester);
        await load(tester);
        expect(h.position(), (1, 2));
        h.logic().stopAutoReading();
        await h.settle(tester);
        await goBack(tester);
        await h.settle(tester, steps: 15);
        expect(h.position(), (1, 1));
        await h.close(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
      });
    }

    testWidgets('is left by dragging back while still waiting',
        (tester) async {
      final d = await openWaiting(tester);
      await h.scroll(tester, -250);
      await tester.pump(const Duration(milliseconds: 20));
      expect(h.position(), (1, 1));
      await h.close(tester);
      h.expectDb(d, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
    });
  });

  testWidgets('leaving while it scrolls keeps the page of that moment',
      (tester) async {
    final d = h.createComic([10, 5]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 2500);
    final (ep, page) = h.position();
    expect(page, greaterThan(1));
    await h.close(tester);
    final snap = h.readDb(d.id)!;
    await run(tester, 2000);
    expect(tester.takeException(), isNull);
    h.expectDb(d, ep: ep, page: page, maxPage: 10, readEpisode: {1});
    expect(h.readDb(d.id)!.timeMs, snap.timeMs);
  });

  testWidgets('auto page turning and another mode turn it off', (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await start(tester);
    await h.openToolbar(tester);
    await tester.tap(find.byTooltip('自动翻页'));
    await tester.pump();
    expect(h.logic().runningAutoPageTurning, isTrue);
    expect(h.logic().autoScrolling, isFalse);
    await start(tester);
    expect(h.logic().runningAutoPageTurning, isFalse);

    await h.openToolbar(tester);
    await tester.tap(find.byIcon(Icons.settings));
    await h.settle(tester);
    await tester.tap(find.text('阅读模式'));
    await h.settle(tester);
    await tester.tap(find.text('从左至右'));
    await h.settle(tester);
    expect(h.logic().autoScrolling, isFalse);
    await h.openToolbar(tester);
    expect(find.byTooltip('自动滚动'), findsNothing);
    await h.close(tester);
  });

  testWidgets('a comic shorter than the screen ends at once', (tester) async {
    appdata.settings[91] = 'broken value';
    final d = h.createComic([1]);
    await h.open(tester, d);
    await start(tester);
    await run(tester, 500);
    expect(h.logic().autoScrolling, isFalse);
    await h.close(tester);
    h.expectDb(d, ep: 0, page: 0, maxPage: 1, readEpisode: {1});
  });

  testWidgets('the toolbar fits on a phone', (tester) async {
    final d = h.createComic([12, 12]);
    await h.open(tester, d, size: const Size(460, 700), ep: 2, page: 11);
    await h.openToolbar(tester);
    expect(tester.takeException(), isNull);
    final buttons = find.descendant(
        of: find.byType(Tooltip), matching: find.byType(IconButton));
    expect(find.byTooltip('自动滚动'), findsOneWidget);
    for (final button in buttons.evaluate()) {
      expect(button.size!.width, greaterThanOrEqualTo(44));
      expect(button.size!.height, greaterThanOrEqualTo(44));
    }
    await h.close(tester);
  });

  testWidgets('a right click leaves no finger behind', (tester) async {
    final d = h.createComic([10]);
    await h.open(tester, d);
    await tester.tapAt(const Offset(250, 450), buttons: 2);
    await h.settle(tester);
    expect(TapController.fingers, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await h.settle(tester);
    await h.close(tester);
  });
}
