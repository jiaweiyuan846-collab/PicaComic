import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_loader/base_image_provider.dart';
import 'package:pica_comic/foundation/image_loader/stream_image_provider.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

class _OnlineFallbackProvider extends PicacgReadingData {
  _OnlineFallbackProvider(String id)
      : super('Local-to-Online Test', id, ['第1话', '第2话']);

  final epRequests = <int>[];
  final imageRequests = <String>[];

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async {
    epRequests.add(ep);
    final count = ep == 1 ? 3 : 18;
    return Res(List.generate(count, (i) => 'https://online.test/$id/$ep/$i.png'));
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) async* {
    imageRequests.add(url);
    if (url.isEmpty) {
      throw 'empty-url';
    }
    final file = File('${App.dataPath}/online_mock/$id/$ep/$page.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync(kTinyPngBytes);
    yield DownloadProgress(1, 1, url, file.path, kTinyPngBytes);
  }
}

void _writeDownloadedPicacgComic(
  String id, {
  required List<int> lengths,
  required List<int> downloadedEps,
}) {
  final dm = DownloadManager();
  final baseDir = Directory('${dm.path}/$id')..createSync(recursive: true);
  for (final epZero in downloadedEps) {
    final epDir = Directory('${baseDir.path}/${epZero + 1}')
      ..createSync(recursive: true);
    for (int p = 0; p < lengths[epZero]; p++) {
      File('${epDir.path}/$p.png').writeAsBytesSync(kTinyPngBytes);
    }
  }
  final comicJson = {
    'comicItem': {
      'creator': {
        'id': 'c1',
        'title': 't',
        'email': 'e',
        'name': 'n',
        'level': 1,
        'exp': 0,
        'avatarUrl': '',
        'frameUrl': null,
        'isPunched': false,
        'slogan': null,
      },
      'id': id,
      'title': 'Downloaded $id',
      'description': '',
      'thumbUrl': '',
      'author': 'author',
      'chineseTeam': '',
      'categories': <String>[],
      'tags': <String>[],
      'likes': 0,
      'comments': 0,
      'isLiked': false,
      'isFavourite': false,
      'epsCount': lengths.length,
      'time': '2026-01-01',
      'pagesCount': lengths.fold<int>(0, (a, b) => a + b),
    },
    'chapters': [for (int i = 1; i <= lengths.length; i++) '第$i话'],
    'size': 1.0,
    'downloadedChapters': downloadedEps,
  };
  final db = sqlite3.open('${dm.path}/download.db');
  try {
    db.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      id,
      'Downloaded $id',
      'author',
      DateTime.now().millisecondsSinceEpoch,
      id,
      1.0,
      jsonEncode(comicJson),
    ]);
  } finally {
    db.dispose();
  }
  dm.libraryChanged();
}

class _CustomCollisionData extends CustomReadingData {
  _CustomCollisionData(String id, Map<String, String> eps)
      : super(id, 'Collision Comic', null, eps, 'demo');

