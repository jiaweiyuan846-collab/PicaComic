import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/tools/page_files.dart';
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

  Uint8List pack(Map<String, List<int>> files) {
    final file = File('${root.path}/archive.zip');
    if (file.existsSync()) file.deleteSync();
    final zip = ZipFile.open(file.path);
    files.forEach((name, data) {
      zip.addFileFromBytes(name, Uint8List.fromList(data));
    });
    zip.close();
    return file.readAsBytesSync();
  }

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
  });
  setUp(() async {
    if (zipMissing == null) archive = pack(images);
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
    manager.dispose();
    await deleteLibraries();
  });

  /// Whether the download finished, and the content of its files.
  Future<(bool, Map<String, List<int>>)> download({bool cancelUnpacking = false}) async {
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
    if (cancelUnpacking) {
      await until(() => Directory('${folder.path}/.archive').existsSync());
      manager.cancel(item.id);
      await manager.idle;
      expect(result.isCompleted, isFalse);
    }
    final finished = !cancelUnpacking &&
        await result.future.timeout(const Duration(seconds: 20));
    return (
      finished,
      {
        for (final file in folder.listSync().whereType<File>())
          file.uri.pathSegments.last: file.readAsBytesSync()
      }
    );
  }

  group('gallery archives', skip: zipMissing, () {
    test('R03 cancel while unpacking removes only the new pages', () async {
      archive = pack({for (int i = 0; i < 300; i++) '$i.png': png});
      final (_, files) = await download(cancelUnpacking: true);
      expect(files.keys, ['cover.jpg']);
      expect(Directory('${manager.path}/book/.archive').existsSync(), isFalse);
    });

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

    for (final (name, data) in [
      ('cut off', png.sublist(0, 12)),
      ('of an unknown format', [0xff, 0x0a, 1, 2, 3]),
    ]) {
      test('a page that is $name does not complete the download', () async {
        // The zip itself is fine.
        archive = pack({...images, '2.png': data});
        final (finished, files) = await download();
        expect(finished, isFalse);
        // It would fail again, so it is not used anymore.
        expect(files.keys, isNot(contains('temp.zip')));
        expect(files.keys.where((name) => name.endsWith('.png')), isEmpty);
        manager.downloading.clear();
        archive = pack(images);
        expect((await download()).$1, isTrue);
      });
    }

    test('other files are neither pages nor a problem', () async {
      archive = pack({...images, 'info.txt': 'about it'.codeUnits});
      final folder = Directory('${manager.path}/book')..createSync();
      final note = File('${folder.path}/note.txt')..writeAsStringSync('mine');
      // Page 1 of an earlier attempt.
      File('${folder.path}/1.jpg').writeAsBytesSync(png);
      final (finished, files) = await download();
      expect(finished, isTrue);
      expect(note.readAsStringSync(), 'mine');
      expect(
          files.keys,
          unorderedEquals([
            'cover.jpg',
            'note.txt',
            for (int i = 0; i < 5; i++) '$i.png',
          ]));
      expect(pageFiles(folder), hasLength(5));
    });

    test('an archive that is cut off does not complete the download', () async {
      final good = archive;
      archive = good.sublist(0, good.length ~/ 2);
      expect((await download()).$1, isFalse);
      archive = good;
    });
  });
}
