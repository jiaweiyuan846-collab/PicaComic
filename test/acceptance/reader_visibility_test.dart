import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/auth_page.dart';

import 'reader_test_harness.dart';

void main() {
  final harness = ReaderTestHarness();
  setUpAll(harness.setUpAll);
  tearDownAll(harness.tearDownAll);
  setUp(harness.resetSettings);

  for (final method in ['1', '2', '3', '4', '5', '6']) {
    testWidgets('an image behind a modal is not yet read (mode $method)',
        (tester) async {
      appdata.settings[9] = method;
      final book = harness.createComic([3]);
      FakeImage.hold(book.id);
      await harness.open(tester, book);
      showDialog<void>(
          context: App.globalContext!,
          builder: (_) => const Dialog.fullscreen(child: Text('covered')));
      await harness.settle(tester);
      FakeImage.releaseAll();
      await harness.settle(tester);
      expect(find.text('covered'), findsOneWidget);
      final behind = harness.readDb(book.id)!;
      App.globalBack();
      await harness.settle(tester);
      await harness.close(tester);
      expect(behind.readEpisode, isEmpty);
      expect(harness.readDb(book.id)!.readEpisode, {1});
    });
  }

  for (final method in ['1', '5']) {
    testWidgets('unlock restores keyboard turning (mode $method)', (tester) async {
      final answer = Completer<bool>();
      const channel = MethodChannel('plugins.flutter.io/local_auth');
      final binding = tester.binding;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel, (_) => answer.future);
      addTearDown(() {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        OverlayWidget.lockScreen.value = null;
        AuthPage.initial = true;
        AuthPage.lock = false;
      });
      appdata.settings[9] = method;
      await harness.open(tester, harness.createComic([10]));
      final reader = harness.logic();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await harness.settle(tester);
      final beforeLock = reader.index;
      expect(beforeLock, greaterThan(1));

      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      AuthPage.show();
      await harness.settle(tester);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await harness.settle(tester);
      expect(AuthPage.lock, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await harness.settle(tester);
      expect(reader.index, beforeLock);
      answer.complete(true);
      await harness.settle(tester);
      expect(AuthPage.lock, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await harness.settle(tester);
      final afterUnlock = reader.index;
      await harness.close(tester);
      expect(afterUnlock, greaterThan(beforeLock));
    });
  }

  testWidgets('automatic page turns pause behind a dialog', (tester) async {
    appdata.settings[9] = '1';
    final book = harness.createComic([6]);
    await harness.open(tester, book);
    final reader = harness.logic();
    reader.runningAutoPageTurning = true;
    reader.autoPageTurning();
    showDialog<void>(
        context: App.globalContext!,
        builder: (_) => const Dialog.fullscreen(child: Text('covered')));
    await harness.settle(tester, steps: 22);
    final hiddenPage = reader.index;
    App.globalBack();
    await harness.settle(tester, steps: 15);
    reader.stopAutoReading();
    await harness.close(tester);
    expect(hiddenPage, 1);
    expect(reader.index, greaterThan(1));
  });
}
