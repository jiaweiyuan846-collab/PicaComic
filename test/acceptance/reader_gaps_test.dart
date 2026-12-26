import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'reader_test_harness.dart';

void main() {
  final h = ReaderTestHarness();

  setUpAll(h.setUpAll);
  setUp(h.resetSettings);
  tearDownAll(h.tearDownAll);

  group('continuous mode bottom detection requires settled layout', () {
    testWidgets(
        'rule1: reaching bottom while an earlier visible page is still loading must not mark comic finished',
        (tester) async {
      appdata.settings[9] = '4';
      appdata.settings[90] = '1';
      final data = h.createComic(
        [3, 3],
        initialEp: 2,
        initialPage: 1,
        initialMaxPage: 3,
        initialRead: {1, 2},
      );

      // Hold ep 2 page 2 while page 1 and page 3 load immediately.
      FakeImage.hold('${data.id}/2/2');
      await h.open(tester, data, ep: 2, page: 1);

      final logic = StateController.find<ComicReadingPageLogic>();
      expect(logic.order, 2);
      expect(logic.index, 1);

      // Scroll to the bottom so held page 2 and loaded page 3 are both visible.
      final maxExtent = logic.scrollController.position.maxScrollExtent;
      logic.onScroll(byUser: true);
      logic.scrollController.jumpTo(maxExtent);
      await h.settle(tester);

      // Page 2 has not finished loading yet, so layout is unsettled; the comic
      // must NOT be prematurely marked finished (ep=0, page=0).
      await h.close(tester);
      h.expectDb(
        data,
        ep: 2,
        page: 1,
        maxPage: 3,
        readEpisode: {1, 2},
        reason:
            'unsettled placeholder above last page must not trigger finished state',
      );
      FakeImage.releaseAll();
    });

    testWidgets(
        'baseline: once held earlier page loads at bottom, comic finishes normally',
        (tester) async {
      appdata.settings[9] = '4';
      appdata.settings[90] = '1';
      final data = h.createComic(
        [3, 3],
        initialEp: 2,
        initialPage: 1,
        initialMaxPage: 3,
        initialRead: {1, 2},
      );

      FakeImage.hold('${data.id}/2/2');
      await h.open(tester, data, ep: 2, page: 1);

      final logic = StateController.find<ComicReadingPageLogic>();
      logic.onScroll(byUser: true);
      logic.scrollController
          .jumpTo(logic.scrollController.position.maxScrollExtent);
      await h.settle(tester);

      // Release page 2, then ensure we are at the bottom after layout settles.
      FakeImage.releasePrefix('${data.id}/2/2');
      await h.settle(tester);
      logic.scrollController
          .jumpTo(logic.scrollController.position.maxScrollExtent);
      await h.settle(tester);

      await h.close(tester);
      h.expectDb(
        data,
        ep: 0,
        page: 0,
        maxPage: 3,
        readEpisode: {1, 2},
        reason: 'settled bottom of last chapter should mark comic finished',
      );
    });
  });

  group('out-of-range initialPage clamping on chapter load', () {
    for (final mode in ['1', '5']) {
      testWidgets(
          'opening with saved page beyond chapter length clamps cleanly (mode $mode)',
          (tester) async {
        appdata.settings[9] = mode;
        appdata.settings[90] = '1';
        final data = h.createComic(
          [3, 3],
          initialEp: 2,
          initialPage: 10,
          initialMaxPage: 10,
          initialRead: {1, 2},
        );

        await h.open(tester, data, ep: 2, page: 10);
        final logic = StateController.find<ComicReadingPageLogic>();

        // Index must be clamped within [1, length] and page 3 must be shown.
        expect(logic.index, inInclusiveRange(1, 3));
        expect(h.galleryImage(data, 2, 3), findsOneWidget);

        // Opening the toolbar renders CustomSlider using logic.index; it must
        // not assert value <= max.
        logic.tools = true;
        logic.update(['ToolBar']);
        await h.settle(tester);
        expect(tester.takeException(), isNull);

        await h.close(tester);
        h.expectDb(
          data,
          ep: 0,
          page: 0,
          maxPage: 3,
          readEpisode: {1, 2},
          reason:
              'clamping out-of-range page in mode $mode should display and finish last page cleanly',
        );
      });
    }
  });
}