  @override
  bool get downloaded => false;

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async {
    return Res(List.generate(11, (i) => '$i.png'));
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(
      int ep, int page, String url) async* {
    final tag = utf8.encode('ep=$ep|page=$page|url=$url');
    final bytes = Uint8List.fromList([...kTinyPngBytes, ...tag]);
    final file = File('${App.dataPath}/custom_collision/$id/$ep/$page.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    yield DownloadProgress(bytes.length, bytes.length, url, file.path, bytes);
  }
}

class _SameBasenameFavData extends FakeReadingData {
  _SameBasenameFavData(
    super.id,
    super.lengths, {
    required this.sameBasename,
  });

  final bool sameBasename;

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) {
    final bytes = Uint8List.fromList([
      ...kTinyPngBytes,
      ...utf8.encode('|ep=$ep|page=$page'),
    ]);
    final name = sameBasename ? 'image.png' : '$page.png';
    final file = File('${App.dataPath}/fav_src/$id/$ep/p$page/$name')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    return Stream.value(DownloadProgress(bytes.length, bytes.length, url, file.path, bytes));
  }
}

void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // Category 2-A: Stale ReadingData._history + UPDATE-only saveReadHistory
  // =========================================================================
  group('Category 2-A: mid-read history deletion must not drop new progress', () {
    testWidgets(
      'baseline: normal reading without mid-read history deletion saves ch2 p2',
      (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = '1';
        final d = h.createComic([3, 3], initialEp: 1, initialPage: 1);
        d.historyModel = FakeHistoryModel(d.id, title: d.title);

        await h.open(tester, d, ep: 1, page: 1);
        await h.settle(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1});

        h.logic().jumpToChapter(2);
        await h.settle(tester);
        h.logic().jumpToPage(2);
        await h.settle(tester);
        await h.close(tester);

        h.expectDb(d, ep: 2, page: 2, maxPage: 3, readEpisode: {1, 2});
      },
    );

    testWidgets(
      'must-fix: history deleted mid-read must still persist newly shown ch2 p2 on exit',
      (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = '1';
        final d = h.createComic([3, 3], initialEp: 1, initialPage: 1);
        d.historyModel = FakeHistoryModel(d.id, title: d.title);

        await h.open(tester, d, ep: 1, page: 1);
        await h.settle(tester);
        h.expectDb(d, ep: 0, page: 0, maxPage: 3, readEpisode: {1});

        // History is cleared/removed while the reader stays open.
        HistoryManager().remove(d.id);
        expect(h.readDb(d.id), isNull);

        // User continues reading chapter 2 page 2 (image truly shown) and exits.
        h.logic().jumpToChapter(2);
        await h.settle(tester);
        h.logic().jumpToPage(2);
        await h.settle(tester);
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((2, 2)),
        );
        await h.close(tester);

        final snap = h.readDb(d.id);
        expect(
          snap,
          isNotNull,
          reason:
              'Newly shown progress after mid-read history deletion must not be silently dropped by UPDATE 0 rows',
        );
        expect((snap!.ep, snap.page, snap.maxPage), (2, 2, 3));
        expect(snap.readEpisode, contains(2));
      },
    );
  });

  // =========================================================================
  // Category 2-B: Preloaded local chapter deleted mid-read fails even online
  // =========================================================================
  group('Category 2-B: preloaded local chapter deleted mid-read falls back online', () {
    Future<void> runLocalDeleteScenario(
      WidgetTester tester, {
      required bool autoNext,
      required String id,
    }) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = autoNext ? '1' : '0';
      _writeDownloadedPicacgComic(id, lengths: [3, 18], downloadedEps: [0, 1]);
      final d = _OnlineFallbackProvider(id)..historyModel = FakeHistoryModel(id);

      await h.open(tester, d, ep: 1, page: 1);
      await h.settle(tester, steps: 3);
      expect(h.logic().chapters[2] != null, autoNext);

      // Delete downloaded chapter 2 while user stays in chapter 1.
      final comic = await tester.runAsync(
        () => DownloadManager().getComicOrNull(id),
      );
      expect(comic, isNotNull);
      final err = await tester.runAsync(
        () => DownloadManager().deleteEpisode(comic!, 1),
      );
      expect(err, isNull);
      DownloadManager().libraryChanged();

      // Switch to chapter 2 far page 14 with online network available.
      h.logic().jumpToChapter(2);
      await h.settle(tester, steps: 3);
      h.logic().jumpToPage(14);
      await h.settle(tester, steps: 2);
      await h.waitUntil(
        tester,
        () =>
            find.byType(CircularProgressIndicator).evaluate().isEmpty &&
            (h.logic().shownImages.any((e) => e.$1.order == 2 && e.$2 == 13) ||
                find.text('Retry').evaluate().isNotEmpty),
      );
      await h.settle(tester, steps: 2);

      expect(
        find.text('Retry'),
        findsNothing,
        reason:
            'Deleted local chapter 2 must fall back to online network instead of failing with FileImageProvider',
      );
      expect(
        d.epRequests,
        contains(2),
        reason: 'Chapter 2 URLs must be fetched online after local files are deleted',
      );
      expect(
        h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
        contains((2, 14)),
      );

      // loadImage (used by save/share/favorite) must also succeed online.
      final url = h.logic().urls[13];
      final progress = await tester.runAsync(
        () => d.loadImage(2, 13, url).last,
      );
      expect(progress?.finished, isTrue);
      expect(File(progress!.savePath).existsSync(), isTrue);

      await h.close(tester);
    }

    testWidgets(
      'baseline: non-preloaded local chapter deleted mid-read falls back online',
      (tester) async {
        await runLocalDeleteScenario(
          tester,
          autoNext: false,
          id: 'cat2b_baseline_nonpreloaded',
        );
      },
    );

    testWidgets(
      'must-fix: preloaded local chapter deleted mid-read must fall back online',
      (tester) async {
        await runLocalDeleteScenario(
          tester,
          autoNext: true,
          id: 'cat2b_mustfix_preloaded',
        );
      },
    );
  });

  // =========================================================================
  // Category 3-A: CustomReadingData.buildImageKey collision across chapters
  // =========================================================================
  group('Category 3-A: CustomReadingData.buildImageKey must not collide across chapters', () {
    Map<String, String> elevenChapters() => {
          for (int i = 1; i <= 11; i++) '$i': '第$i话',
        };

    testWidgets(
      'baseline: ch1 p0 and ch2 p0 have distinct keys and load distinct image bytes',
      (tester) async {
        BaseImageProvider.clearCache();
        final data = _CustomCollisionData('book', elevenChapters());
        final key1 = data.buildImageKey(1, 0, '0.png');
        final key2 = data.buildImageKey(2, 0, '0.png');
        expect(key1, isNot(key2));

        final p1 = data.createImageProvider(1, 0, '0.png') as StreamImageProvider;
        final p2 = data.createImageProvider(2, 0, '0.png') as StreamImageProvider;
        expect(p1, isNot(equals(p2)));

        final b1 = await tester.runAsync(() => p1.load(StreamController()));
        final b2 = await tester.runAsync(() => p2.load(StreamController()));
        expect(b1, isNot(equals(b2)));
      },
    );

    testWidgets(
      'must-fix: ch1 url "10.png" and ch11 url "0.png" must not collide on image key',
      (tester) async {
        BaseImageProvider.clearCache();
        final data = _CustomCollisionData('book', elevenChapters());
        final keyCh1P10 = data.buildImageKey(1, 10, '10.png');
        final keyCh11P0 = data.buildImageKey(11, 0, '0.png');
        expect(
          keyCh1P10,
          isNot(keyCh11P0),
          reason:
              'Unseparated concatenation of sourceKey+id+epId+url makes (ep=1, url=10.png) collide with (ep=11, url=0.png)',
        );

        final p1 =
            data.createImageProvider(1, 10, '10.png') as StreamImageProvider;
        final p2 =
            data.createImageProvider(11, 0, '0.png') as StreamImageProvider;
        expect(p1, isNot(equals(p2)));
      },
    );
  });

  // =========================================================================
  // Category 3-B: persistentCurrentImage collides for pages in same chapter
  // =========================================================================
  group('Category 3-B: collecting two pages in same chapter must not collide on persisted file', () {
    Future<void> runCollectTwoPages(
      WidgetTester tester, {
      required String id,
      required bool sameBasename,
    }) async {
      appdata.settings[9] = '1';
      final d = _SameBasenameFavData(id, [2], sameBasename: sameBasename);
      await h.open(tester, d, ep: 1, page: 1);
      await h.settle(tester);

      final favId = '${d.sourceKey}-${d.id}';

      // Collect page 1 via toolbar button.
      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.favorite_outline));
      await h.waitUntil(
        tester,
        () => ImageFavoriteManager.getAll()
            .any((e) => e.id == favId && e.ep == 1 && e.page == 1),
      );
      await h.settle(tester);

      // Wait for the "已添加至图片收藏" toast overlay to dismiss before tapping again.
      await tester.pump(const Duration(seconds: 3));
      await h.settle(tester);

      // Go to page 2 and collect page 2 via toolbar button (toolbar stays open).
      h.logic().jumpToPage(2);
      await h.settle(tester);
      await tester.tap(find.byIcon(Icons.favorite_outline));
      await h.waitUntil(
        tester,
        () => ImageFavoriteManager.getAll()
            .any((e) => e.id == favId && e.ep == 1 && e.page == 2),
      );
      await h.settle(tester);

      await h.close(tester);

      final favs = ImageFavoriteManager.getAll()
          .where((e) => e.id == favId)
          .toList()
        ..sort((a, b) => a.page.compareTo(b.page));
      expect(favs.length, 2);

      final f1 = File('${App.dataPath}/images/${favs[0].imagePath}');
      final f2 = File('${App.dataPath}/images/${favs[1].imagePath}');
      expect(f1.existsSync(), isTrue);
      expect(f2.existsSync(), isTrue);
      expect(
        favs[0].imagePath,
        isNot(favs[1].imagePath),
        reason:
            'Two distinct pages in the same chapter must not persist to the same image filename',
      );
      expect(
        f1.readAsBytesSync(),
        isNot(equals(f2.readAsBytesSync())),
        reason: 'Page 2 favorite must store page 2 bytes, not reuse page 1 file',
      );
    }

    testWidgets(
      'baseline: distinct source filenames in same chapter persist separate image files',
      (tester) async {
        await runCollectTwoPages(
          tester,
          id: 'cat3b_baseline',
          sameBasename: false,
        );
      },
    );

    testWidgets(
      'must-fix: same source basename on two pages of same chapter must not overwrite or reuse page 1 file',
      (tester) async {
        await runCollectTwoPages(
          tester,
          id: 'cat3b_mustfix',
          sameBasename: true,
        );
      },
    );
  });

  // =========================================================================
  // Category 4-A: SeriesReadingData marks partially downloaded last book done
  // =========================================================================
  group('Category 4-A: series must not mark last volume finished when unread chapters remain', () {
    testWidgets(
      'baseline: finishing the true last chapter of the last volume marks it done (0, 0)',
      (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = '1';
        final vol1 = h.createComic([2], initialEp: 0, initialPage: 0);
        vol1.historyModel = FakeHistoryModel(vol1.id, title: 'Vol 1');
        final vol2 = h.createComic([2], initialEp: 0, initialPage: 0);
        vol2.historyModel = FakeHistoryModel(vol2.id, title: 'Vol 2');

        final series = SeriesReadingData('Series Baseline', [
          SeriesChapter(vol1, 1, 'Vol 1'),
          SeriesChapter(vol2, 1, 'Vol 2'),
        ]);

        await h.open(tester, series, ep: 2, page: 2);
        await h.settle(tester);
        await h.close(tester);

        h.expectDb(vol2, ep: 0, page: 0, maxPage: 2, readEpisode: {1});
        final reopened = SeriesReadingData('Series Baseline', [
          SeriesChapter(vol1, 1, 'Vol 1'),
          SeriesChapter(vol2, 1, 'Vol 2'),
        ]);
        expect(reopened.resume, (1, 0));
      },
    );

    testWidgets(
      'must-fix: finishing ch1 of a 3-chapter last volume (only ch1 downloaded) must not mark it finished (0, 0)',
      (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = '1';
        final vol1 = h.createComic([2], initialEp: 0, initialPage: 0);
        vol1.historyModel = FakeHistoryModel(vol1.id, title: 'Vol 1');
        // vol2 has 3 chapters in total, but only chapter 1 is downloaded in this series.
        final vol2 = h.createComic([2, 2, 2], initialEp: 0, initialPage: 0);
        vol2.historyModel = FakeHistoryModel(vol2.id, title: 'Vol 2');

        final series = SeriesReadingData('Series Partial', [
          SeriesChapter(vol1, 1, 'Vol 1'),
          SeriesChapter(vol2, 1, 'Vol 2 · 第1话'),
        ]);

        await h.open(tester, series, ep: 2, page: 2);
        await h.settle(tester);
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((2, 2)),
        );
        await h.close(tester);

        final snap = h.readDb(vol2.id);
        expect(snap, isNotNull);
        expect(
          (snap!.ep, snap.page),
          (1, 2),
          reason:
              'vol2 still has chapters 2 and 3 unread; finishing downloaded ch1 must not reset its history to finished (0, 0)',
        );
        expect(snap.readEpisode, {1});

        // After chapter 2 of vol2 is downloaded later, resuming the series must stay on vol2 instead of resetting to vol1.
        final vol2Later = FakeReadingData(vol2.id, [2, 2, 2])
          ..historyModel = FakeHistoryModel(vol2.id, title: 'Vol 2');
        final vol1Later = FakeReadingData(vol1.id, [2])
          ..historyModel = FakeHistoryModel(vol1.id, title: 'Vol 1');
        final expandedSeries = SeriesReadingData('Series Partial', [
          SeriesChapter(vol1Later, 1, 'Vol 1'),
          SeriesChapter(vol2Later, 1, 'Vol 2 · 第1话'),
          SeriesChapter(vol2Later, 2, 'Vol 2 · 第2话'),
        ]);
        expect(
          expandedSeries.resume,
          (2, 2),
          reason:
              'Resuming series after downloading ch2 must continue from vol2 ch1 p2 instead of jumping back to vol1',
        );
      },
    );
  });
}
