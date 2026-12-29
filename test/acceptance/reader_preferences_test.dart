import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'reader_test_harness.dart';

void main() {
  final harness = ReaderTestHarness();
  setUpAll(harness.setUpAll);
  tearDownAll(harness.tearDownAll);
  setUp(harness.resetSettings);

  testWidgets('the first-page switch survives a preferences reload',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    appdata.settings[9] = '5';
    await harness.open(tester, harness.createComic([5]));
    showSettings(App.globalContext!);
    await harness.settle(tester);
    await tester.tap(find.descendant(
        of: find.widgetWithText(ListTile, '首页显示单张图片'),
        matching: find.byType(Switch)));
    await harness.settle(tester);
    expect(appdata.implicitData[1], '1');
    App.globalBack();
    await harness.settle(tester);
    await harness.close(tester);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getStringList('implicitData')?[1], '1');
  });
}
