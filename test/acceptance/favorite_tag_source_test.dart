import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

void main() {
  final manager = LocalFavoritesManager();
  final first = ComicSource.named(
      name: 'A',
      key: 'fakea',
      filePath: 'a.js',
      loadComicInfo: (_) async => const Res.error('404'));
  final second = ComicSource.named(
      name: 'B',
      key: 'fakeb',
      filePath: 'b.js',
      loadComicInfo: (_) async => const Res.error('offline'));

  setUpAll(() async {
    await initTestApp();
    await HistoryManager().init();
    await manager.init();
    ComicSource.sources = [first, second];
    final db = sqlite3.open('${App.dataPath}/local_favorite.db');
    for (final folder in ['Tags', 'Cancel', 'CheckTags', 'Denied', 'Removed']) {
      manager.createFolder(folder);
      for (final source in ComicSource.sources) {
        db.execute('INSERT INTO "$folder" VALUES (?,?,?,?,?,?,?,?)',
            ['same', source.name, '', source.intKey, 'old', '', '', 1]);
      }
    }
    db.execute("CREATE TRIGGER denied BEFORE UPDATE ON Denied "
        "BEGIN SELECT RAISE(ABORT,'busy'); END");
    db.dispose();
  });
  tearDownAll(() => ComicSource.sources = []);

  FavoriteItem read(String folder, ComicSource source) =>
      manager.getComic(folder, 'same', FavoriteType(source.intKey));

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
  }

  Future<FavoriteItem> edit(WidgetTester tester, String folder) async {
    await open(tester);
    final item = read(folder, first);
    LocalFavoriteTile(item, folder, () {}, true).editTags();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'new');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('new'), findsOneWidget);
    return item;
  }

  testWidgets('editing tags only changes the selected source', (tester) async {
    final item = await edit(tester, 'Tags');
    await tester.tap(find.text('提交'));
    await tester.pumpAndSettle();
    expect(item.tags, ['old', 'new']);
    expect(read('Tags', first).tags, item.tags);
    expect(read('Tags', second).tags, ['old']);
  });

  testWidgets('dismissing the editor discards its draft', (tester) async {
    final item = await edit(tester, 'Cancel');
    App.globalBack();
    await tester.pumpAndSettle();
    expect(item.tags, ['old']);
    expect(read('Cancel', first).tags, item.tags);
  });

  testWidgets('failed tag updates keep the draft and the stored tags',
      (tester) async {
    final item = await edit(tester, 'Denied');
    await tester.tap(find.text('提交'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('失败'), findsOneWidget);
    expect(find.text('new'), findsOneWidget);
    expect(item.tags, ['old']);
    expect(read('Denied', first).tags, item.tags);
    App.globalBack();
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('checking a removed source completes without marking it missing',
      (tester) async {
    final sources = ComicSource.sources;
    addTearDown(() => ComicSource.sources = sources);
    ComicSource.sources = [second];
    await open(tester);
    final done = checkFolder('Removed');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    final finished = find.text('Network Error: 2').evaluate().isNotEmpty;
    App.globalBack();
    await tester.pumpAndSettle();
    await done;
    expect(finished, isTrue);
    expect(read('Removed', first).tags, ['old']);
    expect(read('Removed', second).tags, ['old']);
  });

  testWidgets('a missing comic only marks its source unavailable',
      (tester) async {
    await open(tester);
    final done = checkFolder('CheckTags');
    await tester.pumpAndSettle();
    expect(find.text('Unavailable: 1'), findsOneWidget);
    App.globalBack();
    await tester.pumpAndSettle();
    await done;
    expect(read('CheckTags', first).tags, ['Unavailable', 'old']);
    expect(read('CheckTags', second).tags, ['old']);
  });
}
