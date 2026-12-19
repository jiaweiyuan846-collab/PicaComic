import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/all_search.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
      'search uses only enabled sources in saved order and retries failures',
      (tester) async {
    final previous = ComicSource.sources;
    addTearDown(() {
      ComicSource.sources = previous;
    });
    SharedPreferences.setMockInitialValues({
      'allSearch.order': <String>['second', 'first'],
      'allSearch.disabled': <String>['third'],
    });
    final calls = <String>[];
    ComicSource.sources = [
      for (final key in ['first', 'second', 'third'])
        ComicSource.named(
            name: key,
            key: key,
            filePath: 'mock',
            searchPageData:
                SearchPageData.named(loadPage: (query, page, options) async {
              calls.add(key);
              if (key == 'first' && calls.length == 2) {
                return const Res.error('offline');
              }
              return const Res([], subData: 1);
            }))
    ];
    await tester.pumpWidget(const MaterialApp(home: AllSearch('query')));
    await tester.pumpAndSettle();
    expect(calls, ['second', 'first']);
    final retry = find.textContaining('加载失败');
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(calls, ['second', 'first', 'first']);
    expect(find.textContaining('到底了'), findsNWidgets(2));
    await tester.tap(find.byTooltip('来源与优先级'));
    await tester.pumpAndSettle();
    expect(find.text('third'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(3));
  });
}
