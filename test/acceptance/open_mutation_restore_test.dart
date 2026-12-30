import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart' hide Comment;
import 'package:pica_comic/components/comment.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/net_fav_to_local.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/favorites/network_favorite_page.dart';
import 'package:pica_comic/pages/picacg/comments_page.dart';

import 'sync_harness.dart';

class _Pica extends Fake implements PicacgNetwork {
  int writes = 0;

  @override
  Future<Comments> getCommends(String id, {String type = 'comics'}) async =>
      Comments([
        Comment('name', '', 'id', 1, 'text', 0, 'comment', false, 0, null,
            null, '2020-01-01 00:00:00'),
      ], id, 1, 1);

  @override
  Future<bool> likeOrUnlikeComment(String id) async {
    writes++;
    return true;
  }

  @override
  Future<bool> comment(String id, String text, bool isReply,
      {String type = 'comics'}) async {
    writes++;
    return true;
  }
}

void main() {
  setUpAll(() async {
    await initTestApp();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  tearDown(() {
    ComicSource.sources.clear();
    PicacgNetwork.cache = null;
  });

  Future<void> open(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    App.globalTo(() => Scaffold(body: page));
    await tester.pumpAndSettle();
  }

  Future<void> check(WidgetTester tester) async {
    await tester.pumpAndSettle();
    expect(find.text('数据刚恢复，请重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  }

  for (final beforeTap in [true, false]) {
    testWidgets('favorite panel invalidated before tap=$beforeTap',
        (tester) async {
      int writes = 0;
      final pending = Completer<Res<bool>>();
      bool changed = false;
      await open(tester, FavoriteComicWidget(
        havePlatformFavorite: true,
        needLoadFolderData: false,
        favoriteOnPlatform: true,
        localFavoriteItem: makeFavorite('id'),
        setFavorite: (_) => changed = true,
        cancelPlatformFavorite: () {
          writes++;
          return pending.future;
        },
      ));
      if (beforeTap) await SessionGate.runRestore(() async {});
      await tester.tap(find.text('取消收藏'));
      if (!beforeTap) await SessionGate.runRestore(() async {});
      pending.complete(const Res(true));
      await check(tester);
      expect(writes, beforeTap ? 0 : 1);
      expect(changed, isFalse);
      expect(find.text('取消收藏成功'), findsNothing);
    });
  }

  for (final deleting in [true, false]) {
    testWidgets('open favorite folder confirmation (delete=$deleting)',
        (tester) async {
      int writes = 0;
      Future<Res<bool>> write(String _) async {
        writes++;
        return const Res(true);
      }
      FavoriteData data(String name) => FavoriteData(
          key: 'remote',
          title: 'remote',
          multiFolder: true,
          loadFolders: ([_]) async => Res({'7': name}),
          loadComic: (_, [folder]) async => const Res([]),
          addFolder: write,
          deleteFolder: write);
      ComicSource source(String name) => ComicSource.named(
          key: 'remote', name: name, filePath: '', favoriteData: data(name));
      final old = source('old');
      ComicSource.sources = [old];
      await open(tester, NetworkFavoritePage(old.favoriteData!));
      await tester.tap(deleting
          ? find.byIcon(Icons.delete_forever_outlined)
          : find.text('创建收藏夹'));
      await tester.pumpAndSettle();
      if (!deleting) await tester.enterText(find.byType(TextField), 'draft');
      await SessionGate.runRestore(() async {
        ComicSource.sources = [source('new')];
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text(deleting ? '确认' : '提交'));
      await check(tester);
      expect(writes, 0);
      expect(find.text('new'), findsOneWidget);
      expect(find.text('old'), findsNothing);
    });
  }

  for (final like in [false, true]) {
    testWidgets('Picacg: old comment page cannot submit (like=$like)',
        (tester) async {
      final client = _Pica();
      PicacgNetwork.cache = client;
      await open(tester, const CommentsPage('id'));
      await tester.enterText(find.byType(TextField), 'draft');
      await SessionGate.runRestore(() async {});
      if (like) {
        tester.widget<CommentTile>(find.byType(CommentTile)).like!();
      } else {
        await tester.tap(find.byIcon(Icons.send));
      }
      await check(tester);
      expect(client.writes, 0);
    });
  }

  testWidgets('never import network favorites across a restore', (tester) async {
    await open(tester, const SizedBox.shrink());
    int pages = 0;
    final first = Completer<Res<List<String>>>();
    startConvert<String>((page) {
      pages++;
      return page == 1 ? first.future : Future.value(const Res(['new']));
    }, null, App.globalContext!, 'mixed', makeFavorite, 'fake', false, {});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(pages, 1);
    await SessionGate.runRestore(() async {});
    first.complete(const Res(['old'], subData: 2));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 150));
    }
    expect(pages, 1);
    expect(LocalFavoritesManager().folderNames, isNot(contains('mixed')));
    await check(tester);
  });
}
