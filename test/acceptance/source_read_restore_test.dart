import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/category_comics_page.dart';
import 'package:pica_comic/pages/explore_page.dart';
import 'package:pica_comic/pages/ranking_page.dart';
import 'package:pica_comic/pages/search_result_page.dart';

import '../fake_webdav.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  tearDown(() => ComicSource.sources = []);

  testWidgets('an old explore request cannot strand the new page',
      (tester) async {
    final pending = Completer<Res<List<ExplorePagePart>>>();
    ComicSource source(bool old) => ComicSource.named(
          key: 'example',
          name: 'Example',
          filePath: '',
          explorePages: [
            ExplorePageData.named(
              title: 'sections',
              type: ExplorePageType.singlePageWithMultiPart,
              loadMultiPart: () async => old
                  ? await pending.future
                  : const Res([ExplorePagePart('fresh', [], null)]),
            ),
          ],
        );
    ComicSource.sources = [source(true)];
    appdata.appSettings.explorePages = ['sections'];
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: ExplorePage())));
    await tester.pump();
    await SessionGate.runRestore(() async {
      ComicSource.sources = [source(false)];
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('fresh'), findsOneWidget);
    pending.complete(const Res.error('old'));
    await tester.pumpAndSettle();
    expect(find.text('old'), findsNothing);
  });

  for (final page in const [
    SearchResultPage(keyword: 'title', sourceKey: 'gone'),
    RankingPage(sourceKey: 'gone'),
    CategoryComicsPage(category: 'name', categoryKey: 'gone'),
  ]) {
    testWidgets('source removed while opening ${page.runtimeType}',
        (tester) async {
      await tester.pumpWidget(MaterialApp(home: page));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('数据刚恢复，请重试'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  }
}
