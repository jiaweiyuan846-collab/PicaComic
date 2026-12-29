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

  Future<void> open(WidgetTester tester, List<(String, int)> calls,
      String book, {bool localOnly = false, String? initial = 'Picacg'}) async {
    final item = makeFavorite(book);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => Scaffold(body: FavoriteComicWidget(
      havePlatformFavorite: !localOnly,
      needLoadFolderData: false,
      initialFolder: localOnly ? '0' : initial,
      folders: const {'Picacg': 'source', 'other': 'other source'},
      localFavoriteItem: item,
      setFavorite: (_) {},
      selectFolderCallback: (folder, page) async {
        calls.add((folder, page));
        if (page == 0) return const Res.error('remote');
        return LocalFavoritesManager().tryAddComics(folder, [item]);
      },
    )));
    await tester.pumpAndSettle();
  }

  Future<void> swipe(WidgetTester tester, {bool toLocal = true}) async {
    await tester.fling(find.byType(TabBarView),
        Offset(toLocal ? -650 : 650, 0), 1300);
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
  }

  testWidgets('swiping to a same-name local folder never posts remotely',
      (tester) async {
    final calls = <(String, int)>[];
    LocalFavoritesManager().createFolderWith('Picacg', [makeFavorite('one')]);
    await open(tester, calls, 'one');
    await swipe(tester);
    expect(find.text('Picacg').hitTestable(), findsOneWidget);
    expect(find.text('已收藏').hitTestable(), findsWidgets);
    expect(find.text('source').hitTestable(), findsNothing);
    await submit(tester);
    expect(calls, isEmpty);
    expect(find.text('选择收藏夹'), findsOneWidget);
    expect(find.byType(AnimatedCheckIcon).hitTestable(), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  for (final mode in ['swipe', 'tap', 'local-only']) {
    testWidgets('only the selected local target is used after $mode',
        (tester) async {
      final calls = <(String, int)>[];
      final folder = 'folder-$mode';
      final item = makeFavorite('book-$mode');
      final local = LocalFavoritesManager()..createFolder(folder);
      await open(tester, calls, item.target, localOnly: mode == 'local-only');
      if (mode == 'swipe') {
        await swipe(tester);
      } else if (mode == 'tap') {
        await tester.tap(find.text('本地'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text(folder).hitTestable());
      await tester.pumpAndSettle();
      await submit(tester);
      expect(calls, [(folder, 1)]);
      expect(local.foldersOf(item.target, item.type), contains(folder));
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('both tabs keep their own selection across taps and swipes',
      (tester) async {
    final calls = <(String, int)>[];
    await open(tester, calls, 'two');
    await tester.tap(find.text('other source'));
    await tester.pumpAndSettle();
    await swipe(tester);
    await tester.tap(find.text('0').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('网络'));
    await tester.pumpAndSettle();
    await submit(tester);
    expect(calls, [('other', 0)]);
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.text('本地'));
    await tester.pumpAndSettle();
    await submit(tester);
    expect(calls, [('other', 0), ('0', 1)]);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a deleted local selection cannot be submitted', (tester) async {
    final calls = <(String, int)>[];
    final local = LocalFavoritesManager()..createFolder('gone');
    await open(tester, calls, 'removed');
    await swipe(tester);
    await tester.tap(find.text('gone').hitTestable());
    await tester.pumpAndSettle();
    local.deleteFolder('gone');
    await submit(tester);
    expect(calls, isEmpty);
    expect(find.text('选择收藏夹'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('stale default folder is not sent to the platform',
      (tester) async {
    final calls = <(String, int)>[];
    await open(tester, calls, 'three', initial: 'missing');
    await submit(tester);
    expect(calls, isEmpty);
    expect(find.text('选择收藏夹'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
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
