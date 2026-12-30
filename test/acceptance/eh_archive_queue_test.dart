import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show CheckedState;

import 'package:zip_flutter/zip_flutter.dart';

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
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/cache_network.dart';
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

class _ArchivePage extends EhNetwork {
  _ArchivePage(this.page) : super.create();

  final String page;

  @override
  Future<Res<String>> request(String url,
          {Map<String, String>? headers,
          CacheExpiredTime expiredTime = CacheExpiredTime.short,
          bool setNW = true}) async =>
      Res(page);
}

// Count scheduler calls as well as requests. A shared Future could otherwise
// hide a needless pause/restart of the active item.
class _ObservedArchive extends EhDownloadingItem {
  _ObservedArchive(EhDownloadingItem item)
      : super.fromMap(item.toMap(), item.onFinish!, item.onError!,
            item.updateInfo!, item.id);

  int starts = 0;
  int pauses = 0;

  @override
  void start() {
    starts++;
    super.start();
  }

  @override
  void pause() {
    pauses++;
    super.pause();
  }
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
  int followUps = 0, probes = 0;
  String? relayOrigin;
  final statusHits = <String, int>{};
  late Uint8List archive;
  var recovered = false, unrelated = false;
  Completer<void>? coverStarted, allowCover;
  var nextSucceeds = false;
  var probingDuringSwap = false;
  Completer<void>? fetching, respond;
  final sentSnapshots = <String>[];

  const pricePage = '''
    <div id="db"><p></p><p></p><p></p><div>
      <section><div><strong>3 GP</strong></div><p><strong>9 MB</strong></p>
        <input name="dltype" value="org"></section>
      <section><div><strong>1 GP</strong></div><p><strong>4 MB</strong></p>
        <input name="dltype" value="res"></section>
    </div></div>''';
  var statusFailure = '';
  Completer<void>? checking, finishCheck;
  const offlineMessage = '网络不通，稍后再试';
  const paidWarning = '这个归档之前可能已经付过费，再次确认可能会重复扣费';

  File queueFile() => File('${manager.path}/newDownload.json');

