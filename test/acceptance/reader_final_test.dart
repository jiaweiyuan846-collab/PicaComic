import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

HitomiComic _syntheticHitomiComic(String id) => HitomiComic(
      id,
      'Synthetic Hitomi $id',
      [],
      'fake',
      null,
      'cn',
      null,
      null,
      [],
      '',
      List.generate(
        7,
        (i) => HitomiFile('p$i', 'fake$i', false, false, 14, 10, id),
      ),
      [],
      '',
    );

/// Uses the real [ReadingData.createImageProvider] and [ReadingData.loadImage]
/// for the inspected page (chapter 2 page 14), while keeping other pages
/// deterministic with [FakeImage].
class _OfflineRealProvider extends PicacgReadingData {
  _OfflineRealProvider(String id) : super('Offline Test', id, ['第1话', '第2话']);

  final requests = <String>[];
  final sources = <String>[];

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async {
    final count = ep == 1 ? 3 : 18;
    return Res(List.generate(count, (i) => '$id/$ep/${i + 1}'));
  }

  @override
  ImageProvider createImageProvider(int ep, int page, String url) {
    if (ep != 2 || page != 13) {
      return FakeImage('$id/$ep/${page + 1}');
    }
    final provider = super.createImageProvider(ep, page, url);
    sources.add(provider.runtimeType.toString());
    return provider;
  }

  @override
  Stream<DownloadProgress> loadImageNetwork(int ep, int page, String url) async* {
    requests.add(url);
    throw 'offline-test';
  }
}

void _writeDownloadedComic(
  String id, {
  required List<int> lengths,
  required List<int> downloadedEps,
}) {
  final dm = DownloadManager();
  final dirName = id;
  final baseDir = Directory('${dm.path}/$dirName')..createSync(recursive: true);
  for (final epZero in downloadedEps) {
    final epNum = epZero + 1;
    final epDir = Directory('${baseDir.path}/$epNum')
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
      dirName,
      1.0,
      jsonEncode(comicJson),
    ]);
  } finally {
    db.dispose();
  }
  dm.libraryChanged();
}

Future<void> _pumpLocalDecode(WidgetTester tester, ReaderTestHarness h) async {
  // Let the target page mount its PhotoView/ComicImage and start FileImageProvider first.
  await h.settle(tester, steps: 2);
  await h.waitUntil(
    tester,
    () =>
        find.byType(CircularProgressIndicator).evaluate().isEmpty &&
        h.logic().shownImages.any((e) => e.$1.order == 2 && e.$2 == 13),
  );
  await h.settle(tester, steps: 2);
}

