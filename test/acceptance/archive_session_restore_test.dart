import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';

import '../fake_webdav.dart';

void main() {
  test('a queued archive cannot unlock under a restored account', () async {
    final root = await initTestApp();
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    appdata.settings[8] = '';
    appdata.settings[22] = createLibrary().path;
    appdata.settings[58] = '0';
    final jar = SingleInstanceCookieJar('${App.dataPath}/cookies.db');
    final manager = DownloadManager();
    await manager.init();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
      await manager.idle;
      manager.dispose();
      jar.dispose();
      SingleInstanceCookieJar.instance = null;
      await deleteLibraries();
      try {
        root.deleteSync(recursive: true);
      } on FileSystemException {
        // The cache database may remain open on Windows.
      }
    });
    final unlocks = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      if (request.method == 'POST') unlocks.add(request.uri.path);
      // Reject the unlock. No real archive or second server is involved.
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    });
    final source = ComicSource.named(key: 'ehentai', name: 'test', filePath: '');
    ComicSource.sources = [source];
    source.data = {'account': ['before']};
    Future<void> run(String name, {bool restore = false}) async {
      final folder = Directory('${manager.path}/$name')..createSync();
      File('${folder.path}/cover.jpg').writeAsBytesSync(png);
      final failed = Completer<void>();
      final item = EhDownloadingItem.fromMap({
        'gallery': {
          'title': name,
          'type': '',
          'time': '',
          'uploader': '',
          'subTitle': '',
          'stars': 1.0,
          'rating': '',
          'coverPath': '',
          'favorite': false,
          'link': 'http://127.0.0.1:${server.port}/g/1/2/',
          'maxPage': '1',
          'auth': {'archiveDownload': 'http://127.0.0.1:${server.port}/$name'},
          'tags': <String, dynamic>{},
        },
        'downloadType': 1,
        '_currentBytes': 0,
        '_totalBytes': 0,
        'id': name,
        'type': 1,
        'directory': name,
        '_downloadedNum': 0,
        '_downloadingEp': 0,
        'index': 0,
        'links': null,
      }, () => fail('unexpected unlock'), failed.complete, () async {}, name);
      manager.downloading.add(item);
      if (restore) {
        await SessionGate.runRestore(() async {
          source.data = {'account': ['after']};
        });
      }
      item.start();
      await failed.future.timeout(const Duration(seconds: 10));
      manager.downloading.removeFirst();
    }

    await run('old', restore: true);
    await run('new');
    expect(unlocks, ['/new']);
  });
}
