import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  for (final throws in [false, true]) {
    testWidgets('a detail failure finishes without reading a missing id '
        '(throws=$throws)', (tester) async {
      final logic = ComicPageLogic<String>();
      logic.get(() async {
        if (throws) throw StateError('offline');
        return const Res.error('offline');
      }, (_) async => false, () => logic.data!);
      await tester.pump(const Duration(seconds: 1));
      expect(logic.loading, isFalse);
      expect(logic.message, isNotEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a layout rebuild does not start another detail request',
      (tester) async {
    final logic = ComicPageLogic<String>();
    var loads = 0;
    void build() {
      if (logic.loading) {
        logic.get(() async {
          loads++;
          return const Res.error('offline');
        }, (_) async => false, () => 'unused');
      }
    }

    build();
    build();
    await tester.pump(const Duration(seconds: 1));
    expect(loads, 1);
    logic.refresh_();
    build();
    await tester.pump(const Duration(seconds: 1));
    expect(loads, 2);
  });
}
