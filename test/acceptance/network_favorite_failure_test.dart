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
