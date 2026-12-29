import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/pre_search_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  for (final withSource in [false, true]) {
    testWidgets('no searchable source (has source=$withSource)', (tester) async {
      ComicSource.sources = [
        if (withSource)
          ComicSource.named(name: 'Empty', key: 'empty', filePath: 'empty.js')
      ];
      addTearDown(() => ComicSource.sources = []);
      appdata.settings[63] = 'empty';
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: PreSearchPage(initialValue: 'test')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(PreSearchPage), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });
  }
}
