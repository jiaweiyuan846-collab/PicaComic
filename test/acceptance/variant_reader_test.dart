import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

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
}
