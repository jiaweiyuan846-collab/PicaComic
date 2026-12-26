import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

/// Acceptance tests for:
/// 1) Collect / Save / Share targeting the exact on-screen image
/// 2) Merged series (SeriesReadingData) across failure & boundary modes
/// 3) No-chapter comics across all 6 modes
void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  // =========================================================================
  // 1. Collect / Save / Share exact on-screen image
  // =========================================================================
  group('collect, save, and share target on-screen image', () {
    for (final mode in ['1', '2', '3', '4']) {
      testWidgets('favorite collects exact on-screen page in mode $mode',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4, 4]);
        await h.open(tester, d, ep: 2, page: 3);
        expect(h.position(), (2, 3));

        final offered = await h.offeredImages(tester);
        expect(offered, contains((2, 3)));

        await h.openToolbar(tester);
        await tester.tap(find.byIcon(Icons.favorite_outline));
        await h.settle(tester);

        // If continuous mode shows 2 pages, choose page 3 explicitly
        final dialog = find.byType(SimpleDialog);
        if (dialog.evaluate().isNotEmpty) {
          await tester.tap(
            find.descendant(of: dialog, matching: find.text('3')).first,
          );
        }
        await h.waitUntil(
          tester,
          () => ImageFavoriteManager.getAll().any((e) => e.id == 'fake-${d.id}'),
        );

        final favs = ImageFavoriteManager.getAll()
            .where((e) => e.id == 'fake-${d.id}')
            .toList();
        expect(favs, hasLength(1));
        expect((favs.single.ep, favs.single.page), (2, 3));
        expect(favs.single.otherInfo['url'], '${d.id}/2/3');
        final persisted =
            File('${App.dataPath}/images/${favs.single.imagePath}');
        expect(persisted.existsSync(), isTrue);
        expect(persisted.readAsBytesSync(), isNotEmpty);
        await h.close(tester);
      });
    }

    testWidgets('save and share load the exact on-screen image file',
        (tester) async {
      appdata.settings[9] = '1';
      final d = h.createComic([3, 3]);
      await h.open(tester, d, ep: 2, page: 2);
      await h.openToolbar(tester);

      // Tap save -> must request loadImageNetwork for exact (2, 2)
      await tester.tap(find.byIcon(Icons.save_alt));
      await h.waitUntil(
        tester,
        () => d.loadedImageFiles.contains('${d.id}/2/2'),
      );
      await h.settle(tester);
      expect(d.loadedImageFiles, contains('${d.id}/2/2'));

      // Tap share -> must request loadImageNetwork for exact (2, 2)
      d.loadedImageFiles.clear();
      await tester.tap(find.byIcon(Icons.share));
      await h.waitUntil(
        tester,
        () => d.loadedImageFiles.contains('${d.id}/2/2'),
      );
      await h.settle(tester);
      expect(d.loadedImageFiles, contains('${d.id}/2/2'));
      await h.close(tester);
    });

    testWidgets(
        'rule1: selectImage must not offer a broken/unloaded image on screen',
        (tester) async {
      appdata.settings[9] = '4';
      final d = h.createComic([3, 3]);
      FakeImage.broken.add('${d.id}/2/1');
      await h.open(tester, d, ep: 1, page: 2);
      tester.takeException();

      h.logic().jumpToChapter(2);
      await h.settle(tester);
      tester.takeException();
      expect(find.text('broken image'), findsOneWidget);

      // The only page on screen failed to load -> should not be offered as valid on-screen image
      final offered = await h.offeredImages(tester);
      expect(
        offered,
        isNot(contains((2, 1))),
        reason: 'a failed image on screen should not be offered for collect/save/share',
      );
      await h.close(tester, allowImageError: true);
    });
  });

  // =========================================================================
  // 2. Merged series (SeriesReadingData) failure & boundary checks
  // =========================================================================
  group('merged series edge cases', () {
    SeriesReadingData makeSeries(List<FakeReadingData> books) =>
        SeriesReadingData(
          'merged-series',
          [
            for (final (i, book) in books.indexed)
              for (int ep = 1; ep <= book.lengths.length; ep++)
                SeriesChapter(book, ep, 'Book${i + 1}-E$ep'),
          ],
        );

    SeriesReadingData reopenSeries(List<FakeReadingData> books) =>
        makeSeries([for (final b in books) h.reopenData(b)]);

    for (final mode in ['1', '4']) {
      testWidgets(
          'next book URL failure keeps previous book DB and series resume intact (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final a = h.createComic([3]);
        final b = h.createComic([3]);
        final c = h.createComic([3]);
        b.broken.add(1);

        await h.open(tester, makeSeries([a, b, c]), ep: 1, page: 3);
        h.expectDb(a, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
        h.expectDb(b, ep: 0, page: 0, maxPage: null, readEpisode: const {});

        if (mode == '4') {
          for (int i = 0; i < 6; i++) {
            await h.scroll(tester, 300);
          }
          await h.settle(tester);
        } else {
          await h.flingPage(tester, mode, forward: true);
        }
        expect(find.text('重试'), findsOneWidget);
        expect(b.requests, [1]);
        h.expectDb(a, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
        h.expectDb(b, ep: 0, page: 0, maxPage: null, readEpisode: const {});
        expect(reopenSeries([a, b, c]).resume, (1, 3));

        // Recover book B and retry -> now enters book B and updates resume
        b.broken.clear();
        await tester.tap(find.text('重试'));
        await h.settle(tester);
        if (mode == '4') {
          await h.scrollUntil(tester, () => h.logic().order == 2);
        }
        expect(h.logic().order, 2);
        await h.close(tester);
        h.expectDb(b, ep: 1, page: 1, maxPage: 3, readEpisode: {1});
        expect(reopenSeries([a, b, c]).resume, (2, 1));
      });

      testWidgets(
          'next book broken image keeps previous book DB and does not mark next book read (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final a = h.createComic([3]);
        final b = h.createComic([4]);
        for (int p = 1; p <= 4; p++) {
          FakeImage.broken.add('${b.id}/1/$p');
        }

        await h.open(tester, makeSeries([a, b]), ep: 1, page: 3);
        tester.takeException();
        if (mode == '4') {
          for (int i = 0; i < 8; i++) {
            await h.scroll(tester, 300);
          }
          await h.settle(tester);
        } else {
          await h.flingPage(tester, mode, forward: true);
        }
        tester.takeException();
        expect(h.logic().order, 2);
        h.expectDb(a, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
        h.expectDb(b, ep: 0, page: 0, maxPage: null, readEpisode: const {});
        await h.close(tester, allowImageError: true);
        h.expectDb(a, ep: 1, page: 3, maxPage: 3, readEpisode: {1});
        h.expectDb(b, ep: 0, page: 0, maxPage: null, readEpisode: const {});
        expect(reopenSeries([a, b]).resume, (1, 3));
      });
    }

    testWidgets(
        'series with multi-chapter books resolves DB, resume, and image favorite to exact book',
        (tester) async {
      appdata.settings[9] = '4';
      final a = h.createComic([2, 2], title: 'BookA');
      final b = h.createComic([3], title: 'BookB');
      await h.open(tester, makeSeries([a, b]), ep: 2, page: 1);
      // Series order 2 = BookA ep 2
      h.expectDb(a, ep: 2, page: 1, maxPage: 2, readEpisode: {2});

      // Scroll into series order 3 = BookB ep 1
      await h.scrollUntil(tester, () => h.logic().order == 3);
      await h.settle(tester);
      h.expectDb(b, ep: 1, page: 1, maxPage: 3, readEpisode: {1});

      // Favorite image on BookB -> must record under fake-${b.id}, ep=1
      await h.openToolbar(tester);
      await tester.tap(find.byIcon(Icons.favorite_outline));
      await h.settle(tester);
      final dialog = find.byType(SimpleDialog);
      if (dialog.evaluate().isNotEmpty) {
        final targetChoice = find.descendant(of: dialog, matching: find.text('Book2-E1'));
        if (targetChoice.evaluate().isNotEmpty) {
          await tester.tap(targetChoice.first);
        } else {
          await tester.tap(
            find.descendant(of: dialog, matching: find.text('1')).first,
          );
        }
      }
      await h.waitUntil(
        tester,
        () => ImageFavoriteManager.getAll().any((e) => e.id == 'fake-${b.id}'),
      );
      final bFavs = ImageFavoriteManager.getAll()
          .where((e) => e.id == 'fake-${b.id}')
          .toList();
      expect(bFavs, hasLength(1));
      expect((bFavs.single.ep, bFavs.single.page), (1, 1));
      expect(bFavs.single.otherInfo['url'], '${b.id}/1/1');

      await h.close(tester);
      expect(reopenSeries([a, b]).resume, (3, 1));
    });

    testWidgets(
        'rule1: brand-new series with held first book image must not mark book A read',
        (tester) async {
      appdata.settings[9] = '4';
      final a = h.createComic([3]);
      final b = h.createComic([3]);
      FakeImage.hold('${a.id}/1/');
      await h.open(tester, makeSeries([a, b]), ep: 1, page: 1);
      await h.close(tester);
      h.expectDb(
        a,
        ep: 0,
        page: 0,
        maxPage: null,
        readEpisode: const {},
        reason: 'brand-new series exiting before first image loads must not mark book A read',
      );
      h.expectDb(b, ep: 0, page: 0, maxPage: null, readEpisode: const {});
    });
  });

  // =========================================================================
  // 3. No-chapter comic (hasEp == false) across all 6 modes
  // =========================================================================
  group('no-chapter comics', () {
    for (final mode in ['1', '2', '3', '4', '5', '6']) {
      testWidgets(
          'no-chapter comic saves seen page, ignores held page, and never requests ep 2 (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        final d = h.createComic([4], chapters: false);
        FakeImage.hold('${d.id}/1/4');
        await h.open(tester, d, ep: 1, page: 2);
        final expectedPage = mode == '5' || mode == '6' ? 1 : 2;
        if (expectedPage == 1) {
          h.expectDb(d, ep: 0, page: 0, maxPage: 4, readEpisode: {1});
        } else {
          h.expectDb(d, ep: 1, page: 2, maxPage: 4, readEpisode: {1});
        }

        // Jump to held page 4 -> DB must NOT record unseen page 4
        h.logic().jumpToPage(4);
        await h.settle(tester);
        expect(d.requests, [1]);
        final snapBeforeRelease = h.readDb(d.id)!;
        expect(snapBeforeRelease.page, isNot(4));

        // Release image -> scroll to end in continuous mode so grown page 4 reaches bottom
        FakeImage.releaseAll();
        await h.settle(tester);
        if (mode == '4') {
          for (int i = 0; i < 4; i++) {
            await h.scroll(tester, 400);
          }
          await h.settle(tester);
        }
        await h.close(tester);
        expect(d.requests, [1]);
        h.expectDb(
          d,
          ep: 1,
          page: mode == '5' || mode == '6' ? 3 : 4,
          maxPage: 4,
          readEpisode: {1},
        );
      });
    }
  });
}
