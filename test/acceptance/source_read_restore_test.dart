import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/all_search.dart';
import 'package:pica_comic/pages/category_comics_page.dart';
import 'package:pica_comic/pages/explore_page.dart';
import 'package:pica_comic/pages/pre_search_page.dart';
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

  test('a new script can change search choices without losing the query', () async {
    ComicSource source(List<String> keys) => ComicSource.named(
          key: 'example',
          name: 'Example',
          filePath: '',
          searchPageData: SearchPageData.named(
            searchOptions: [
              for (final key in keys)
                SearchOptions(LinkedHashMap.of({key: key}), key),
            ],
          ),
        );
    ComicSource.sources = [source(['old'])];
    appdata.appSettings.initialSearchTarget = 'example';
    final page = PreSearchPage(initialValue: 'query');
    addTearDown(page.searchController.dispose);
    expect(page.searchController.options, ['old']);
    await SessionGate.runRestore(() async {
      ComicSource.sources = [source(['new', 'extra'])];
    });
    expect(page.searchController.options, ['new', 'extra']);
    expect(page.controller.text, 'query');
    expect(page.comicSources.single, same(ComicSource.sources.single));
  });

  testWidgets('all search refreshes the submitted query, never a draft',
      (tester) async {
    final requests = <String>[];
    final pending = Completer<void>();
    ComicSource source(String version) => ComicSource.named(
          key: 'example',
          name: version,
          filePath: '',
          searchPageData: SearchPageData.named(
            loadPage: (keyword, page, options) async {
              requests.add('$version/$keyword');
              if (version == 'old') await pending.future;
              return const Res([]);
            },
          ),
        );
    ComicSource.sources = [source('old')];
    await tester.pumpWidget(const MaterialApp(home: AllSearch('sent')));
    await tester.pump();
    expect(requests, ['old/sent']);
    await tester.enterText(find.byType(TextField), 'draft');
    await SessionGate.runRestore(() async {
      ComicSource.sources = [source('new')];
    });
    await tester.pump();
    pending.complete();
    await tester.pumpAndSettle();
    expect(requests, ['old/sent', 'new/sent']);
    expect(find.text('draft'), findsOneWidget);
    expect(find.textContaining('加载中'), findsNothing);
  });

  for (final rollback in [false, true]) {
    testWidgets('one source preserves selected source, query and draft on '
        'restore (rollback=$rollback)', (tester) async {
      final requests = <String>[];
      ComicSource source(String key, String generation) => ComicSource.named(
            key: key,
            name: key,
            filePath: '',
            searchPageData: SearchPageData.named(
              loadPage: (keyword, page, options) async {
                requests.add('$generation/$key/$keyword');
                return const Res([]);
              },
            ),
          );
      ComicSource.sources = [source('first', 'old'), source('second', 'old')];
      await tester.pumpWidget(const MaterialApp(
        home: SearchResultPage(keyword: 'initial', sourceKey: 'first'),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.dataset_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('second'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      TextEditingController field() =>
          tester.widget<EditableText>(find.byType(EditableText)).controller;
      field().text = 'submitted';
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(requests.last, 'old/second/submitted');
      field().text = 'draft';
      field().selection = const TextSelection.collapsed(offset: 2);
      requests.clear();
      final changed = SessionGate.runRestore(() async {
        ComicSource.sources = [source('first', 'new'), source('second', 'new')];
        if (rollback) throw StateError('rollback');
      });
      if (rollback) {
        await expectLater(changed, throwsStateError);
      } else {
        await changed;
      }
      await tester.pumpAndSettle();
      expect(requests, ['new/second/submitted']);
      expect(field().text, 'draft');
      expect(field().selection.baseOffset, 2);
    });
  }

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
