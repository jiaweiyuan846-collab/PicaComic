import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/pages/download_page.dart';

import 'sync_harness.dart';

class _MissingComic extends Fake implements DownloadedItem {
  @override
  String get id => 'not-in-library';

  @override
  String get name => 'Missing';
}

void main() {
  final manager = DownloadManager();
  setUpAll(() async {
    await initTestApp();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    File('${App.dataPath}/font.ttf').writeAsBytesSync([0]);
  });
  tearDownAll(() async {
    await manager.idle;
    manager.dispose();
    await deleteLibraries();
  });

  testWidgets('a missing PDF source closes the progress dialog',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(body: Text('library'))));
    final logic = DownloadPageLogic();
    addTearDown(logic.dispose);
    await tester.runAsync(() async {
      const DownloadPage().exportAsPdf(_MissingComic(), logic);
      if (!App.isWindows) await File('${App.dataPath}/font.ttf').exists();
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('library'), findsOneWidget);
    expect(find.textContaining('导出失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });
}
