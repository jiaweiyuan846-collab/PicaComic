import 'dart:async';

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
  });

  Future<void> open(WidgetTester tester, FavoriteComicWidget panel) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => Scaffold(body: panel));
    await tester.pumpAndSettle();
  }

  for (final throws in [false, true]) {
    testWidgets('folder failure waits for one explicit retry (throws=$throws)',
        (tester) async {
      var requests = 0;
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: Scaffold(body: FavoriteComicWidget(
            havePlatformFavorite: true,
            needLoadFolderData: true,
            localFavoriteItem: makeFavorite('one'),
            setFavorite: (_) {},
            foldersLoader: () async {
              if (++requests == 1) {
                if (throws) throw StateError('offline');
                return const Res.error('offline');
              }
              return const Res({'0': 'remote'});
            },
          ))));
      for (var i = 0; i < 9; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(tester.takeException(), isNull);
      expect(requests, 1);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(requests, 2);
      expect(find.text('remote'), findsOneWidget);
    });
  }

  testWidgets('closing while folders load ignores the late result',
      (tester) async {
    final pending = Completer<Res<Map<String, String>>>();
    var requests = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: FavoriteComicWidget(
          havePlatformFavorite: true,
          needLoadFolderData: true,
          localFavoriteItem: makeFavorite('one'),
          setFavorite: (_) {},
          foldersLoader: () {
            requests++;
            return pending.future;
          },
        ))));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    pending.complete(const Res({'0': 'remote'}));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(requests, 1);
  });

  for (final folder in [false, true]) {
    testWidgets('remote removal exceptions release the panel (folder=$folder)',
        (tester) async {
      bool changed = false;
      int attempts = 0;
      Future<Res<bool>> remove() async {
        attempts++;
        throw RangeError('offline');
      }

      await open(tester, FavoriteComicWidget(
        havePlatformFavorite: true,
        needLoadFolderData: folder,
        favoriteOnPlatform: !folder,
        foldersLoader: () async => const Res({'1': 'folder'}, subData: ['1']),
        initialFolder: folder ? '1' : null,
        localFavoriteItem: makeFavorite('one'),
        setFavorite: (_) => changed = true,
        cancelPlatformFavorite: remove,
        cancelPlatformFavoriteWithFolder: (_) => remove(),
      ));
      await tester.tap(find.text('取消收藏'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('取消收藏失败'), findsOneWidget);
      expect(changed, isFalse);
      await tester.pump(const Duration(seconds: 3));
      await tester.tap(find.text('取消收藏'));
      await tester.pump();
      expect(attempts, 2);
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('a thrown addition does not strand the loading indicator',
      (tester) async {
    await open(tester, FavoriteComicWidget(
      havePlatformFavorite: true,
      needLoadFolderData: false,
      initialFolder: '1',
      folders: const {'1': 'remote'},
      localFavoriteItem: makeFavorite('one'),
      setFavorite: (_) {},
      selectFolderCallback: (_, __) async => throw StateError('offline'),
    ));
    await tester.tap(find.text('收藏'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('添加收藏失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('closing the panel while removing does not pop the next page',
      (tester) async {
    final pending = Completer<Res<bool>>();
    await open(tester, FavoriteComicWidget(
      havePlatformFavorite: true,
      needLoadFolderData: false,
      favoriteOnPlatform: true,
      localFavoriteItem: makeFavorite('one'),
      setFavorite: (_) {},
      cancelPlatformFavorite: () => pending.future,
    ));
    await tester.tap(find.text('取消收藏'));
    await tester.pump();
    App.globalBack();
    await tester.pumpAndSettle();
    App.globalTo(() => const Scaffold(body: Text('next')));
    await tester.pumpAndSettle();
    pending.complete(const Res.error('offline'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('next'), findsOneWidget);
  });

  testWidgets('removing the last two local folders clears the favorite state',
      (tester) async {
    final local = LocalFavoritesManager();
    final item = makeFavorite('two-local');
    local.createFolderWith('LastA', [item]);
    local.createFolderWith('LastB', [item]);
    bool? favoriteState;

    await open(tester, FavoriteComicWidget(
      havePlatformFavorite: false,
      needLoadFolderData: false,
      localFavoriteItem: item,
      setFavorite: (v) => favoriteState = v,
    ));
    await tester.tap(find.text('LastA'));
    await tester.tap(find.text('LastB'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消收藏'));
    await tester.pumpAndSettle();

    expect(local.foldersOf(item.target, item.type), isEmpty);
    expect(favoriteState, isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('removing one of two local folders keeps the favorite state',
      (tester) async {
    final local = LocalFavoritesManager();
    final item = makeFavorite('keep-local');
    local.createFolderWith('KeepA', [item]);
    local.createFolderWith('KeepB', [item]);
    bool? favoriteState;

    await open(tester, FavoriteComicWidget(
      havePlatformFavorite: false,
      needLoadFolderData: false,
      localFavoriteItem: item,
      setFavorite: (v) => favoriteState = v,
    ));
    await tester.tap(find.text('KeepA'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消收藏'));
    await tester.pumpAndSettle();

    expect(local.foldersOf(item.target, item.type), ['KeepB']);
    expect(favoriteState, isNull);
    await tester.pump(const Duration(seconds: 3));
  });
}
