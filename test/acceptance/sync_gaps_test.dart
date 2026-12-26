import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/file_downloader.dart';

import 'sync_harness.dart';

void main() {
  late Directory root;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
  });

  tearDownAll(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Ignore locked handles on teardown.
    }
  });

  group('FileDownloader Content-Range offset and total validation', () {
    test(
        '206 with matching Content-Length but wrong Content-Range offset falls back to single stream without corrupting file',
        () async {
      final data = List<int>.generate(64 * 1024, (i) => (i * 53 + 7) % 251);
      var rangeRequests = 0;
      var plainGetRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = data.length;
          await response.close();
          return;
        }
        final rangeHeader = request.headers.value('range');
        if (rangeHeader != null) {
          rangeRequests++;
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader)!;
          final start = int.parse(m[1]!);
          final end = int.parse(m[2]!);
          final remaining = end - start + 1;
          // Malicious/buggy server returns 206 with the EXACT expected
          // Content-Length, but serves bytes starting from 0 instead of
          // requested `start`, advertising the mismatched Content-Range.
          response.statusCode = 206;
          response.headers
              .set('content-range', 'bytes 0-${remaining - 1}/${data.length}');
          response.contentLength = remaining;
          response.add(data.sublist(0, remaining));
          await response.close();
          return;
        }
        plainGetRequests++;
        response.statusCode = 200;
        response.contentLength = data.length;
        response.add(data);
        await response.close();
      });

      final dir = Directory('${root.path}/gap-range-offset')
        ..createSync(recursive: true);
      final target = File('${dir.path}/archive.zip')
        ..writeAsBytesSync(
          Uint8List(data.length)..setRange(0, 16384, data.sublist(0, 16384)),
        );
      File('${target.path}.download')
          .writeAsStringSync('0-${data.length}-16384');

      await FileDownloader(
              'http://127.0.0.1:${server.port}/a.zip', target.path, null)
          .start()
          .drain<void>();

      expect(rangeRequests, greaterThan(0));
      expect(plainGetRequests, 1);
      expect(target.readAsBytesSync(), data);
      expect(File('${target.path}.download').existsSync(), isFalse);
    });

    test(
        '206 with matching Content-Length and offset but mismatched total size in Content-Range falls back to single stream',
        () async {
      final oldData = List<int>.generate(64 * 1024, (i) => (i * 19 + 3) % 251);
      final newData = List<int>.generate(64 * 1024, (i) => (i * 97 + 5) % 251);
      var plainGetRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = oldData.length;
          await response.close();
          return;
        }
        final rangeHeader = request.headers.value('range');
        if (rangeHeader != null) {
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader)!;
          final start = int.parse(m[1]!);
          final end = int.parse(m[2]!);
          final remaining = end - start + 1;
          // File changed on server: Content-Range reports a different total size.
          response.statusCode = 206;
          response.headers.set(
              'content-range', 'bytes $start-$end/${oldData.length + 4096}');
          response.contentLength = remaining;
          response.add(newData.sublist(start, end + 1));
          await response.close();
          return;
        }
        plainGetRequests++;
        response.statusCode = 200;
        response.contentLength = newData.length;
        response.add(newData);
        await response.close();
      });

      final dir = Directory('${root.path}/gap-range-total')
        ..createSync(recursive: true);
      final target = File('${dir.path}/archive.zip')
        ..writeAsBytesSync(
          Uint8List(oldData.length)
            ..setRange(0, 16384, oldData.sublist(0, 16384)),
        );
      File('${target.path}.download')
          .writeAsStringSync('0-${oldData.length}-16384');

      await FileDownloader(
              'http://127.0.0.1:${server.port}/b.zip', target.path, null)
          .start()
          .drain<void>();

      expect(plainGetRequests, 1);
      expect(target.readAsBytesSync(), newData);
      expect(File('${target.path}.download').existsSync(), isFalse);
    });
  });
}
