import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';

import '../fake_webdav.dart';

void main() {
  late Directory root;
  late HttpServer server;
  late HttpOverrides? previous;
  late SingleInstanceCookieJar jar;
  late String origin;
  final manager = DownloadManager();
  final unlocks = <String>[];

  setUpAll(() async {
    root = await initTestApp();
    previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[20] = '0';
    appdata.settings[58] = '0';
    jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      await request.drain<void>();
      if (request.method == 'POST') unlocks.add(request.uri.path);
      // Reject the unlock. No real archive or second server is involved.
      request.response.statusCode = HttpStatus.forbidden;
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

  // Match EH's actual fixed profile flag. Only the fake member changes.
  void signIn(String member, {String? endpointMember}) {
    ehentai.data = {'account': 'ok'};
    jar.deleteAll();
    for (final host in ['https://e-hentai.org', origin]) {
      if (member.isEmpty) continue;
      jar.saveFromResponse(Uri.parse(host), [
        Cookie('ipb_member_id', host == origin ? endpointMember ?? member : member)
          ..path = '/',
      ]);
    }
  }

  setUp(() async {
    unlocks.clear();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    signIn('731952');
  });

  tearDown(() async {
    manager.dispose();
    await manager.idle;
    await deleteLibraries();
  });

  Gallery gallery(String name) => Gallery.fromJson({
        'title': name,
        'type': '',
        'time': '',
        'uploader': '',
        'subTitle': '',
        'stars': 1.0,
        'rating': '',
        'coverPath': '',
        'favorite': false,
        'link': '$origin/g/1/2/',
        'maxPage': '1',
        'auth': {'archiveDownload': '$origin/$name'},
        'tags': <String, dynamic>{},
      });

  EhDownloadingItem approved(String name, Completer<void> done) {
    final folder = Directory('${manager.path}/$name')..createSync();
    File('${folder.path}/cover.jpg').writeAsBytesSync(png);
    return EhDownloadingItem(gallery(name), () => fail('unexpected unlock'),
        done.complete, () async {}, '1', 1)
      ..directory = name;
  }

  EhDownloadingItem read(Map<String, dynamic> map, Completer<void> done) =>
      EhDownloadingItem.fromMap(jsonDecode(jsonEncode(map)),
          () => fail('unexpected unlock'), done.complete, () async {}, '1');

  Future<void> attempt(EhDownloadingItem item, Completer<void> done) async {
    manager.downloading.add(item);
    item.start();
    await done.future.timeout(const Duration(seconds: 10));
    manager.downloading.removeFirst();
  }

  test('a queued archive cannot unlock under a restored account', () async {
    final old = Completer<void>();
    final before = approved('old', old);
    await SessionGate.runRestore(() async => signIn('118626'));
    await attempt(before, old);
    final fresh = Completer<void>();
    await attempt(approved('new', fresh), fresh);
    expect(unlocks, ['/new']);
  });

  test('a queue restored on disk cannot adopt the new account', () async {
    final done = Completer<void>();
    final saved = approved('old', done).toMap();
    await SessionGate.runRestore(() async => signIn('118626'));
    await attempt(read(saved, done), done);
    expect(unlocks, isEmpty);
  });

  test('an old archive dialog cannot confirm after a new EH login', () {
    final dialog = SourceSession('ehentai');
    EhNetwork().logout();
    signIn('118626');
    expect(dialog.sameAccount, isFalse);
  });

  test('a logout invalidates even an earlier snapshot of the queue', () async {
    final done = Completer<void>();
    final saved = approved('previous', done).toMap();
    EhNetwork().logout();
    signIn('731952');
    await attempt(read(saved, done), done);
    expect(unlocks, isEmpty);
  });

  for (final sameMember in [true, false]) {
    test('logout invalidates approval even with the fixed profile flag '
        '(same member=$sameMember)', () async {
      final done = Completer<void>();
      final item = approved('old', done);
      EhNetwork().logout();
      signIn(sameMember ? '731952' : '118626');
      await attempt(item, done);
      expect(unlocks, isEmpty);
    });
  }

  test('the same member can continue after a background refresh', () async {
    final done = Completer<void>();
    final item = approved('same', done);
    await SessionGate.runRestore(() async => signIn('731952'));
    await attempt(item, done);
    expect(unlocks, ['/same']);
  });

  test('approval persists without plain account data across a restart', () async {
    final done = Completer<void>();
    final saved = approved('restart', done).toMap();
    expect(jsonEncode(saved).contains('731952'), isFalse);
    expect(jsonEncode(saved).contains('ipb_member_id'), isFalse);
    await attempt(read(saved, done), done);
    expect(unlocks, ['/restart']);
  });

  test('legacy queues that have no approval never unlock by default', () async {
    final done = Completer<void>();
    final saved = approved('legacy', done).toMap()..remove('archiveApproval');
    await attempt(read(saved, done), done);
    expect(unlocks, isEmpty);
  });

  test('missing member identity cannot prove a prior approval', () async {
    final done = Completer<void>();
    final saved = approved('missing', done).toMap();
    signIn('');
    await attempt(read(saved, done), done);
    expect(unlocks, isEmpty);
  });

  test('conflicting identity on the archive endpoint cannot unlock', () async {
    final done = Completer<void>();
    final item = approved('other', done);
    signIn('731952', endpointMember: '118626');
    await attempt(item, done);
    expect(unlocks, isEmpty);
  });
}
