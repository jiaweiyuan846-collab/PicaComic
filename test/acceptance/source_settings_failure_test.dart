import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
    appdata.settings[82] = '000000';
  });

  Future<void> show(WidgetTester tester) async {
    ComicSource.sources = [
      ComicSource.named(
          name: 'Example', key: 'fake', filePath: '${App.dataPath}/missing.js')
    ];
    addTearDown(() => ComicSource.sources = []);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(
            body: SingleChildScrollView(child: ComicSourceSettings()))));
    await tester.ensureVisible(find.text('Example'));
    await tester.pumpAndSettle();
  }

  testWidgets('invalid update address keeps the source enabled', (tester) async {
    await show(tester);
    await tester.tap(find.byIcon(Icons.update));
    expect(ComicSource.find('fake'), isNotNull);
    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('unsuccessful file deletion keeps the source', (tester) async {
    await show(tester);
    await tester.tap(find.byIcon(Icons.delete));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
    await tester.pumpAndSettle();
    expect(ComicSource.find('fake'), isNotNull);
    expect(find.textContaining('失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });
}
