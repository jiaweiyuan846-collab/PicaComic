import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';

import 'delayed_client.dart';
import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
    appdata.settings[82] = '000000';
    appdata.settings[58] = '0';
  });

  testWidgets('cancelling an in-flight update keeps the original source',
      (tester) async {
    final original = ComicSource.named(
        name: 'Example',
        key: 'fake',
        filePath: '${App.dataPath}/example.js',
        url: 'https://example.invalid/source.js');
    ComicSource.sources = [original];
    addTearDown(() => ComicSource.sources = []);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(0.8)),
            child: OverlayWidget(child!)),
        home: const Scaffold(
            body: SingleChildScrollView(child: ComicSourceSettings()))));
    final client = DelayedClient();
    final update = tester.widget<IconButton>(find.widgetWithIcon(
        IconButton, Icons.update));
    HttpOverrides.runZoned(update.onPressed!, createHttpClient: (_) => client);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(client.started, isTrue);
    expect(ComicSource.find('fake'), same(original));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ComicSource.find('fake'), same(original));
    client.respond(403);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(ComicSource.find('fake'), same(original));
    expect(tester.takeException(), isNull);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('更新失败'), findsNothing);
  });
}
