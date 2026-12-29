import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/pages/image_favorites.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

void main() {
  final manager = LocalFavoritesManager();
  final item = makeFavorite('one');
  const folder = 'Blocked';
  const image = ImageFavorite('fake-1', 'test.png', 'One', 1, 2, {});

  setUpAll(() async {
    await initTestApp();
    await HistoryManager().init();
    await manager.init();
    manager.createFolder(folder);
    final db = sqlite3.open('${App.dataPath}/local_favorite.db');
    db.execute("INSERT INTO Blocked VALUES ('one','One','',0,'','','',1)");
    db.execute("CREATE TRIGGER denied BEFORE DELETE ON Blocked "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    db.execute("INSERT INTO folder_order VALUES ('Blocked', 1)");
    db.execute("CREATE TRIGGER deniedFolder BEFORE DELETE ON folder_order "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    db.dispose();
    ImageFavoriteManager.add(image);
    final history = sqlite3.open('${App.dataPath}/history.db');
    history.execute("CREATE TRIGGER denied BEFORE DELETE ON image_favorites "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    history.dispose();
  });

  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => const Scaffold(body: Text('here')));
    await tester.pumpAndSettle();
  }

  Future<void> checkFailure(WidgetTester tester) async {
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('失败'), findsOneWidget);
    expect(find.text('删除成功'), findsNothing);
    expect(find.text('here'), findsOneWidget);
    expect(manager.comicExists(folder, item.target, item.type.key), isTrue);
    await tester.pump(const Duration(seconds: 3));
  }

  for (final desktop in [false, true]) {
    testWidgets('failed unfavorite stays visible (desktop=$desktop)',
        (tester) async {
      await start(tester);
      var removed = false;
      final tile = LocalFavoriteTile(item, folder, () => removed = true, true);
      if (desktop) {
        tile.onSecondaryTap_(TapDownDetails());
      } else {
        tile.showMenu();
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消收藏'));
      await checkFailure(tester);
      expect(removed, isFalse);
    });
  }

  testWidgets('failed batch removal keeps the selection', (tester) async {
    await start(tester);
    final page = FavoritesPage();
    addTearDown(page.controller.dispose);
    page.controller
      ..current = folder
      ..isNetwork = false
      ..selectedComics = [item];
    page.multiSelectedMenu();
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await checkFailure(tester);
    expect(page.controller.selectedComics, [item]);
  });

  testWidgets('failed folder removal leaves the original page open',
      (tester) async {
    await start(tester);
    final page = FavoritesPage();
    addTearDown(page.controller.dispose);
    page.controller
      ..current = folder
      ..isNetwork = false;
    page.deleteFolder(folder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await checkFailure(tester);
    expect(page.controller.current, folder);
  });

  testWidgets('cancelling a long-press deletion keeps the folder page',
      (tester) async {
    await start(tester);
    final page = FavoritesPage();
    page.controller
      ..current = null
      ..isNetwork = null
      ..selectingFolder = true;
    App.globalTo(() => page);
    await tester.pumpAndSettle();
    await tester.longPress(find.text(folder));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text(folder), findsOneWidget);
    expect(manager.comicExists(folder, item.target, item.type.key), isTrue);
  });

  testWidgets('failed image removal leaves the bookmark intact', (tester) async {
    await start(tester);
    const FavoriteImageTile(image).onLongTap();
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await checkFailure(tester);
    expect(ImageFavoriteManager.exist(image.id, image.ep, image.page), isTrue);
  });
}
