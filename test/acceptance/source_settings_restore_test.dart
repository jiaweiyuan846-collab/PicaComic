import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/ehentai/eh_login_page.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';

import '../fake_webdav.dart';

void main() {
  late Directory root;

  setUpAll(() async {
    root = await initTestApp();
    appdata.settings[82] = '000000';
  });

  tearDown(() => ComicSource.sources = []);
  tearDownAll(() => root.deleteSync(recursive: true));

  Future<void> open(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> checkRetry(WidgetTester tester) async {
    await tester.pumpAndSettle();
    expect(find.text('数据刚恢复，请重试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  }

  testWidgets('old source deletion confirmation cannot delete a new script',
      (tester) async {
    final script = File('${App.dataPath}/sample.js');
    ComicSource source(String name) =>
        ComicSource.named(key: 'sample', name: name, filePath: script.path);
    ComicSource.sources = [source('old')];
    await open(tester, const ComicSourceSettings());
    tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.delete))
        .onPressed!();
    await tester.pumpAndSettle();
    await SessionGate.runRestore(() async {
      script.writeAsStringSync('new');
      ComicSource.sources = [source('new')];
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await checkRetry(tester);
    expect(script.readAsStringSync(), 'new');
    expect(find.text('new'), findsOneWidget);
  });

  testWidgets('HT domain dialog cannot overwrite a restored setting',
      (tester) async {
    await open(tester, const HtSettings(false));
    await tester.tap(find.byIcon(Icons.edit));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'old.invalid');
    await SessionGate.runRestore(() async {
      appdata.settings[31] = 'https://new.invalid';
    });
    await tester.tap(find.text('完成'));
    await checkRetry(tester);
    expect(appdata.settings[31], 'https://new.invalid');
  });

  testWidgets('EH login validates its original session before accepting input',
      (tester) async {
    await open(tester, const SizedBox.shrink());
    App.globalTo(() => const EhLoginPage());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'old');
    await SessionGate.runRestore(() async {});
    final login = find.widgetWithText(FilledButton, '登录');
    await tester.ensureVisible(login);
    await tester.tap(login);
    await checkRetry(tester);
    expect(find.byType(EhLoginPage), findsNothing);
  });
}
