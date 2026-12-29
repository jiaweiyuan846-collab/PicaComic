import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';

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
