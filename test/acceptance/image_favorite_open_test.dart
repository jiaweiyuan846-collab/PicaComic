import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/image_favorites.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

void main() {
  final harness = ReaderTestHarness();
  setUpAll(harness.setUpAll);
  tearDownAll(harness.tearDownAll);
  setUp(harness.resetSettings);

  for (final removed in [false, true]) {
    testWidgets('a chapterless image favorite opens (removed=$removed)',
        (tester) async {
      final requests = <String?>[];
      ComicSource.sources = [
        if (!removed)
          ComicSource.named(
              name: 'Fake',
              key: 'fake',
              filePath: '${harness.root.path}/fake.js',
              loadComicPages: (id, ep) async {
                requests.add(ep);
                return const Res.error('offline');
              })
      ];
      addTearDown(() => ComicSource.sources = []);
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: const Scaffold()));
      const favorite = ImageFavorite('fake-123', 'test.png', 'Test', 0, 1,
          {'eps': null});
      const FavoriteImageTile(favorite).onTap();
      await harness.settle(tester);
      expect(tester.takeException(), isNull);
      final page =
          tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
      expect(page.readingData.hasEp, isFalse);
      expect(page.readingData.sourceKey, 'fake');
      expect(requests, removed ? isEmpty : [null]);
      await harness.close(tester);
    });
  }
}