void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // 1. Hitomi first thumbnail tap must not write target page before image shows
  // =========================================================================
  group('Hitomi first thumbnail tap does not record unseen page', () {
    testWidgets(
        'rule1: HitomiComicPage.onThumbnailTapped creates empty 0/0 history before reader builds',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const Scaffold(),
        ),
      );
      const page = HitomiComicPage.fromLink('synthetic-hitomi_thumb_first_1');
      final comic = _syntheticHitomiComic('hitomi_thumb_first_1');
      StateController.put(ComicPageLogic<HitomiComic>()..data = comic,
          tag: page.tag);
      addTearDown(
          () => StateController.remove<ComicPageLogic<HitomiComic>>(page.tag));
      expect(HistoryManager().findSync(comic.target), isNull);

      page.onThumbnailTapped(4);
      await tester.idle();

      expect(find.byType(ComicReadingPage), findsNothing);
      expect(App.navigatorKey.currentState!.canPop(), isTrue);

      final snap = h.readDb(comic.target);
      expect(snap, isNotNull);
      expect(
        (snap!.ep, snap.page),
        (0, 0),
        reason:
            'Hitomi thumbnail tap must not persist target page 5 before the image is shown',
      );
      expect(snap.readEpisode, isEmpty);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
        'baseline: no-chapter thumbnail jump keeps 0/0 if target fails, saves page 5 once shown',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([7], chapters: false, initialEp: 0, initialPage: 0);

      // Target page 5 fails/held -> leaving keeps empty 0/0 history
      FakeImage.hold('${d.id}/1/5');
      await h.open(tester, d, ep: 1, page: 5);
      await h.close(tester);
      h.expectDb(d, ep: 0, page: 0, maxPage: null, readEpisode: const {});

      // Reopen at page 5 with image available -> saves (1, 5)
      FakeImage.releaseAll();
      await h.open(tester, d, ep: 1, page: 5);
      await h.close(tester);
      h.expectDb(d, ep: 1, page: 5, maxPage: 7, readEpisode: {1});
    });
  });

  // =========================================================================
  // 2. Preloaded next chapter finishing download switches to local files
  // =========================================================================
  group('preloaded chapter switches to local files after download finishes', () {
    for (final autoNext in [false, true]) {
      testWidgets(
          'autoNextChapter=$autoNext: chapter 2 finishing download while reading chapter 1 loads far page 14 locally with zero network calls',
          (tester) async {
        appdata.settings[9] = '1';
        appdata.settings[90] = autoNext ? '1' : '0';
        final id = 'finaldl_auto_$autoNext';
        _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0]);
        final d = _OfflineRealProvider(id)
          ..historyModel = FakeHistoryModel(id);
        HistoryManager().addHistory(
          History(
            const HistoryType(99),
            DateTime.now(),
            d.title,
            '',
            '',
            1,
            2,
            d.id,
            {1},
            3,
          ),
        );

        await h.open(tester, d, ep: 1, page: 2);
        await h.settle(tester);
        expect(h.logic().chapters[2] != null, autoNext);
        expect(d.downloadedEps, [0]);

        // Chapter 2 finishes downloading while user is reading chapter 1 page 2
        _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0, 1]);
        await h.settle(tester);

        // Must not disturb current reading position or progress
        expect(h.position(), (1, 2));
        expect(h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)), [(1, 2)]);
        final snap = h.readDb(d.id)!;
        expect((snap.ep, snap.page, snap.maxPage), (1, 2, 3));
        expect(snap.readEpisode, {1});

        // Go to chapter 2 far page 14 offline -> must read local disk image with 0 network calls
        h.logic().jumpToChapter(2);
        await h.settle(tester);
        expect(h.logic().order, 2);
        h.logic().jumpToPage(14);
        await _pumpLocalDecode(tester, h);

        expect(
          d.requests,
          isEmpty,
          reason:
              'chapter 2 finished downloading so page 14 must not hit network (autoNext=$autoNext)',
        );
        expect(d.sources, contains('FileImageProvider'));
        expect(find.textContaining('offline-test'), findsNothing);
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((2, 14)),
        );

        // loadImage (used by save/share/collect) must also read from disk without network
        final url = h.logic().urls[13];
        final progress = await tester.runAsync(() => d.loadImage(2, 13, url).first);
        expect(progress?.finished, isTrue);
        expect(d.requests, isEmpty);

        await h.close(tester);
      });
    }

    for (final mode in ['1', '4']) {
      testWidgets(
          'mode $mode: currently failing page recovers from local file once chapter download finishes',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[90] = '1';
        final id = 'finaldl_recover_$mode';
        _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0]);
        final d = _OfflineRealProvider(id)
          ..historyModel = FakeHistoryModel(id);
        HistoryManager().addHistory(
          History(
            const HistoryType(99),
            DateTime.now(),
            d.title,
            '',
            '',
            1,
            2,
            d.id,
            {1},
            3,
          ),
        );

        await h.open(tester, d, ep: 1, page: 2);
        await h.settle(tester);
        expect(h.logic().chapters[2], isNotNull);

        // Jump to chapter 2 page 14 while offline and before chapter 2 is downloaded -> fails
        h.logic().jumpToChapter(2);
        await h.settle(tester);
        h.logic().jumpToPage(14);
        // BaseImageProvider retries after 2s + 4s + 8s before surfacing the error
        for (int i = 0; i < 4; i++) {
          await tester.pump(const Duration(seconds: 5));
        }
        await h.settle(tester);

        expect(d.requests, isNotEmpty);
        expect(find.textContaining('offline-test'), findsOneWidget);
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          isNot(contains((2, 14))),
        );

        // Chapter 2 finishes downloading while user is looking at the failed page
        d.requests.clear();
        d.sources.clear();
        _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0, 1]);
        await _pumpLocalDecode(tester, h);

        expect(
          d.requests,
          isEmpty,
          reason: 'recovery after download must use local file, not network',
        );
        expect(d.sources, contains('FileImageProvider'));
        expect(find.textContaining('offline-test'), findsNothing);
        expect(
          h.logic().shownImages.map((e) => (e.$1.order, e.$2 + 1)),
          contains((2, 14)),
        );

        await h.close(tester, allowImageError: true);
      });
    }

    testWidgets(
        'closing reader removes DownloadManager listener so later library updates do not touch closed data',
        (tester) async {
      appdata.settings[9] = '1';
      appdata.settings[90] = '1';
      const id = 'finaldl_dispose_1';
      _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0]);
      final d = _OfflineRealProvider(id)..historyModel = FakeHistoryModel(id);
      HistoryManager().addHistory(
        History(
          const HistoryType(99),
          DateTime.now(),
          d.title,
          '',
          '',
          1,
          2,
          d.id,
          {1},
          3,
        ),
      );

      await h.open(tester, d, ep: 1, page: 2);
      await h.settle(tester);
      expect(d.downloadedEps, [0]);
      await h.close(tester);

      // Update download DB after reader closed: must not throw or mutate closed ReadingData
      _writeDownloadedComic(id, lengths: [3, 18], downloadedEps: [0, 1]);
      await tester.pump();
      expect(d.downloadedEps, [0]);
    });
  });
}
