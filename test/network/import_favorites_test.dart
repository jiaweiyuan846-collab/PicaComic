import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/net_fav_to_local.dart';
import 'package:pica_comic/network/res.dart';

import '../fake_webdav.dart';

void main() {
  setUpAll(() async {
    final root = await initTestApp();
    addTearDown(() => root.deleteSync(recursive: true));
  });

  testWidgets('cancelling after a page discards the incomplete import',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final next = Completer<Res<List<int>>>();
    var calls = 0;
    final result = getFavorites<int>(tester.element(find.text('home')), (page) {
      calls++;
      if (page == 1) return Future.value(const Res([1], subData: 2));
      return next.future;
    }, null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, 2);
    await tester.tap(find.byType(TextButton));
    await tester.pump();
    next.complete(const Res([2], subData: 2));
    await tester.pumpAndSettle();
    expect(await result, isNull);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('a failed page discards previously fetched items', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final result = getFavorites<int>(tester.element(find.text('home')),
        (page) async => page == 1
            ? const Res([1], subData: 2)
            : const Res.error('offline'), null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(await result, isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('a completed import returns every page once', (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    final result = getFavorites<int>(tester.element(find.text('home')),
        (page) async => Res([page], subData: 2), null, null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(await result, [1, 2]);
  });

  testWidgets('an empty second page cannot finish an announced three-page import',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const Scaffold(body: Text('home'))));
    for (final limit in <int?>[null, 6]) {
      final result = getFavorites<int>(tester.element(find.text('home')),
          (page) async => Res(page == 1 ? [1] : <int>[], subData: 3),
          null, limit);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(await result, isNull);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    }
  });
}
