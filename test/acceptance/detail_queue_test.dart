import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/components/select_download_eps.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/pages/htmanga/ht_comic_page.dart';
import 'package:pica_comic/pages/jm/jm_comic_page.dart';

import 'sync_harness.dart';

void main() {
  final manager = DownloadManager();

  setUpAll(() async {
    await initTestApp();
    App.mainNavigatorKey = App.navigatorKey;
  });

  setUp(() async {
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    // Do not start a network transfer.
    manager.isDownloading = true;
  });

  tearDown(() async {
    await manager.idle;
    manager.dispose();
    await deleteLibraries();
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold()));
  }

  Future<void> checkBusy(WidgetTester tester) async {
    await tester.pump();
    expect(find.text('下载中'), findsOneWidget);
    expect(find.text('已加入下载队列'), findsNothing);
    expect(find.byType(SelectDownloadChapter), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  }

  testWidgets('HT remains queued between finishing and recording', (tester) async {
    await open(tester);
    const page = HtComicPage('123');
    const comic = HtComicInfo('123', '', 'test', 'cat', 1, {}, '', 'u', '', 0, []);
    final logic = StateController.put(ComicPageLogic<HtComicInfo>()..data = comic,
        tag: page.tag);
    addTearDown(logic.dispose);
    await tester.runAsync(() async {
      manager.addHtDownload(comic);
      final task = manager.downloading.single;
      task.directory = 'test';
      task.onFinish!();
      expect(manager.downloading, isEmpty);
      expect(manager.isQueued(page.downloadedId), isTrue);
      page.download();
      manager.pause();
      await manager.idle;
    });
    await checkBusy(tester);
  });

  testWidgets('JM looks up the prefixed queue id', (tester) async {
    await open(tester);
    final comic = JmComicInfo('title', '123', [], '', 0, 0, {1: '321'},
        [], [], [], [], false, false, 0, ['one']);
    await tester.runAsync(() async {
      manager.addJmDownload(comic, [0]);
      downloadComic(comic, App.globalContext!);
      manager.pause();
      await manager.idle;
    });
    await checkBusy(tester);
  });

  testWidgets('Hitomi looks up the prefixed queue id', (tester) async {
    await open(tester);
    const page = HitomiComicPage.fromLink('test-123.html', cover: 'fake');
    final comic = HitomiComic(
        '123', 'title', [], 'fake', null, 'cn', null, null, [], '', [], [], '');
    final logic = StateController.put(ComicPageLogic<HitomiComic>()..data = comic,
        tag: page.tag);
    addTearDown(logic.dispose);
    await tester.runAsync(() async {
      manager.addHitomiDownload(comic, 'fake', page.link);
      page.download();
      manager.pause();
      await manager.idle;
    });
    await checkBusy(tester);
  });
}
