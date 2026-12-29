import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/explore_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  Future<void> open(WidgetTester tester, ExplorePageData page) async {
    final sources = ComicSource.sources;
    final pages = appdata.appSettings.explorePages;
    addTearDown(() {
      ComicSource.sources = sources;
      appdata.appSettings.explorePages = pages;
    });
    ComicSource.sources = [
      ComicSource.named(
          name: 'Example', key: 'example', filePath: '', explorePages: [page]),
    ];
    appdata.appSettings.explorePages = [page.title];
    await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: ExplorePage())));
    await tester.pump();
  }

  testWidgets('late sections cannot replace a refreshed explore page',
      (tester) async {
    final old = Completer<Res<List<ExplorePagePart>>>();
    var calls = 0;
    await open(tester, ExplorePageData.named(
      title: 'sections',
      type: ExplorePageType.singlePageWithMultiPart,
      loadMultiPart: () async {
        if (++calls == 1) return old.future;
        return const Res([ExplorePagePart('new', [], null)]);
      },
    ));
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pump();
    await tester.pump();
    expect(find.text('new'), findsOneWidget);
    old.complete(const Res.error('stale'));
    await tester.pumpAndSettle();
    expect(find.text('new'), findsOneWidget);
    expect(find.text('stale'), findsNothing);
    expect(calls, 2);
  });

  testWidgets('a failed explore request offers a retry', (tester) async {
    var calls = 0;
    await open(tester, ExplorePageData.named(
      title: 'sections',
      type: ExplorePageType.singlePageWithMultiPart,
      loadMultiPart: () async {
        if (++calls == 1) throw StateError('offline');
        return const Res([ExplorePagePart('ready', [], null)]);
      },
    ));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text('ready'), findsOneWidget);
  });

  testWidgets('mixed explore retries failed first and following pages in place',
      (tester) async {
    final requests = <int>[];
    await open(tester, ExplorePageData.named(
      title: 'mixed',
      type: ExplorePageType.mixed,
      loadMixed: (index) async {
        requests.add(index);
        if (requests.length.isOdd) throw StateError('offline');
        return Res(List<Object>.unmodifiable([
          ExplorePagePart('section $index', [], null),
        ]),
            subData: 2);
      },
    ));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    expect(find.text('section 1'), findsOneWidget);
    final state = tester
        .element(find.text('section 1'))
        .findAncestorStateOfType<MultiPageLoadingState>()!;
    state.nextPage();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(state.isLoading, isFalse);
    state.nextPage();
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('section 2'), findsOneWidget);
    expect(requests, [1, 1, 2, 2]);
  });
}
