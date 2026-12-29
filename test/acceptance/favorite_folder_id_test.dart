import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    LocalFavoritesManager().createFolderWith('0', [makeFavorite('one')]);
  });

  testWidgets('an existing local folder cannot satisfy a remote addition',
      (tester) async {
    final additions = <(String, int)>[];
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => Scaffold(body: FavoriteComicWidget(
      havePlatformFavorite: true,
      needLoadFolderData: false,
      initialFolder: '0',
      folders: const {'0': 'remote'},
      localFavoriteItem: makeFavorite('one'),
      setFavorite: (_) {},
      selectFolderCallback: (folder, page) async {
        additions.add((folder, page));
        return const Res(true);
      },
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    expect(additions, [('0', 0)]);
    await tester.pump(const Duration(seconds: 3));
  });
}
