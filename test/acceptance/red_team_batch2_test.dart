import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

const _sourceKey = 'redteam2';

/// Problems found before the final review of batch 2. They fail on 6c7148d8.
void main() {
  final h = ReaderTestHarness();
  final favorites = LocalFavoritesManager();
  final type = HistoryType(_sourceKey.hashCode);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
  });

  setUp(() {
    h.resetSettings();
    appdata.settings[9] = '1';
    appdata.settings[45] = '';
    appdata.settings[92] = '1';
    for (final folder in favorites.folderNames.toList()) {
      favorites.deleteFolder(folder);
    }
    ComicSource.sources.add(ComicSource.named(
      name: 'RedTeam',
      key: _sourceKey,
      filePath: '',
      loadComicInfo: (id) async => Res(ComicInfoData('重看测试 第2卷', '', '', '',
          {}, null, null, null, 0, null, _sourceKey, id)),
      loadComicPages: (id, ep) async =>
          Res([for (int i = 1; i <= 5; i++) '$id/1/$i']),
    ));
  });

  tearDown(() => ComicSource.sources.removeWhere((s) => s.key == _sourceKey));

  tearDownAll(h.tearDownAll);

  Future<void> openSecond(WidgetTester tester, int page, bool finished) async {
    final id = 'vol2-$page';
    HistoryManager().addHistory(History(type, DateTime.now(), '重看测试 第2卷', '',
        '', 1, page, id, {1}, 5)
      ..finished = finished);
    favorites.createFolder('系列');
    favorites.addComic(
        '系列',
        FavoriteItem(
          target: id,
          name: '重看测试 第2卷',
          coverPath: '',
          author: '',
          type: FavoriteType(_sourceKey.hashCode),
          tags: const [],
        ));
    await h.open(tester, _Volume('vol1-$page'), ep: 1, page: 2);
    await h.flingPage(tester, '1', forward: true);
    await h.waitForAsyncIo(tester);
    expect(find.textContaining(finished ? '看过' : '看到第3页'), findsOneWidget);
    await tester.tap(find.text('看下一本'));
    await h.waitForAsyncIo(tester);
    expect(h.logic().data.id, id);
  }

  /// There is no server for the images of the next book.
  Future<void> withoutImages(
      WidgetTester tester, Future<void> Function() run) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.library != 'image resource service') onError?.call(details);
    };
    try {
      await run();
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 10)); // the retries
      }
    } finally {
      FlutterError.onError = onError;
    }
  }

  group('opening the next book without chapters', () {
    testWidgets('baseline: one that is not finished continues', (tester) async {
      await withoutImages(tester, () async {
        await openSecond(tester, 3, false);
        expect(h.logic().index, 3);
        await h.close(tester);
      });
    });

    testWidgets('one that was finished starts at the first page, not the last',
        (tester) async {
      var index = 0;
      await withoutImages(tester, () async {
        await openSecond(tester, 5, true);
        index = h.logic().index;
        await h.close(tester);
      });
      expect(index, 1);
    });
  });

  group('reading a comic to the end', () {
    // JM has no list of chapters for a comic that has only one.
    test('the only chapter of a JM comic is the last one', () {
      final data = JmReadingData('单话', '1', const [], const []);
      expect(data.hasEp, isTrue);
      expect(data.isLastChapter(1), isTrue);
    });

    for (final eps in [
      {'c1': '第1话'},
      <String, String>{},
    ]) {
      testWidgets('counts as read with a list of ${eps.length} chapters',
          (tester) async {
        final data = _SingleChapter('single-${eps.length}', eps);
        HistoryManager().addHistory(
            History.fromModel(model: data.historyModel!, ep: 0, page: 0));
        await h.open(tester, data, ep: 1, page: 1);
        await h.flingPage(tester, '1', forward: true);
        expect(h.logic().hasSeenEnd, isTrue);
        await h.close(tester);
        expect(HistoryManager().findSync(data.id)!.finished, isTrue);
      });
    }
  });

  testWidgets('a download that was deleted while reading is not offered again',
      (tester) async {
    final manager = DownloadManager();
    await tester.runAsync(() async {
      final dir = Directory('${manager.path}/red')..createSync(recursive: true);
      for (final name in ['cover.jpg', '0.png', '1.png']) {
        File('${dir.path}/$name').writeAsBytesSync(kTinyPngBytes);
      }
      final db = sqlite3.open('${manager.path}/download.db');
      db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
        '$_sourceKey-red', '删除测试', '', 1, 'red', 1, //
        jsonEncode({
          'comicSize': 1.0,
          'downloadedEps': [0],
          'chapters': null,
          'id': '$_sourceKey-red',
          'name': '删除测试',
          'subTitle': '',
          'tags': <String>[],
          'sourceKey': _sourceKey,
          'sourceName': 'RedTeam',
          'cover': '',
          'comicId': 'red',
        }),
      ]);
      db.dispose();
      manager.libraryChanged();
    });
    const size = Size(500, 900);
    await tester.binding.setSurfaceSize(size);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (context, child) => OverlayWidget(child!),
      home: const DownloadPage(),
    ));
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('删除测试'));
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('阅读'));
    await h.waitForAsyncIo(tester);
    await h.flingPage(tester, '1', forward: true);
    await h.flingPage(tester, '1', forward: true);
    await h.waitForAsyncIo(tester);
    await tester.tap(find.text('删除下载'));
    await h.settle(tester);
    await tester.tap(find.text('确认'));
    await h.waitForAsyncIo(tester);
    expect(find.text('已删除下载'), findsOneWidget);
    expect(manager.isExists('$_sourceKey-red'), isFalse);

    App.navigatorKey.currentState!.pop();
    await h.waitForAsyncIo(tester);
    expect(StateController.findOrNull<ComicReadingPageLogic>(), isNull);
    final offered = find.text('阅读').evaluate().length;
    final title = find.text('删除测试').evaluate().length;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    expect((title, offered), (0, 0));
  });
}

/// Has two pages and no chapters.
class _Volume extends FakeReadingData {
  _Volume(String id)
      : super(id, [2], chapters: false, comicTitle: '重看测试 第1卷') {
    historyModel = FakeHistoryModel(id, title: comicTitle);
  }

  @override
  String get sourceKey => _sourceKey;

  @override
  String get downloadId => '$_sourceKey-$id';

  @override
  FavoriteType get favoriteType => FavoriteType(_sourceKey.hashCode);
}

class _SingleChapter extends FakeReadingData {
  _SingleChapter(String id, this.eps) : super(id, [2], chapters: true) {
    historyModel = FakeHistoryModel(id, title: comicTitle);
  }

  @override
  final Map<String, String> eps;
}
