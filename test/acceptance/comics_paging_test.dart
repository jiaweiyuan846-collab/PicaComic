import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/network/res.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('a refresh invalidates pending pages and resets pagination',
      (tester) async {
    final logic = ComicsPageLogic<int>();
    logic.get((_) async => Res([1], subData: 10));
    await tester.pump();
    logic.loadNextPage((_) async => Res([2]));
    await tester.pump();
    expect(logic.current, 2);
    final latePage = Completer<Res<List<int>>>();
    logic.loadNextPage((_) => latePage.future);
    logic.refresh();
    logic.get((_) async => Res([4]));
    await tester.pump();
    latePage.complete(Res([3]));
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
    logic.get((_) async => Res([2]));
    await tester.pump();
    previous.complete(Res([1]));
    await tester.pump();
    expect(logic.comics, [2]);
  });
}