  setUpAll(() async {
    root = await initTestApp();
    if (zipMissing == null) {
      final file = File('${root.path}/archive.zip');
      final zip = ZipFile.open(file.path);
      zip.addFileFromBytes('0.png', Uint8List.fromList(png));
      zip.close();
      archive = file.readAsBytesSync();
    }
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
        sentSnapshots.add(queueFile().readAsStringSync());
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
        if (nextSucceeds) {
          request.response.write('<a href="/file.zip">download</a>');
        } else {
          request.response.statusCode = HttpStatus.serviceUnavailable;
        }
      } else if (request.uri.path.startsWith('/unlock/')) {
        probes++;
        final id = request.uri.pathSegments.last;
        statusHits.update(id, (n) => n + 1, ifAbsent: () => 1);
        if (SessionGate.isSwapping) probingDuringSwap = true;
        if (checking != null) {
          if (!checking!.isCompleted) checking!.complete();
          await finishCheck!.future;
        }
        if (statusFailure == 'disconnect') {
          (await request.response.detachSocket(writeHeaders: false)).destroy();
          return;
        } else if (statusFailure == '503') {
          request.response.statusCode = HttpStatus.serviceUnavailable;
        } else if (statusFailure == 'malformed') {
          request.response.write('<form><input name="dltype"></form>');
        } else if (relayOrigin != null) {
          request.response
              .write('<a href="$relayOrigin/file/$id">Download archive</a>');
        } else {
          request.response.write(unrelated
              ? '<a href="$origin/help">Help</a>'
              : recovered
                  ? '<a href="$origin/recovered">Download archive</a>'
                  : pricePage);
        }
      } else if (request.uri.path == '/help') {
        request.response.write('<a href="/login">Sign in</a>');
      } else if (request.uri.path == '/cover' && coverStarted != null) {
        if (!coverStarted!.isCompleted) coverStarted!.complete();
        await allowCover!.future;
        request.response.add(png);
      } else if (request.uri.path == '/recovered') {
        request.response.write('<a href="/file.zip">download</a>');
      } else if (request.uri.path == '/file.zip') {
        if (request.method == 'HEAD') {
          request.response.contentLength = archive.length;
        } else {
          final range = RegExp(r'bytes=(\d+)-(\d+)')
              .firstMatch(request.headers.value('range')!)!;
          request.response.statusCode = 206;
          request.response.add(
              archive.sublist(int.parse(range[1]!), int.parse(range[2]!) + 1));
        }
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
    sentSnapshots.clear();
    statusFailure = '';
    checking = finishCheck = null;
    fetching = respond = null;
    coverStarted = allowCover = null;
    nextSucceeds = recovered = unrelated = probingDuringSwap = false;
    followUps = probes = 0;
    relayOrigin = null;
    statusHits.clear();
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

  Future<void> enqueue([String id = '1', int type = 1]) async {
    manager.isDownloading = true;
    manager.addEhDownload(gallery(id), type);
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

  Future<void> submittedOffline(
      {int type = 1, String failure = '503', bool withNext = false}) async {
    await enqueue('1', type);
    sent = Completer<void>();
    release = Completer<void>();
    statusFailure = failure;
    manager.start();
    await sent!.future.timeout(const Duration(seconds: 5));
    if (withNext) ordinary();
    release!
        .complete(); // POST 200, then the file link and status request fail.
    await settled();
    expect(unlocks, [type == 1 ? 'original' : 'resample']);
    expect(manager.isExists('1'), isFalse);
    expect(manager.isQueued('1'), isTrue);
    expect(manager.error, isFalse);
    if (withNext) expect(manager.isExists('Ht201'), isTrue);
  }

  void networkReturns() {
    statusFailure = '';
    recovered = true;
  }

  void expectSaved(int type) {
    expect(unlocks, [type == 1 ? 'original' : 'resample']);
    expect(manager.isQueued('1'), isFalse);
    expect(manager.isExists('1'), isTrue);
    expect(File('${manager.path}/Archive1/0.png').readAsBytesSync(), png);
  }

  Future<void> twoUncertain() async {
    await enqueue();
    await enqueue('2', 2);
    statusFailure = '503';
    manager.start();
    await settled();
    expect(unlocks, ['original', 'resample']);
    expect(statusHits, {'1': 1, '2': 1});
    expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
    expect(manager.waitingEhArchive('2')?.statusUnknown, isTrue);
  }

  group('uncertain archive', () {
    for (final type in [1, 2]) {
      for (final failure in ['disconnect', '503', 'malformed']) {
        test('200 then $failure, retry twice and restart, type=$type',
            () async {
          await submittedOffline(type: type, failure: failure, withNext: true);
          expect(probes, 1);
          final saved = jsonDecode(queueFile().readAsStringSync());
          final task = saved['downloading'].single;
          expect(task['archiveSent'], isTrue);
          expect(task['archiveApproval'], isNotNull);
          for (var i = 0; i < 2; i++) {
            final before = probes;
            manager.start();
            await settled();
            expect(probes, before + 1);
            expect(unlocks.length, 1);
            expect(manager.isExists('1'), isFalse);
          }
          await restart();
          networkReturns();
          manager.start();
          await settled();
          expect(probes, 4);
          expectSaved(type);
        }, skip: zipMissing);
      }
    }

    test('a paused queue stays paused while browsing', () async {
      await submittedOffline();
      manager.pause();
      networkReturns();
      final before = probes;
      await logDio().get('$origin/online');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(unlocks, ['original']);
      expect(probes, before);
      expect(manager.isExists('1'), isFalse);
      manager.start();
      await settled();
      expectSaved(1);
    }, skip: zipMissing);

    test('explicit logout removes the submitted marker without a restore',
        () async {
      await submittedOffline();
      EhNetwork().logout();
      await manager.idle;
      signIn('401');
      networkReturns();
      manager.start();
      await settled();
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
      final record =
          jsonDecode(queueFile().readAsStringSync())['downloading'].single;
      expect(record['archiveSent'], isNot(true));
      expect(record['archiveApproval'], isNull);
    });

    test('an in-flight status response cannot be used by a new member',
        () async {
      await submittedOffline();
      networkReturns();
      checking = Completer<void>();
      finishCheck = Completer<void>();
      manager.start();
      await checking!.future.timeout(const Duration(seconds: 5));
      await SessionGate.runRestore(() async => signIn('402'));
      finishCheck!.complete();
      await settled();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
      expect(manager.waitingEhArchive('1'), isNotNull);
      expect(probes, 2);
    });

    test('12 successful browsing requests cause zero extra checks', () async {
      await submittedOffline();
      final before = probes;
      final dio = logDio();
      try {
        for (var i = 0; i < 12; i++) {
          await dio.get('$origin/online/$i');
          await Future<void>.delayed(Duration.zero);
          await settled();
        }
      } finally {
        dio.close();
      }
      expect(probes - before, 0);
      expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
      networkReturns();
      manager.start();
      await settled();
      expect(probes, before + 1);
      expectSaved(1);
    }, skip: zipMissing);

    test('two ports: 200 status and 503 relay cannot starve a normal download',
        () async {
      await twoUncertain();
      await restart();
      final relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => relay.close(force: true));
      expect(relay.port, isNot(server.port));
      relayOrigin = 'http://127.0.0.1:${relay.port}';
      statusFailure = '';
      statusHits.clear();
      final relayHits = <String, int>{};
      relay.listen((request) async {
        final id = request.uri.pathSegments.last;
        relayHits.update(id, (n) => n + 1, ifAbsent: () => 1);
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
      });

      Future<void> checkRound(int round) async {
        // Stop a runaway queue as soon as the first duplicate reaches the
        // second server so that a regression cannot leak into the next test.
        await until(() =>
                !manager.isDownloading ||
                relayHits.values.any((n) => n > round))
            .timeout(const Duration(seconds: 6));
        if (manager.isDownloading) manager.pause();
        await settled();
        expect(statusHits, {'1': round, '2': round});
        expect(relayHits, statusHits);
        expect(manager.isExists('Ht201'), isTrue);
        expect(manager.downloading.map((item) => item.id), ['1', '2']);
        expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
        expect(manager.waitingEhArchive('2')?.statusUnknown, isTrue);
        expect(unlocks, ['original', 'resample']);
      }

      ordinary(); // The first queue start after restart.
      await checkRound(1);
      manager.start(); // Retry.
      await checkRound(2);
      await restart();
      manager.start(); // Continue after restarting with both tasks pending.
      await checkRound(3);
    });

    for (final action in ['finish', 'cancel']) {
      test('adding, pinning and $action of a normal download do not recheck',
          () async {
        await submittedOffline();
        final before = probes;
        ordinary();
        manager.moveToFirst(manager.downloading.last);
        if (action == 'cancel') manager.cancel('Ht201');
        await settled();
        expect(probes, before);
        expect(manager.isExists('Ht201'), action == 'finish');
        expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
        expect(unlocks, ['original']);
      });
    }

    test('a connection error gets one attempt per retry', () async {
      await submittedOffline();
      var attempts = 0;
      final client = HttpClient()
        ..connectionFactory = (url, host, port) async {
          attempts++;
          throw const SocketException('offline');
        };
      await HttpOverrides.runZoned(() async {
        manager.start();
        await settled();
      }, createHttpClient: (_) => client);
      expect(attempts, 1);
      expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
      expect(unlocks, ['original']);
    });

    test('adding a normal download during a row check leaves the check alone',
        () async {
      await submittedOffline();
      checking = Completer<void>();
      finishCheck = Completer<void>();
      final pending = manager.waitingEhArchive('1')!;
      final check = manager.recheckEhArchive(pending);
      await checking!.future.timeout(const Duration(seconds: 5));
      ordinary();
      final running = manager.currentTask?.id;
      finishCheck!.complete();
      await check;
      await settled();
      expect(running, 'Ht201');
      expect(manager.isExists('Ht201'), isTrue);
      expect(probes, 2);
      expect(pending.statusUnknown, isTrue);
      expect(unlocks, ['original']);
    });

    test('importing a pending queue is not an application restart', () async {
      await ehentai.saveData();
      await submittedOffline();
      final backup = '${root.path}/pending.picadata';
      await exportDataToFile(true, backup);
      manager.dispose();
      await manager.idle;
      appdata.settings[22] = createLibrary().path;
      await manager.init();
      await importBackup(backup, manual: true);
      jar = SingleInstanceCookieJar.instance!;
      expect(manager.waitingEhArchive('1')?.statusUnknown, isTrue);
      ordinary();
      await settled();
      expect(manager.isExists('Ht201'), isTrue);
      expect(probes, 1);
      networkReturns();
      manager.start();
      await settled();
      expect(probes, 2);
      expectSaved(1);
    }, skip: zipMissing);

    test('a probe completing during a same-member swap stays uncertain',
        () async {
      await enqueue();
      sent = Completer<void>();
      release = Completer<void>()..complete();
      checking = Completer<void>();
      finishCheck = Completer<void>();
      manager.start();
      await checking!.future.timeout(const Duration(seconds: 5));
      await SessionGate.runRestore(() async {
        signIn('401');
        finishCheck!.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await settled();
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
      networkReturns();
      manager.start();
      await settled();
      expectSaved(1);
    }, skip: zipMissing);

    for (final change in ['same', 'other', 'logout']) {
      test('member transition after a failed check: $change', () async {
        await submittedOffline(type: 2);
        await SessionGate.runRestore(() async {
          if (change == 'logout') {
            ehentai.data = {};
            jar.deleteAll();
          } else {
            signIn(change == 'same' ? '401' : '402');
          }
        });
        await manager.idle;
        final before = probes;
        networkReturns();
        manager.start();
        await settled();
        expect(unlocks, ['resample']);
        if (change == 'same') {
          expectSaved(2);
        } else {
          expect(probes, before);
          expect(manager.isExists('1'), isFalse);
          final record =
              jsonDecode(queueFile().readAsStringSync())['downloading'].single;
          expect(record['archiveSent'], isNot(true));
          expect(record['archiveApproval'], isNull);
        }
      }, skip: zipMissing);
    }
  });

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
      expect(probes, same ? 1 : 0);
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
    expect(probingDuringSwap, isFalse);
    expect(probes, 1);
    expect(manager.waitingEhArchive('1'), isNotNull);
  });

  group('one confirmation', () {
    Future<void> holdUnlock() async {
      await enqueue();
      sent = Completer<void>();
      release = Completer<void>();
      manager.start();
      await sent!.future.timeout(const Duration(seconds: 5));
    }

    Future<void> replay(String snapshot) async {
      manager.dispose();
      await manager.idle;
      queueFile().writeAsStringSync(snapshot);
      await manager.init();
      manager.start();
      await settled();
    }

    test('a pre-send queue write failure cannot spend the approval', () async {
      await enqueue();
      File('${manager.path}/Archive1/cover.jpg').deleteSync();
      coverStarted = Completer<void>();
      allowCover = Completer<void>();
      manager.start();
      await coverStarted!.future.timeout(const Duration(seconds: 5));
      final block = Directory('${queueFile().path}.tmp')..createSync();
      try {
        allowCover!.complete();
        await settled();
        expect(unlocks, isEmpty);
        expect(manager.isQueued('1'), isTrue);
      } finally {
        block.deleteSync();
      }
      manager.start();
      await settled();
      expect(unlocks, ['original']);
    });

    test('ordinary gallery pages need no unlock', () async {
      manager.isDownloading = true;
      manager.addEhDownload(gallery());
      final item = manager.downloading.single..directory = 'Archive1';
      item.links = {
        0: ['page']
      };
      page('${item.path}/cover.jpg');
      page('${item.path}/0.png');
      manager.pause();
      manager.start();
      await settled();
      expect(manager.isExists('1'), isTrue);
      expect(unlocks, isEmpty);
      expect(probes, 0);
    });

    test('an existing archive link resumes without post or probe', () async {
      await enqueue();
      final snapshot = jsonDecode(queueFile().readAsStringSync());
      final record = snapshot['downloading'].single;
      record.remove('archiveApproval');
      record['_downloadLink'] = '$origin/file.zip';
      await replay(jsonEncode(snapshot));
      expect(manager.isExists('1'), isTrue);
      expect(unlocks, isEmpty);
      expect(probes, 0);
    }, skip: zipMissing);

    test('a help link is not evidence of a paid archive', () async {
      await enqueue();
      unrelated = true;
      manager.start();
      await settled();
      expect(unlocks, ['original']);
      expect(probes, 1);
      expect(manager.waitingEhArchive('1'), isNotNull);
      expect(manager.error, isFalse);
    });

    for (final trigger in ['finish', 'cancel', 'add']) {
      test('the next archive starts once after $trigger', () async {
        if (trigger == 'add') {
          await enqueue();
          ordinary();
        } else {
          manager.isDownloading = true;
          ordinary();
          await enqueue();
          manager.start();
          if (trigger == 'cancel') manager.cancel('Ht201');
        }
        await settled();
        manager.start();
        await settled();
        expect(unlocks, ['original']);
        expect(probes, 1);
        expect(manager.isExists('Ht201'), trigger != 'cancel');
        expect(manager.waitingEhArchive('1'), isNotNull);
      });
    }

    test('the server sees the sent marker and the approval already saved',
        () async {
      await enqueue();
      manager.start();
      await settled();
      final record = jsonDecode(sentSnapshots.single)['downloading'].single;
      expect(record['archiveApproval'], isA<String>());
      expect(record['archiveSent'], isTrue);
      expect(unlocks, ['original']);
    });

    test('a blocked local confirmation write sends nothing', () async {
      await enqueue();
      final block = Directory('${App.dataPath}/eh_archive_generation.tmp')
        ..createSync();
      try {
        manager.start();
        await settled();
      } finally {
        block.deleteSync();
      }
      expect(unlocks, isEmpty);
      expect(manager.isQueued('1'), isTrue);
    });

    for (final reload in [false, true]) {
      test('resume shares the in-flight result (reload=$reload)', () async {
        await holdUnlock();
        manager.pause();
        if (reload) await restart();
        nextSucceeds = true;
        manager.start();
        await manager.idle;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        release!.complete();
        await settled();
        expect(unlocks, ['original']);
        expect(followUps, 1);
        expect(probes, 0);
        expect(manager.isExists('1'), isTrue);
      }, skip: zipMissing);
    }

    test('a failed unlock is checked by GET before holding the task', () async {
      await enqueue();
      manager.start();
      await settled();
      manager.start();
      await settled();
      await restart();
      manager.start();
      await settled();
      expect(unlocks, ['original']);
      expect(probes, 1);
      expect(manager.waitingEhArchive('1'), isNotNull);
      expect(manager.error, isFalse);
    });

    for (final before in [true, false]) {
      test('reopening a snapshot only reads (before send=$before)', () async {
        await enqueue();
        final saved = queueFile().readAsStringSync();
        manager.start();
        await settled();
        recovered = true;
        await replay(before ? saved : sentSnapshots.first);
        expect(unlocks, ['original']);
        expect(probes, 2);
        expect(manager.isExists('1'), isTrue);
      }, skip: zipMissing);
    }

    for (final afterPost in [false, true]) {
      test('read-only recovery finishes a real ZIP (link failed=$afterPost)',
          () async {
        recovered = true;
        if (afterPost) {
          await holdUnlock();
          release!.complete();
        } else {
          await enqueue();
          manager.start();
        }
        await settled();
        expect(unlocks, ['original']);
        expect(probes, 1);
        expect(followUps, afterPost ? 1 : 0);
        expect(manager.isExists('1'), isTrue);
        expect(manager.isQueued('1'), isFalse);
        expect(File('${manager.path}/Archive1/0.png').readAsBytesSync(), png);
      }, skip: zipMissing);
    }

    test('a failed link lets the next item finish without replay', () async {
      await holdUnlock();
      ordinary();
      release!.complete();
      await settled();
      manager.start();
      await settled();
      expect(unlocks, ['original']);
      expect(probes, 1);
      expect(manager.isExists('Ht201'), isTrue);
      expect(manager.waitingEhArchive('1'), isNotNull);
    });
  });

  test('a skipped archive keeps its slot across completion and restart',
      () async {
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

  Future<_ObservedArchive> approvedThenWaiting() async {
    await enqueue('2');
    await SessionGate.runRestore(() async => signIn('402'));
    await enqueue();
    final first =
        _ObservedArchive(manager.downloading.removeLast() as EhDownloadingItem);
    manager.downloading.addFirst(first);
    manager.pause();
    await manager.idle;
    return first;
  }

  for (final moment in ['paused', 'in flight', 'after failure']) {
    test('pinning a waiting item does not run another item: $moment', () async {
      final task = await approvedThenWaiting();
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
      final runs = (task.starts, task.pauses);
      manager.moveToFirst(manager.downloading.last);
      if (moment == 'in flight') release!.complete();
      await settled();
      expect(unlocks, moment == 'paused' ? isEmpty : ['original']);
      if (moment != 'in flight') expect((task.starts, task.pauses), runs);
      expect(task.starts, moment == 'paused' ? 0 : 1);
      expect(manager.downloading.map((item) => item.id), ['2', '1']);
      await restart();
      expect(manager.downloading.map((item) => item.id), ['2', '1']);
    });
  }

  test('canceling a pinned waiting row leaves the active download alone',
      () async {
    final task = await approvedThenWaiting();
    sent = Completer<void>();
    release = Completer<void>();
    manager.start();
    await sent!.future.timeout(const Duration(seconds: 5));
    final runs = (task.starts, task.pauses);
    manager.moveToFirst(manager.downloading.last);
    manager.cancel('2');
    final sameRun = (task.starts, task.pauses) == runs;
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

  testWidgets('pin a waiting row while an unlock is on the wire',
      (tester) async {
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

  Future<void> queuePage(WidgetTester tester) => tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(body: DownloadingPage()),
      ));

  void fromDetail() {
    final detail = EhGalleryPage.fromLink(gallery().link);
    final logic = StateController.put(
        ComicPageLogic<Gallery>()
          ..data = gallery()
          ..session = SourceSession('ehentai'),
        tag: detail.tag);
    addTearDown(logic.dispose);
    detail.download();
  }

  group('submitted archive UI', () {
    testWidgets(
        'continue checks both pending rows once and finishes the next book',
        (tester) async {
      await tester.runAsync(() async {
        await twoUncertain();
        manager.isDownloading = true;
        ordinary();
        manager.pause();
        await manager.idle;
      });
      await queuePage(tester);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('继续'));
        await settled();
      });
      await tester.pumpAndSettle();
      expect(statusHits, {'1': 2, '2': 2});
      expect(manager.isExists('Ht201'), isTrue);
      expect(find.text(offlineMessage), findsNWidgets(2));
      expect(unlocks, ['original', 'resample']);
    });

    for (final entry in ['row', 'detail']) {
      testWidgets('reselecting from $entry checks only the chosen archive',
          (tester) async {
        await tester.runAsync(twoUncertain);
        await queuePage(tester);
        await tester.pumpAndSettle();
        expect(find.text(offlineMessage), findsNWidgets(2));
        networkReturns();
        await tester.runAsync(() async {
          if (entry == 'detail') {
            fromDetail();
          } else {
            await tester.tap(find.text(offlineMessage).first);
          }
          await until(() => manager.isExists('1'))
              .timeout(const Duration(seconds: 5));
          await settled();
        });
        await tester.pumpAndSettle();
        expect(statusHits, {'1': 2, '2': 1});
        expect(manager.isExists('1'), isTrue);
        expect(manager.isExists('2'), isFalse);
        expect(find.text(offlineMessage), findsOneWidget);
        expect(unlocks, ['original', 'resample']);
      }, skip: zipMissing != null);
    }

    for (final entry in ['row', 'retry', 'detail']) {
      testWidgets('resume an existing link from $entry', (tester) async {
        await tester.runAsync(() => submittedOffline(type: 2));
        await queuePage(tester);
        await tester.pumpAndSettle();
        expect(find.text(offlineMessage), findsOneWidget);
        expect(find.text('需要重新确认'), findsNothing);
        networkReturns();
        await tester.runAsync(() async {
          if (entry == 'detail') {
            fromDetail();
          } else {
            await tester
                .tap(find.text(entry == 'retry' ? '重试' : offlineMessage));
          }
          await until(() => manager.isExists('1'))
              .timeout(const Duration(seconds: 5));
          await settled();
        });
        await tester.pumpAndSettle();
        expect(find.text('加载失败'), findsNothing);
        expect(find.text(paidWarning), findsNothing);
        expectSaved(2);
      }, skip: zipMissing != null);
    }

    testWidgets(
        'an old quote is checked again before offering payment from detail',
        (tester) async {
      await tester.runAsync(() async {
        await submittedOffline();
        statusFailure = '';
        manager.start();
        await settled();
      });
      await queuePage(tester);
      await tester.pumpAndSettle();
      expect(find.text('需要重新确认'), findsOneWidget);
      networkReturns();
      await tester.runAsync(() async {
        fromDetail();
        await until(() => manager.isExists('1'))
            .timeout(const Duration(seconds: 5));
        await settled();
      });
      await tester.pumpAndSettle();
      expect(find.text(paidWarning), findsNothing);
      expect(probes, 3);
      expectSaved(1);
    }, skip: zipMissing != null);

    testWidgets(
        'retry after a failed price refresh recovers without another charge',
        (tester) async {
      await tester.runAsync(() async {
        await submittedOffline();
        statusFailure = '';
        manager.start();
        await settled();
      });
      await queuePage(tester);
      await tester.pumpAndSettle();
      statusFailure = '503';
      await tester.runAsync(() async {
        await tester.tap(find.text('需要重新确认'));
        await until(() => probes == 3).timeout(const Duration(seconds: 5));
        await manager.idle;
      });
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
      expect(find.text(paidWarning), findsNothing);
      expect(find.text(offlineMessage), findsOneWidget);
      networkReturns();
      await tester.runAsync(() async {
        await tester.tap(find.text('重试'));
        await until(() => manager.isExists('1'))
            .timeout(const Duration(seconds: 5));
        await settled();
      });
      await tester.pumpAndSettle();
      expectSaved(1);
    }, skip: zipMissing != null);

    testWidgets('two unavailable retries stay on the same row', (tester) async {
      await tester.runAsync(() => submittedOffline());
      await queuePage(tester);
      await tester.pumpAndSettle();
      for (var i = 0; i < 2; i++) {
        await tester.runAsync(() async {
          await tester.tap(find.text('重试'));
          await settled();
        });
        await tester.pumpAndSettle();
        expect(probes, i + 2);
        expect(find.text(offlineMessage), findsOneWidget);
        expect(find.text('确认'), findsNothing);
        expect(unlocks, ['original']);
        expect(manager.isExists('1'), isFalse);
      }
    });

    for (final type in [1, 2]) {
      testWidgets('a quote warns and requires a new selection, type=$type',
          (tester) async {
        await tester.runAsync(() async {
          await submittedOffline(type: type);
          statusFailure = '';
          manager.start();
          await settled();
          await restart();
        });
        await queuePage(tester);
        await tester.pumpAndSettle();
        expect(find.text('需要重新确认'), findsOneWidget);
        await tester.runAsync(() async {
          await tester.tap(find.text('需要重新确认'));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pumpAndSettle();
        expect(find.text(paidWarning), findsOneWidget);
        expect(find.text('3 GP 9 MB'), findsOneWidget);
        expect(find.text('1 GP 4 MB'), findsOneWidget);
        expect(find.byType(Radio<int>), findsNWidgets(3));
        final unchecked = find.semantics.byPredicate(
            (node) => node.flagsCollection.isChecked == CheckedState.isFalse);
        expect(unchecked.evaluate().length, 3);
        expect(
            tester
                .widget<FilledButton>(find.widgetWithText(FilledButton, '确认'))
                .onPressed,
            isNull);
        expect(unlocks.length, 1);
        expect(manager.isExists('1'), isFalse);
        await tester.tap(find.text(type == 1 ? 'Resample' : 'Original'));
        await tester.pumpAndSettle();
        nextSucceeds = true;
        await tester.runAsync(() async {
          await tester.tap(find.text('确认'));
          await settled();
        });
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 4));
        expect(unlocks,
            type == 1 ? ['original', 'resample'] : ['resample', 'original']);
        expect(manager.isExists('1'), isTrue);
      }, skip: zipMissing != null);
    }

    testWidgets(
        'switching accounts with the warning open hides the old submission',
        (tester) async {
      await tester.runAsync(() async {
        await submittedOffline();
        statusFailure = '';
      });
      await queuePage(tester);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text(offlineMessage));
        await until(() => probes == 2).timeout(const Duration(seconds: 5));
        await manager.idle;
      });
      await tester.pumpAndSettle();
      expect(find.text(paidWarning), findsOneWidget);
      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await SessionGate.runRestore(() async => signIn('402'));
        await manager.idle;
      });
      await tester.pumpAndSettle();
      expect(find.text(paidWarning), findsNothing);
      expect(find.text('3 GP 9 MB'), findsNothing);
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
    });

