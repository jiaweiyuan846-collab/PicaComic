import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:zip_flutter/zip_flutter.dart';

import 'fake_webdav.dart';

/// Downloads a real zip from this computer the way the app does it.
void main() {
  late Directory root;
  late HttpServer server;
  late Uint8List archive;
  final manager = DownloadManager();
  final images = {
    for (final (i, name) in ['0', '1', '10', '2', '3'].indexed)
      '$name.png': [...png, i],
  };

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    if (zipMissing != null) return;
    final zip = ZipFile.open('${root.path}/archive.zip');
    images.forEach((name, data) {
      zip.addFileFromBytes(name, Uint8List.fromList(data));
    });
    zip.close();
    archive = File('${root.path}/archive.zip').readAsBytesSync();
  });
  setUp(() async {
    appdata.settings[8] = '';
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      if (request.method == 'HEAD') {
        response.contentLength = archive.length;
      } else {
        final range = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(request.headers.value('range')!)!;
        response.statusCode = 206;
        response.add(
            archive.sublist(int.parse(range[1]!), int.parse(range[2]!) + 1));
      }
      await response.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    manager.downloading.clear();
    manager.dispose();
    deleteLibraries();
  });

  /// Whether the download finished, and the content of its files.
  Future<(bool, Map<String, List<int>>)> download() async {
    final folder = Directory('${manager.path}/book')..createSync();
    File('${folder.path}/cover.jpg').writeAsBytesSync(png);
    final result = Completer<bool>();
    final item = EhDownloadingItem.fromMap({
      'gallery': {
        'title': 'book',
        'type': '',
        'time': '',
        'uploader': '',
        'subTitle': '',
        'stars': 1.0,
        'rating': '',
        'coverPath': '',
        'favorite': false,
        'link': 'https://e-hentai.org/g/1/2/',
        'maxPage': '5',
        'auth': {'archiveDownload': 'unused'},
        'tags': <String, dynamic>{},
      },
      'downloadType': 1,
      '_currentBytes': 0,
      '_totalBytes': 0,
      '_downloadLink': 'http://127.0.0.1:${server.port}/archive.zip',
      'id': '1',
      'type': 1,
      'directory': 'book',
      '_downloadedNum': 0,
      '_downloadingEp': 0,
      'index': 0,
      'links': null,
    }, () => result.complete(true), () => result.complete(false), () async {},
        '1');
    manager.downloading.add(item);
    item.start();
    final finished = await result.future.timeout(const Duration(seconds: 20));
    return (
      finished,
      {
        for (final file in folder.listSync().whereType<File>())
          file.uri.pathSegments.last: file.readAsBytesSync()
      }
    );
  }

  group('gallery archives', skip: zipMissing, () {
    test('all pages arrive, also when names overlap', () async {
      final (finished, files) = await download();
      expect(finished, isTrue);
      expect(files, {
        'cover.jpg': png,
        for (final (i, data) in images.values.indexed) '$i.png': data,
      });
    });

    test('a damaged page does not complete the download', () async {
      final good = archive;
      // In the compressed data of a page, the directory stays complete.
      archive = Uint8List.fromList(good)..fillRange(60, 90, 0x55);
      expect((await download()).$1, isFalse);
      manager.downloading.clear();
      // Trying again gets a new one.
      archive = good;
      final (finished, files) = await download();
      expect(finished, isTrue);
      expect(files, hasLength(6));
    });

    test('an archive that is cut off does not complete the download', () async {
      final good = archive;
      archive = good.sublist(0, good.length ~/ 2);
      expect((await download()).$1, isFalse);
      archive = good;
    });
  });
}
