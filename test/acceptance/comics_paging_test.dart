import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/res.dart';

import 'sync_harness.dart';

class _ListPage extends ComicsPage<CustomComic> {
  const _ListPage(this.requests, this.onTap);

  final List<int> requests;
  final VoidCallback onTap;

  @override
  String get sourceKey => 'example';
  @override
  String? get title => null;
  @override
  String get tag => 'test';

  @override
  Future<Res<List<CustomComic>>> getComics(int i) async {
    requests.add(i);
    if (requests.length == 2) return const Res.error('offline');
    return Res([CustomComic('row $i', '', '', '$i', const [], '', sourceKey)],
        subData: 2);
  }

  @override
  Widget buildItem(BuildContext context, CustomComic item) =>
      TextButton(onPressed: onTap, child: Text(item.title));
}

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('a failed continuation keeps existing rows usable until retry',
      (tester) async {
    final mode = appdata.settings[25];
    addTearDown(() => appdata.settings[25] = mode);
    appdata.settings[25] = '0';
    final requests = <int>[];
    var tapped = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: _ListPage(requests, () => tapped = true))));
    await tester.pumpAndSettle();
    expect(requests, [1, 2]);
    expect(find.text('row 1'), findsOneWidget);
    await tester.tap(find.text('row 1'));
    expect(tapped, isTrue);
    expect(find.text('offline'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(requests, [1, 2, 2]);
    expect(find.text('row 1'), findsOneWidget);
    expect(find.text('row 2'), findsOneWidget);
    expect(find.text('offline'), findsNothing);
  });

  testWidgets('a refresh invalidates pending pages and resets pagination',
      (tester) async {
    final logic = ComicsPageLogic<int>();
    logic.get((_) async => const Res([1], subData: 10));
    await tester.pump();
    logic.loadNextPage((_) async => const Res([2]));
    await tester.pump();
    expect(logic.current, 2);
    final latePage = Completer<Res<List<int>>>();
    logic.loadNextPage((_) => latePage.future);
    logic.refresh();
    logic.get((_) async => const Res([4]));
    await tester.pump();
    latePage.complete(const Res([3]));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(logic.comics, [4]);
    expect(logic.current, 1);
    expect(logic.maxPage, isNull);
    expect(logic.dividedComics, {1: [4]});
  });

  testWidgets('refresh discards an older first page', (tester) async {
    final logic = ComicsPageLogic<int>();
    final previous = Completer<Res<List<int>>>();
    logic.get((_) => previous.future);
    logic.refresh();
    logic.get((_) async => const Res([2]));
    await tester.pump();
    previous.complete(const Res([1]));
    await tester.pump();
    expect(logic.comics, [2]);
  });

  testWidgets('a thrown list request can be retried', (tester) async {
    final logic = ComicsPageLogic<int>();
    logic.get((_) async => throw StateError('offline'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(logic.loadingData, isFalse);
    expect(logic.message, isNotEmpty);
    logic.refresh();
    logic.get((_) async => const Res([1]));
    await tester.pump();
    logic.loadNextPage((_) async => throw StateError('offline'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(logic.current, 1);
    expect(logic.loadingData, isFalse);
    logic.loadNextPage((_) async => const Res([2]));
    await tester.pump();
    expect(logic.comics, [1, 2]);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a failed next page must not skip its contents', (tester) async {
    final logic = ComicsPageLogic<int>();
    logic.get((_) async => const Res([1]));
    await tester.pump();
    logic.loadNextPage((_) async => const Res.error('offline'));
    await tester.pump();
    expect(logic.current, 1);
    logic.loadNextPage((page) async => Res([page]));
    await tester.pump();
    expect(logic.comics, [1, 2]);
    await tester.pump(const Duration(seconds: 3));
  });
}
