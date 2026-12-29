import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/pages/explore_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('refresh with no available sources does not index an empty list',
      (tester) async {
    ComicSource.sources = [];
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: ExplorePage())));
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
