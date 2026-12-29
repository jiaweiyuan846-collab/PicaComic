import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/network_favorite_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  Future<void> show(WidgetTester tester, FavoriteData data) =>
      tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: Scaffold(body: NetworkFavoritePage(data))));

  testWidgets('failed folder creation keeps its draft and allows retry',
      (tester) async {
    var attempts = 0;
    final data = FavoriteData(
        key: 'fake',
        title: 'test',
        multiFolder: true,
        loadComic: (_, [folder]) async => const Res([]),
        loadFolders: ([id]) async => const Res({'1': 'folder'}),
        addFolder: (name) async {
          if (++attempts == 1) throw StateError('offline');
          return const Res(true);
        });
    await show(tester, data);
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建收藏夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.tap(find.text('提交'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.textContaining('失败'), findsOneWidget);
    expect(find.text('draft'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.text('提交'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byType(TextField), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('late folder creation leaves the next page alone',
      (tester) async {
    final pending = Completer<Res<bool>>();
    final data = FavoriteData(
        key: 'fake',
        title: 'test',
        multiFolder: true,
        loadComic: (_, [folder]) async => const Res([]),
        loadFolders: ([id]) async => const Res({'1': 'folder'}),
        addFolder: (_) => pending.future);
    await show(tester, data);
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建收藏夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.tap(find.text('提交'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    pending.complete(const Res(true));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a thrown remote removal reports one failure', (tester) async {
    final data = FavoriteData(
        key: 'fake',
        title: 'test',
        multiFolder: true,
        loadComic: (_, [folder]) async => const Res([]),
        loadFolders: ([id]) async => const Res({'1': 'folder'}),
        deleteFolder: (_) async => throw StateError('offline'));
    await show(tester, data);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_forever_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('失败'), findsOneWidget);
    expect(find.text('folder'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('late remote folders are ignored after leaving', (tester) async {
    final pending = Completer<Res<Map<String, String>>>();
    final data = FavoriteData(
        key: 'fake',
        title: 'test',
        multiFolder: true,
        loadComic: (_, [folder]) async => const Res([]),
        loadFolders: ([id]) => pending.future);
    await show(tester, data);
    await tester.pumpWidget(const SizedBox());
    pending.complete(const Res({}));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
