import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/pages/download_page.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('an export exception closes only its blocking dialog',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
    final task = Completer<bool?>();
    const DownloadPage().showExporting(() => task.future);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 500));
    expect(BlockingDialogScope.isOpen, isTrue);
    App.globalTo(() => const Scaffold(body: Text('page')));
    await tester.pumpAndSettle();
    task.completeError(StateError('disk'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(BlockingDialogScope.isOpen, isFalse);
    expect(find.text('page'), findsOneWidget);
    expect(find.textContaining('导出失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });
}
