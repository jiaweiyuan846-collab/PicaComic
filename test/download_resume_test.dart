import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/file_downloader.dart';
import 'package:pica_comic/tools/file_type.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/page_files.dart';

import 'fake_webdav.dart';

/// An unfinished download whose saved progress is ahead of its files.
class _Resume extends DownloadingItem {
  final requests = <String>[];
  final Completer<bool> result;
  final Uint8List Function(String link, int attempt) load;
  final void Function()? onRetry;

  _Resume(
      {Completer<bool>? result,
      Uint8List Function(String link, int attempt)? load,
      void Function()? onRetry,
      Map<String, List<String>>? links,
      bool chapters = true})
      : this._(result ?? Completer(), load ?? ((_, __) => png), onRetry, links,
            chapters);

  _Resume._(this.result, this.load, this.onRetry,
      Map<String, List<String>>? links, bool chapters)
      : super.fromMap({
          'id': 'test',
          'type': (chapters ? DownloadType.picacg : DownloadType.hitomi).index,
          'directory': 'test',
          '_downloadedNum': chapters ? 3 : 1,
          '_downloadingEp': chapters ? 1 : 0,
          'index': 1,
          'finishedTasks': ['21', '01'],
          'links': links ??
              {
                if (chapters) '1': ['a', 'b'],
                (chapters ? '2' : '0'): ['c', 'd'],
              },
        }, () => result.complete(true), null, null);

  @override
  Future<void> retry() async =>
      onRetry == null ? result.complete(false) : onRetry!();
  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    requests.add(link);
    final attempt = requests.where((r) => r == link).length;
    yield DownloadProgress(1, 1, link, '', load(link, attempt));
  }

  @override
  Future<void> downloadCover() async {}
  @override
  String get title => 'test';
  @override
  String get cover => '';
  @override
  Map<String, dynamic> toMap() => toBaseMap();
  @override
  Future<Map<int, List<String>>> getLinks() => throw UnimplementedError();
  @override
  DownloadedItem toDownloadedItem() => throw UnimplementedError();
}

