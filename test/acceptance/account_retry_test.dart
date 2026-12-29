import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/accounts_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('a thrown login releases the progress indicator', (tester) async {
    var tries = 0;
    ComicSource.sources = [
      ComicSource.named(
          name: 'Test',
          key: 'fake',
          filePath: '${App.dataPath}/fake.js',
          account: AccountConfig((_, __) async {
            if (++tries == 1) throw StateError('offline');
            return const Res.error('retry');
          }, null, null, () {}))
    ];
    addTearDown(() => ComicSource.sources = []);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const AccountsPage()));
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.enterText(find.byType(TextField).last, 'b');
    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('继续'));
    await tester.pump();
    expect(tries, 2);
    await tester.pump(const Duration(seconds: 3));
  });
}
