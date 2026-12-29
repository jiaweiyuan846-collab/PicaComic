import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/network_favorite_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  for (final failed in [false, true]) {
    testWidgets('JM removal refreshes the folder only on success ($failed)',
        (tester) async {
      int loads = 0;
      final calls = <(String, String, bool)>[];
      final data = FavoriteData(
          key: 'jm',
          title: 'example',
          multiFolder: true,
          loadFolders: ([id]) async => const Res({'7': 'folder'}),
          loadComic: (_, [folder]) async {
            loads++;
            return const Res(<BaseComic>[], subData: 1);
          },
          addOrDelFavorite: (id, folder, adding) async {
            calls.add((id, folder, adding));
            if (failed) throw StateError('offline');
            // JM returns the new favorite state, false after removal.
            return const Res(false);
          });
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: Scaffold(body: NetworkFavoritePage(data))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('folder'));
      await tester.pumpAndSettle();
      final page = tester.widget<ComicsPage<BaseComic>>(
          find.byWidgetPredicate((widget) => widget is ComicsPage<BaseComic>));
      final options = page.addonMenuOptions;
      expect(options, isNotNull);
      final before = loads;
      options!.singleWhere((item) => item.title == '取消收藏').onTap('a');
      await tester.pumpAndSettle();
      expect(calls, [('a', '7', false)]);
      expect(loads, failed ? before : before + 1);
      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);
      if (failed) {
        expect(find.text('取消收藏失败'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
      }
    });
  }
}