    testWidgets('a changed member never sees the previous submission',
        (tester) async {
      await tester.runAsync(() async {
        await submittedOffline();
        await SessionGate.runRestore(() async => signIn('402'));
      });
      await queuePage(tester);
      await tester.pumpAndSettle();
      expect(find.text(offlineMessage), findsNothing);
      await tester.tap(find.text('需要重新确认'));
      await tester.pumpAndSettle();
      expect(find.text(paidWarning), findsNothing);
      expect(find.text('3 GP 9 MB'), findsOneWidget);
      expect(unlocks, ['original']);
      expect(manager.isExists('1'), isFalse);
    });

    testWidgets('a download link instead of prices can be used directly',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        builder: (_, child) => OverlayWidget(child!),
        home: const Scaffold(body: SizedBox.shrink()),
      ));
      EhNetwork.cache =
          _ArchivePage('<a href="$origin/file.zip">Download archive</a>');
      manager.isDownloading = true;
      fromDetail();
      await tester.pumpAndSettle();
      if (find.text('归档下载').evaluate().isNotEmpty) {
        await tester.tap(find.text('归档下载'));
        await tester.pumpAndSettle();
      }
      expect(find.text('加载失败'), findsNothing);
      expect(manager.downloading.single.toMap()['_downloadLink'],
          '$origin/file.zip');
      // The dialog queued its save in the widget's fake-async zone. Pump
      // that zone until the real filesystem has completed the rename.
      var saved = false;
      manager.idle.then((_) => saved = true);
      for (var i = 0; i < 100 && !saved; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(saved, isTrue);
      await tester.runAsync(() async {
        manager.pause();
        manager.start();
        await settled();
      });
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(unlocks, isEmpty);
      expect(manager.isExists('1'), isTrue);
    }, skip: zipMissing != null);
  });

  testWidgets('only a new explicit confirmation may submit another unlock',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      builder: (_, child) => OverlayWidget(child!),
      home: const Scaffold(body: SizedBox.shrink()),
    ));
    final detail = EhGalleryPage.fromLink(gallery().link);
    final logic = StateController.put(
        ComicPageLogic<Gallery>()
          ..data = gallery()
          ..session = SourceSession('ehentai'),
        tag: detail.tag);
    addTearDown(logic.dispose);
    for (var i = 1; i <= 2; i++) {
      await tester.runAsync(() => Future<void>.sync(detail.download));
      await tester.pumpAndSettle();
      if (i == 1) {
        await tester.tap(find.text('归档下载'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('确认'));
        await settled();
        manager.start();
        await settled();
      });
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(unlocks, List.filled(i, 'original'));
      expect(
          probes, i == 1 ? 1 : 3); // The second choice also checks the price.
      expect(manager.waitingEhArchive('1'), isNotNull);
    }
    final approvals = {
      for (final saved in sentSnapshots)
        jsonDecode(saved)['downloading'].single['archiveApproval'],
    };
    expect(approvals.length, 2);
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
  test('switching members while the library is closed revokes old approvals',
      () async {
    await enqueue();
    manager.dispose();
    await manager.idle;
    await SessionGate.runRestore(() async => signIn('402'));
    await SessionGate.runRestore(() async => signIn('401'));
    await manager.init();
    manager.start();
    await settled();
    expect(unlocks, isEmpty);
    expect(manager.waitingEhArchive('1'), isNotNull);
  });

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
