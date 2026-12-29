import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/components/select_download_eps.dart';

import 'sync_harness.dart';

void main() {
  setUpAll(() async {
    await initTestApp();
  });

  testWidgets('an empty selection never creates a download task', (tester) async {
    final tasks = <List<int>>[];
    Future<void> open(List<int> existing) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SelectDownloadChapter(
                  const ['one', 'two'], tasks.add, existing))));
    }

    await open([0, 1]);
    await tester.tap(find.text('下载全部'));
    await tester.tap(find.text('下载选择'));
    expect(tasks, isEmpty);
    await open([1]);
    await tester.tap(find.text('下载选择'));
    expect(tasks, isEmpty);
    await tester.tap(find.text('one'));
    await tester.pump();
    await tester.tap(find.text('下载选择'));
    expect(tasks.single, [0]);
  });
}