void main() {
  late Directory root;
  final manager = DownloadManager();

  setUpAll(() async => root = await initTestApp());
  setUp(() async {
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });
  tearDown(() async {
    manager.dispose();
    await deleteLibraries();
  });
  tearDownAll(() => root.deleteSync(recursive: true));

  File page(DownloadingItem task, String name, [List<int>? data]) =>
      File('${task.path}/$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync(data ?? png);

  test('a sync leaves the live download queue and its pages intact', () async {
    final task = _Resume();
    manager.downloading.add(task);
    final file = page(task, '1/1.png');
    Directory('${root.path}/dataTemp').createSync();
    expect(await importData('${root.path}/missing.picadata'), isFalse);
    // The files were deleted asynchronously.
    await manager.idle;
    expect(manager.downloading.single, same(task));
    expect(file.readAsBytesSync(), png);
  });

  test('releasing the manager for a manual import keeps unfinished pages',
      () async {
    final task = _Resume();
    manager.downloading.add(task);
    manager.isDownloading = true;
    final file = page(task, '1/1.png');
    manager.dispose();
    await manager.idle;
    expect(file.readAsBytesSync(), png);
    expect(manager.isDownloading, isFalse);
  });

  test('canceling a download still deletes its pages', () async {
    final task = _Resume();
    manager.downloading.add(task);
    final file = page(task, '1/1.png');
    task.trackCreatedFile(file);
    manager.cancel('test');
    await manager.idle;
    expect(file.existsSync(), isFalse);
    expect(manager.downloading, isEmpty);
  });

  test('resuming repairs earlier chapters and pages behind the cursor',
      () async {
    final task = _Resume();
    final kept = page(task, '1/1.png', [...png, 0]);
    // Left by writes that were cut off.
    page(task, '2/0.jpg', []);
    page(task, '2/.1-123.part');
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isTrue);
    expect(task.requests, unorderedEquals(['a', 'c', 'd']));
    expect(task.downloadedPages, 4);
    expect(kept.readAsBytesSync(), [...png, 0]);
    for (final name in ['1/0', '2/0', '2/1']) {
      expect(File('${task.path}/$name.png').readAsBytesSync(), png);
    }
    // The reader counts the files of a chapter.
    expect(Directory('${task.path}/2').listSync(), hasLength(2));
  });

  test('pages are found by their number, other files are not touched', () {
    final dir = createLibrary();
    File add(String name, [int length = 1]) =>
        File('${dir.path}/$name')..writeAsBytesSync(List.filled(length, 1));
    final names = [
      '0.JPG', '1.', '2.png', '2.jpg', '3.part', '.4-1.part', '4.txt', //
      'cover.jpg', '05.png', '6.png.tmp', 'info.json',
    ];
    names.forEach(add);
    add('2.webp', 0);
    File('${dir.path}/2.png').setLastModifiedSync(DateTime(2020));
    final pages = pageFiles(dir);
    expect(pages.keys, unorderedEquals([0, 1, 2]));
    // The newest one that has any data.
    expect(pages[2]!.path, endsWith('2.jpg'));
    expect(dir.listSync(), hasLength(names.length + 1));
  });

  test('a complete download is not requested again', () async {
    final task = _Resume(chapters: false);
    page(task, '0.webp');
    // The type of an image can be unknown.
    page(task, '1.');
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isTrue);
    expect(task.requests, isEmpty);
  });

  test('an empty image cannot complete a download', () async {
    final task = _Resume(chapters: false, load: (_, __) => Uint8List(0));
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isFalse);
  });

  group('pages that were cut off', () {
    final source = img.Image(width: 256, height: 256);
    for (final pixel in source) {
      pixel.setRgb(pixel.x * 37 % 256, pixel.y * 91 % 256, pixel.x ^ pixel.y);
    }
    final whole = img.encodeJpg(source);
    final cut = Uint8List.sublistView(whole, 0, 5000);

    test('are downloaded again when resuming', () async {
      final task = _Resume(chapters: false);
      final damaged = page(task, '0.jpg', cut);
      page(task, '1.jpg', whole);
      final unknown = page(task, '1.part', [1]);
      manager.downloading.add(task);
      task.start();
      // The damaged page is better than none until there is a new one.
      expect(damaged.existsSync(), isTrue);
      expect(await task.result.future, isTrue);
      expect(task.requests, ['c']);
      expect(damaged.existsSync(), isFalse);
      expect(File('${task.path}/0.png').readAsBytesSync(), png);
      expect(unknown.existsSync(), isTrue);
    });

    test('do not complete a download', () async {
      final task = _Resume(chapters: false, load: (_, __) => cut);
      manager.downloading.add(task);
      task.start();
      expect(await task.result.future, isFalse);
      expect(
          Directory(manager.path!)
              .listSync(recursive: true)
              .where((e) => e.path.contains('test') && e is File),
          isEmpty);
    });

    for (final (name, data) in [
      ('a JPEG', cut),
      ('a PNG', Uint8List.sublistView(png, 0, 12)),
    ]) {
      test('are refused when the server always sends the same, $name',
          () async {
        var failures = 0;
        late _Resume task;
        task = _Resume(
            chapters: false,
            load: (_, __) => data,
            onRetry: () {
              ++failures == 4 ? task.result.complete(false) : task.start();
            });
        manager.downloading.add(task);
        task.start();
        expect(await task.result.future, isFalse);
        expect(failures, 4);
        final folder = Directory(task.path);
        expect(folder.existsSync() ? pageFiles(folder) : const {}, isEmpty);
      });
    }

    test('of an unknown format count if they can be shown', () async {
      // One pixel, without the size of the file in the header.
      final bitmap = Uint8List.fromList([
        ...[0x42, 0x4d, 0, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0],
        ...[40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 24, 0],
        ...[0, 0, 0, 0, 4, 0, 0, 0, ...List.filled(16, 0)],
        ...[1, 2, 3, 0],
      ]);
      expect(isWholeImage(bitmap), isNull);
      final task = _Resume(
          chapters: false, load: (link, _) => link == 'c' ? bitmap : png);
      final damaged = page(task, '1.jxl', [0xff, 0x0a, 1, 2, 3]);
      manager.downloading.add(task);
      task.start();
      expect(await task.result.future, isTrue);
      expect(task.requests, unorderedEquals(['c', 'd']));
      expect(damaged.existsSync(), isFalse);
      expect(File('${task.path}/0.bmp').readAsBytesSync(), bitmap);
    });

    test('something that is not an image is refused', () async {
      final task = _Resume(
          chapters: false,
          load: (_, __) => Uint8List.fromList('<html></html>'.codeUnits));
      manager.downloading.add(task);
      task.start();
      expect(await task.result.future, isFalse);
      expect(
          Directory(manager.path!)
              .listSync(recursive: true)
              .where((e) => e.path.contains('test') && e is File),
          isEmpty);
    });

    test('headers and trailers alone are not complete pages', () {
      final empty = [
        [0xff, 0xd8, 0xff, 0xd9],
        [...png.take(33), ...png.skip(png.length - 12)],
        [...'GIF89a'.codeUnits, 1, 0, 1, 0, 0, 0, 0, 0x3b],
        [...'RIFF'.codeUnits, 4, 0, 0, 0, ...'WEBP'.codeUnits],
      ];
      expect(empty.map((data) => isWholeImage(Uint8List.fromList(data))),
          everyElement(isFalse));
    });

    test('formats', () {
      final view = [0, 0, 0, 16, ...'ftypavif'.codeUnits, 0, 0, 0, 0];
      final avif =
          Uint8List.fromList([...view, 0, 0, 0, 12, 0, 0, 0, 0, 1, 2, 3, 4]);
      final webp = Uint8List.fromList([
        ...'RIFF'.codeUnits,
        12,
        0,
        0,
        0,
        ...'WEBPVP8 '.codeUnits,
        1,
        2,
        3,
        4
      ]);
      final picture = img.Image(width: 64, height: 64);
      for (final pixel in picture) {
        pixel.setRgb(pixel.x * 37 % 256, pixel.y * 91 % 256, pixel.x ^ pixel.y);
      }
      final gif = img.encodeGif(picture);
      final bmp = img.encodeBmp(picture);
      final tiff = Uint8List.fromList([
        ...[0x49, 0x49, 0x2a, 0, 8, 0, 0, 0],
        ...[2, 0], // where the image data is, and its size
        ...[0x11, 1, 4, 0, 1, 0, 0, 0, 38, 0, 0, 0],
        ...[0x17, 1, 4, 0, 1, 0, 0, 0, 4, 0, 0, 0],
        ...[0, 0, 0, 0],
        ...[1, 2, 3, 4],
      ]);
      expect(detectFileType(bmp).ext, '.bmp');
      final jpg = img.encodeJpg(picture);
      // Some encoders leave out the end marker.
      expect(isWholeImage(Uint8List.sublistView(jpg, 0, jpg.length - 2)),
          isTrue);
      expect(isWholeImage(Uint8List.sublistView(jpg, 0, jpg.length * 2 ~/ 3)),
          isFalse);
      expect(isWholeImage(Uint8List.sublistView(gif, 0, gif.length - 1)),
          isNull);
      expect(isWholeImage(Uint8List.fromList('text'.codeUnits)), isNull);
      for (final image in [png, avif, webp, gif, bmp, tiff, whole]) {
        expect(isWholeImage(image), isTrue);
        expect(isWholeImage(Uint8List.sublistView(image, 0, image.length - 3)),
            isFalse);
      }
    });
  });

  test('a chapter without pages does not complete a download', () async {
    final task = _Resume(links: {
      '1': ['a'],
      '2': []
    });
    page(task, '1/0.png');
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isFalse);
    // They are requested again by the next attempt.
    expect(task.links, isNull);
  });

  test('a page that disappears while downloading is reported', () async {
    late _Resume task;
    task = _Resume(load: (link, _) {
      if (link == 'd') File('${task.path}/1/0.png').deleteSync();
      return png;
    });
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isFalse);
  });

  test('a prefetched page that failed once does not stop the download',
      () async {
    final task = _Resume(
        chapters: false,
        load: (link, attempt) =>
            link == 'd' && attempt == 1 ? throw Exception('flaky') : png);
    manager.downloading.add(task);
    task.start();
    expect(await task.result.future, isTrue);
    expect(task.requests, ['c', 'd', 'd']);
  });

  // The second one was allocated, but the data was never written.
  for (final (state, bytes) in [('was lost', null), ('is empty', 3000)]) {
    test('an archive whose file $state is downloaded from the start', () async {
      HttpOverrides.global = null;
      final data = List.generate(3000, (i) => i % 251);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = data.length;
        } else {
          final range = RegExp(r'bytes=(\d+)-(\d+)')
              .firstMatch(request.headers.value('range')!)!;
          response.statusCode = 206;
          response.add(
              data.sublist(int.parse(range[1]!), int.parse(range[2]!) + 1));
        }
        await response.close();
      });
      final file = File('${root.path}/archive/temp.zip');
      File('${file.path}.download')
        ..createSync(recursive: true)
        ..writeAsStringSync('0-3000-2000');
      if (bytes != null) file.writeAsBytesSync(Uint8List(bytes));
      await FileDownloader('http://127.0.0.1:${server.port}', file.path, null)
          .start()
          .drain();
      expect(file.readAsBytesSync(), data);
    });
  }
}
