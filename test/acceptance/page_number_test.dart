import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/ehentai/subscription.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  for (final input in ['0', '999999999999999999999999999999999999999']) {
    testWidgets('an unknown page count still rejects $input', (tester) async {
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          builder: (_, child) => OverlayWidget(child!),
          home: const Scaffold()));
      final logic = ComicsPageLogic<int>()..current = 3;
      EhSubscriptionComics().selectPage(logic);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), input);
      await tester.tap(find.text('提交'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(logic.current, 3);
      await tester.pump(const Duration(seconds: 3));
    });
  }
}
