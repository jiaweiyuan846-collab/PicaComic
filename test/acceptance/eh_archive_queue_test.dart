import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/downloading_page.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';

import '../fake_webdav.dart';

class _Prices extends EhNetwork {
  _Prices(this.lookup) : super.create();

  final Gallery Function(String) lookup;
  Completer<void>? preparing, resume;

  @override
  Future<String> getCookies(bool setNW, [String? url]) async {
    if (url != null && preparing != null && !preparing!.isCompleted) {
      preparing!.complete();
      await resume!.future;
    }
    return super.getCookies(setNW, url);
  }

  @override
  Future<Res<Gallery>> getGalleryInfo(String link, [bool setNW = true]) async =>
      Res(lookup(link.split('/g/').last.split('/').first));

  @override
  Future<Res<ArchiveDownloadInfo>> getArchiveDownloadInfo(String url) async =>
      const Res(ArchiveDownloadInfo('9 MB', '4 MB', '3 GP', '1 GP', null));
}

void main() {
  late Directory root;
  late HttpServer server;
  late HttpOverrides? previous;
  late SingleInstanceCookieJar jar;
  late String origin;
  final manager = DownloadManager();
  final unlocks = <String>[];
  Completer<void>? sent, release;
  int followUps = 0;
  Completer<void>? fetching, respond;

  setUpAll(() async {
    root = await initTestApp();
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[20] = '0';
    appdata.settings[58] = '0';
    appdata.settings[82] = '010000';
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.method == 'POST') {
        final body = await utf8.decoder.bind(request).join();
        unlocks.add(body.contains('dltype=res') ? 'resample' : 'original');
        if (sent != null) {
          if (!sent!.isCompleted) sent!.complete();
          await release!.future;
          request.response.write('<a href="$origin/after">next</a>');
        } else {
          request.response.statusCode = HttpStatus.forbidden;
        }
      } else if (request.uri.path == '/after') {
        followUps++;
        if (fetching != null) {
          if (!fetching!.isCompleted) fetching!.complete();
          await respond!.future;
        }
        request.response.statusCode = HttpStatus.serviceUnavailable;
      } else {
        request.response.add(png);
      }
      await request.response.close();
    });
    ComicSource.sources = [ehentai];
  });

  tearDownAll(() async {
    HttpOverrides.global = previous;
    await server.close(force: true);
    jar.dispose();
    SingleInstanceCookieJar.instance = null;
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The cache database may remain open on Windows.
    }
  });

  Gallery gallery([String id = '1']) => Gallery.fromJson({
        'title': 'Archive $id',
        'type': '',
        'time': '',
        'uploader': '',
        'subTitle': '',
        'stars': 1.0,
        'rating': '',
        'coverPath': '$origin/cover',
        'favorite': false,
        'link': '$origin/g/$id/2/',
        'maxPage': '1',
        'auth': {'archiveDownload': '$origin/unlock/$id'},
        'tags': <String, dynamic>{},
      });

  void signIn(String member, {bool keepProfile = false}) {
    if (!keepProfile) ehentai.data = {'account': 'ok'};
    jar.deleteAll();
    for (final host in ['https://e-hentai.org', origin]) {
      jar.saveFromResponse(Uri.parse(host), [
        Cookie('ipb_member_id', member)..path = '/',
      ]);
    }
    EhNetwork.cache = _Prices((id) => gallery(id));
  }

  setUp(() async {
    unlocks.clear();
    sent = release = null;
    fetching = respond = null;
    followUps = 0;
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    signIn('401');
  });

  tearDown(() async {
    manager.dispose();
    await manager.idle;
    await deleteLibraries();
  });

  File page(String path) => File(path)
    ..createSync(recursive: true)
    ..writeAsBytesSync(png);

  Future<void> enqueue([String id = '1']) async {
    manager.isDownloading = true;
    manager.addEhDownload(gallery(id), 1);
    final item = manager.downloading.last..directory = 'Archive$id';
    page('${item.path}/cover.jpg');
    page('${item.path}/partial.png');
    manager.pause();
    await manager.idle;
  }

  void ordinary() {
    manager.addHtDownload(
        const HtComicInfo('201', '', 'Next', 'cat', 1, {}, '', 'u', '', 0, []));
    final next = manager.downloading.firstWhere((item) => item.id == 'Ht201');
    next.directory ??= 'Next';
    next.links = {
      0: ['page']
    };
    page('${next.path}/0.png');
  }

  Future<void> restart({bool legacy = false, bool unpacked = false}) async {
    manager.dispose();
    await manager.idle;
    if (legacy) {
      final file = File('${manager.path}/newDownload.json');
      final queue = jsonDecode(file.readAsStringSync());
      final task = queue['downloading'].first;
      task.remove('archiveApproval');
      if (unpacked) {
        task['_currentBytes'] = task['_totalBytes'] = 8;
        page('${manager.path}/Archive1/0.png');
      }
      file.writeAsStringSync(jsonEncode(queue));
    }
    await manager.init();
  }

  Future<void> settled() async {
    await until(() => !manager.isDownloading)
        .timeout(const Duration(seconds: 6));
    await manager.idle;
  }

  for (final same in [true, false]) {
    test('restore before the unlock reaches the transport, same=$same',
        () async {
      await enqueue();
      final network = EhNetwork() as _Prices;
      network.preparing = Completer<void>();
      network.resume = Completer<void>();
      manager.start();
      await network.preparing!.future.timeout(const Duration(seconds: 5));
      await SessionGate.runRestore(() async => signIn(same ? '401' : '402'));
      network.resume!.complete();
      await settled();
      expect(unlocks, same ? ['original'] : isEmpty);
      if (!same) expect(manager.error, isFalse);
    });

    test('restore while the unlock is on the wire, same=$same', () async {
      await enqueue();
      sent = Completer<void>();
      release = Completer<void>();
      manager.start();
      await sent!.future.timeout(const Duration(seconds: 5));
      await SessionGate.runRestore(() async => signIn(same ? '401' : '402'));
      release!.complete();
      await settled();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(unlocks, ['original']);
      expect(followUps, same ? 1 : 0);
      if (!same) expect(manager.error, isFalse);
    });

    test('the queue waits for the completed restore, same=$same', () async {
      await enqueue();
      await SessionGate.runRestore(() async {
        manager.start();
        signIn(same ? '401' : '402');
        expect(unlocks, isEmpty);
      });
      await settled();
      expect(unlocks, same ? ['original'] : isEmpty);
      if (!same) expect(manager.error, isFalse);
    });
  }

  for (final legacy in [true, false]) {
    test(
        'adding a book after restart skips an unconfirmed archive '
        '(legacy=$legacy)', () async {
      await enqueue();
      await SessionGate.runRestore(() async => signIn('402'));
      await restart(legacy: legacy);
      ordinary();
      await settled();
      expect(unlocks, isEmpty);
      expect(manager.error, isFalse);
      expect(manager.isExists('Ht201'), isTrue);
      expect(manager.downloading.single.id, '1');
      await restart();
      expect(manager.downloading.single.id, '1');
      expect(manager.queueNotice, isNull);
      expect(
          File('${manager.path}/Archive1/partial.png').readAsBytesSync(), png);
    });
  }

  test('a 503 while the same member is restored never replays the unlock',
      () async {
    await enqueue();
    sent = Completer<void>();
    release = Completer<void>();
    fetching = Completer<void>();
    respond = Completer<void>();
    manager.start();
    await sent!.future.timeout(const Duration(seconds: 5));
    release!.complete();
    await fetching!.future.timeout(const Duration(seconds: 5));
    await SessionGate.runRestore(() async {
      signIn('401');
      respond!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(unlocks, ['original']);
    });
    await settled();
    expect(followUps, 1);
    expect(unlocks, ['original']);
  });

  test('a skipped archive keeps its slot across completion and restart', () async {
    await enqueue();
    manager.isDownloading = true;
    ordinary();
    await enqueue('2');
    await SessionGate.runRestore(() async => signIn('402'));
    manager.start();
    await settled();
    expect(manager.isExists('Ht201'), isTrue);
    final order = manager.downloading.map((item) => item.id).toList();
    await restart();
    expect(order, ['1', '2']);
    expect(manager.downloading.map((item) => item.id), ['1', '2']);
    expect(unlocks, isEmpty);
  });

  Future<void> approvedThenWaiting() async {
    await enqueue('2');
    await SessionGate.runRestore(() async => signIn('402'));
    await enqueue();
    manager.downloading.addFirst(manager.downloading.removeLast());
    manager.pause();
    await manager.idle;
  }

  for (final moment in ['paused', 'in flight', 'after failure']) {
    test('pinning a waiting item does not run another item: $moment', () async {
      await approvedThenWaiting();
      final task = manager.downloading.first;
      if (moment != 'paused') {
        sent = Completer<void>();
        release = Completer<void>();
        manager.start();
        await sent!.future.timeout(const Duration(seconds: 5));
        if (moment == 'after failure') {
          release!.complete();
          await settled();
        }
      }
      final run = task.currentRun;
      manager.moveToFirst(manager.downloading.last);
      if (moment == 'in flight') release!.complete();
      await settled();
      expect(unlocks, moment == 'paused' ? isEmpty : ['original']);
      if (moment != 'in flight') expect(task.currentRun, run);
      expect(manager.downloading.map((item) => item.id), ['2', '1']);
      await restart();
      expect(manager.downloading.map((item) => item.id), ['2', '1']);
    });
  }

  test('canceling a pinned waiting row leaves the active download alone',
      () async {
    await approvedThenWaiting();
    final task = manager.downloading.first;
    sent = Completer<void>();
    release = Completer<void>();
    manager.start();
    await sent!.future.timeout(const Duration(seconds: 5));
    final run = task.currentRun;
    manager.moveToFirst(manager.downloading.last);
    manager.cancel('2');
    final sameRun = task.currentRun == run;
    release!.complete();
    await settled();
    expect(sameRun, isTrue);
    expect(unlocks, ['original']);
    expect(manager.downloading.single, same(task));
  });

  test('only waiting archives stay idle on retry and move to first', () async {
    await enqueue();
    await enqueue('2');
    await SessionGate.runRestore(() async => signIn('402'));
    manager.start();
    await settled();
    manager.moveToFirst(manager.downloading.last);
    await settled();
    expect(manager.error, isFalse);
    expect(manager.downloading.length, 2);
    expect(unlocks, isEmpty);
  });

  test('an unpacked legacy archive is recorded without any unlock', () async {
    await enqueue();
    await restart(legacy: true, unpacked: true);
    manager.start();
    await settled();
    expect(manager.isExists('1'), isTrue);
    expect(manager.downloading, isEmpty);
    expect(unlocks, isEmpty);
  });

  Future<void> open(WidgetTester tester, Widget home) async {
    await tester.runAsync(() async {
      await enqueue();
      await SessionGate.runRestore(() async => signIn('402'));
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: Scaffold(body: home),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('pin a waiting row while an unlock is on the wire', (tester) async {
    await tester.runAsync(() async {
      await approvedThenWaiting();
      sent = Completer<void>();
      release = Completer<void>();
      manager.start();
      await sent!.future.timeout(const Duration(seconds: 5));
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: const Scaffold(body: DownloadingPage()),
    ));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byIcon(Icons.vertical_align_top).last);
      release!.complete();
      await settled();
    });
    await tester.pumpAndSettle();
    expect(unlocks, ['original']);
    expect(manager.downloading.map((item) => item.id), ['2', '1']);
    expect(tester.getTopLeft(find.text('Archive 2')).dy,
        lessThan(tester.getTopLeft(find.text('Archive 1')).dy));
    expect(find.text('归档下载'), findsNothing);
  });

  for (final entry in ['row', 'retry', 'detail']) {
    testWidgets('re-confirm a queued archive from $entry', (tester) async {
      if (entry == 'detail') {
        await open(tester, const SizedBox.shrink());
        final detail = EhGalleryPage.fromLink(gallery().link);
        final logic = StateController.put(
            ComicPageLogic<Gallery>()
              ..data = gallery()
              ..session = SourceSession('ehentai'),
            tag: detail.tag);
        addTearDown(logic.dispose);
        detail.download();
      } else {
        await open(tester, const DownloadingPage());
        await tester.tap(find.text(entry == 'row' ? '需要重新确认' : '重试').first);
      }
      await tester.pumpAndSettle();
      expect(find.text('归档下载'), findsOneWidget);
      expect(find.text('1 GP 4 MB'), findsOneWidget);
      await tester.tap(find.text('Resample'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('确认'));
        await settled();
      });
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(unlocks, ['resample']);
      expect(manager.downloading.length, 1);
      expect((manager.downloading.single as EhDownloadingItem).downloadType, 2);
      expect(manager.downloading.single.directory, 'Archive1');
      expect(
          File('${manager.path}/Archive1/partial.png').readAsBytesSync(), png);
    });
  }

  testWidgets('a legacy task can re-fetch missing archive info before approval',
      (tester) async {
    await open(tester, const DownloadingPage());
    (manager.downloading.single as EhDownloadingItem).gallery.auth = null;
    await tester.tap(find.text('Archive 1'));
    await tester.pumpAndSettle();
    expect(find.text('3 GP 9 MB'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('确认'));
      await settled();
    });
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(unlocks, ['original']);
    expect(manager.downloading.single.directory, 'Archive1');
  });

  testWidgets(
      'confirming a later item updates its row without pausing the head',
      (tester) async {
    await tester.runAsync(() async {
      await enqueue();
      await SessionGate.runRestore(() async => signIn('402'));
      manager.isDownloading = true;
      ordinary();
      manager.downloading.addFirst(manager.downloading.removeLast());
      await manager.idle;
    });
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: const Scaffold(body: DownloadingPage()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('需要重新确认'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('确认'));
      await manager.idle;
    });
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(manager.isDownloading, isTrue);
    expect(manager.downloading.first.id, 'Ht201');
    expect(manager.downloading.length, 2);
    expect(unlocks, isEmpty);
    expect(find.text('需要重新确认'), findsNothing);
  });

  testWidgets('the price dialog cannot authorize a different live member',
      (tester) async {
    await open(tester, const DownloadingPage());
    await tester.tap(find.text('Archive 1'));
    await tester.pumpAndSettle();
    expect(find.text('3 GP 9 MB'), findsOneWidget);
    signIn('403', keepProfile: true);
    await tester.runAsync(() async {
      await tester.tap(find.text('确认'));
      await settled();
    });
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(unlocks, isEmpty);
    expect(manager.downloading.length, 1);
  });

  for (final stale in [false, true]) {
    testWidgets('cancel or invalidate the new price dialog (stale=$stale)',
        (tester) async {
      await open(tester, const DownloadingPage());
      await tester.tap(find.text('Archive 1'));
      await tester.pumpAndSettle();
      expect(find.text('归档下载'), findsOneWidget);
      if (stale) {
        await SessionGate.runRestore(() async => signIn('403'));
        await tester.tap(find.text('确认'));
      } else {
        await tester.tapAt(const Offset(5, 5));
      }
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('归档下载'), findsNothing);
      expect(manager.downloading.length, 1);
      expect(manager.isDownloading, isFalse);
      expect(unlocks, isEmpty);
      expect(
          File('${manager.path}/Archive1/partial.png').readAsBytesSync(), png);
    });
  }
  for (final change in ['same', 'other', 'logout']) {
    test('restoring a full library after session change: $change', () async {
      await ehentai.saveData();
      await enqueue();
      final backup = '${root.path}/library-$change.picadata';
      await exportDataToFile(true, backup);

      // Switch to an empty library. There is no live task left to invalidate.
      manager.dispose();
      await manager.idle;
      appdata.settings[22] = createLibrary().path;
      await manager.init();
      await SessionGate.runRestore(() async {
        if (change == 'logout') {
          ehentai.data = {};
          jar.deleteAll();
        } else {
          signIn(change == 'same' ? '401' : '402');
        }
      });
      await importBackup(backup, manual: true);
      jar = SingleInstanceCookieJar.instance!;
      expect(ehentai.isLogin, isTrue);
      expect(manager.downloading.single.id, '1');
      manager.start();
      await settled();
      expect(unlocks, change == 'same' ? ['original'] : isEmpty);
    });
  }
}
