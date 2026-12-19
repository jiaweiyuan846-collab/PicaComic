import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/hd/client.dart';
import 'package:pica_comic/hd/library.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late HdLibrary lib;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('pica-hd-test-');
    lib = HdLibrary(Directory('${dir.path}/persistent'),
        Directory('${dir.path}/cache'), () async => 2048 * mib,
        limit: 45);
  });
  tearDown(() => dir.deleteSync(recursive: true));
  test(
      'Private literal addresses only, no hostnames, public addresses or paths',
      () {
    final code = base64Url.encode(List.filled(32, 0)).replaceAll('=', '');
    for (final addr in [
      'example.com',
      '8.8.8.8',
      '172.32.0.1',
      '10.0.0.1/../',
      '::1',
      '0.0.0.0'
    ]) {
      expect(() => HdClient.parse('$addr:9000:$code'), throwsA(isA<HdError>()));
    }
    expect(HdClient.parse('192.168.1.42:9000:$code').port, 9000);
    expect(() => HdClient.parse('10.0.0.1:9000:bad'), throwsA(isA<HdError>()));
  });
  test('jump cancels stale page and runs current before two prefetches',
      () async {
    final queue = HdWindow();
    final pending = Completer<Uint8List>();
    final order = <int>[];
    late HdCancel stale;
    final old = queue.focus(1, 0, 20, (i, c) {
      stale = c;
      return pending.future;
    }, () {});
    await queue.focus(1, 12, 20, (i, c) async {
      order.add(i);
      return Uint8List(1);
    }, () {});
    expect(stale.stopped, isTrue);
    pending.complete(Uint8List(1));
    await old;
    expect(order, [12, 13, 14]);
    expect(queue.ready.keys, order);
    await queue.focus(1, 13, 20, (i, c) async {
      order.add(i);
      throw const SocketException('no connection');
    }, () {});
    expect(order, [12, 13, 14, 15]);
    expect(queue.ready.keys, [13, 14]);
    queue.reset();
    expect(queue.ready, isEmpty);
  });
  test('cache cap, promote, corruption rejection, free space and clearing',
      () async {
    final a = Uint8List.fromList([1]), b = Uint8List.fromList([2]);
    final cancel = HdCancel();
    Future<Uint8List> send(Uint8List original, HdCancel _) async =>
        Uint8List(10);
    await lib.page('id', a, send, cancel, persist: false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await lib.page('id', b, send, cancel, persist: false);
    expect(await lib.size(lib.cache), 42);
    expect(
        (await lib.page('id', b, null, cancel, persist: true)).reused, isTrue);
    await lib.clear(lib.cache);
    expect(await lib.size(lib.cache), 0);
    final save = lib.folder('id').listSync().single as File;
    save.writeAsBytesSync(List.filled(42, 0));
    await expectLater(lib.page('id', b, null, cancel, persist: true),
        throwsA(isA<HdError>()));
    await lib.clear(lib.folder('id'));
    expect(await lib.size(lib.base), 0);
    final low = HdLibrary(lib.base, lib.cache, () async => 64 * mib);
    await expectLater(low.page('id', a, send, cancel, persist: true),
        throwsA(isA<HdError>()));
  });
  test(
      'batch cancellation, reconnection, multiple books and originals untouched',
      () async {
    Directory('${dir.path}/first/1').createSync(recursive: true);
    Directory('${dir.path}/second').createSync();
    final paths = [
      'first/1/0.png',
      'first/1/1.jpg',
      'second/0.webp',
      'first/cover.jpg'
    ];
    for (final (i, path) in paths.indexed) {
      File('${dir.path}/$path').writeAsBytesSync([i]);
    }
    final books = {'a': 'first', 'b': 'second'};
    int calls = 0, reused = 0;
    void progress(int n, int total, int cached, String _) {
      reused = cached;
      expect(total, 3);
    }

    Future<Uint8List> send(Uint8List data, HdCancel c) async {
      if (++calls == 2) throw const SocketException('lost');
      return Uint8List(12);
    }

    await expectLater(lib.batch(dir.path, books, send, HdCancel(), progress),
        throwsA(isA<SocketException>()));
    await lib.batch(dir.path, books, send, HdCancel(), progress);
    expect(calls, 4);
    expect(reused, 1);
    await expectLater(
        lib.batch(dir.path, books, send, HdCancel()..cancel(), progress),
        throwsA(isA<HdError>()));
    await expectLater(
        lib.batch(dir.path, {'a': '..'}, send, HdCancel(), progress),
        throwsFormatException);
    await lib.clear(lib.base);
    for (final (i, path) in paths.indexed) {
      expect(File('${dir.path}/$path').readAsBytesSync(), [i]);
    }
  });
  final exe = Platform.environment['PICA_HD_EXE'];
  test(
      'real Windows DirectML loopback with pinned TLS, rejection, batch and offline reading',
      () async {
    final p = await Process.start(exe!, ['--loopback', '0']);
    final stderrText = p.stderr.transform(utf8.decoder).join();
    try {
      final code = await p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 15));
      final client = HdClient.parse(code);
      await client.ping(HdCancel());
      for (final offset in [0, 16]) {
        final bad = HdClient.parse(code);
        bad.ticket[offset] ^= 1;
        await expectLater(bad.ping(HdCancel()), throwsA(anything));
      }
      await expectLater(
          client.exchange(Uint8List(33), HdCancel()), throwsA(anything));
      final badSize = Uint8List.fromList([
        137,
        80,
        78,
        71,
        13,
        10,
        26,
        10,
        0,
        0,
        0,
        13,
        73,
        72,
        68,
        82,
        ...List.filled(17, 255)
      ]);
      await expectLater(
          client.exchange(badSize, HdCancel()), throwsA(anything));
      final root = Platform.environment['PICA_HD_SAMPLE']!;
      final books = {'x': 'one', 'y': 'two'};
      for (final (i, name) in ['tiny', 'sample'].indexed) {
        final dest = Directory('${dir.path}/${books.values.elementAt(i)}')
          ..createSync();
        File('$root/$name.png').copySync('${dest.path}/0.png');
      }
      // Force a real TCP disconnect after one valid result. The next run
      // must find that page on disk and only transmit the second one.
      int sent = 0;
      await expectLater(
          lib.batch(dir.path, books, (bytes, cancel) async {
            if (++sent == 2) {
              // Avoid contacting unrelated listeners. Use a second process that
              // has stopped accepting loopback connections.
              final stopped = await Process.start(exe, ['--loopback', '0']);
              final stale = await stopped.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first;
              stopped.stdin.writeln('stop');
              await stopped.stdin.close();
              await stopped.exitCode;
              return HdClient.parse(stale).enhance(bytes, cancel);
            }
            return client.enhance(bytes, cancel);
          }, HdCancel(), (_, __, ___, ____) {}),
          throwsA(isA<SocketException>()));
      expect(await lib.size(lib.folder('x')), greaterThan(0));
      expect(await lib.size(lib.folder('y')), 0);
      int reused = 0;
      final sw = Stopwatch()..start();
      await lib.batch(dir.path, books, client.enhance, HdCancel(),
          (_, __, hits, ____) {
        reused = hits;
      });
      expect(reused, 1);
      stdout.writeln(
          'GPU resume 1 of 2 pages including TLS, checks, decode and save ${sw.elapsedMilliseconds} ms');
      final input = File('$root/sample.png').readAsBytesSync();
      final offline =
          await lib.page('y', input, null, HdCancel(), persist: false);
      expect(offline.reused, true);
      expect(ByteData.sublistView(offline.bytes).getUint32(16), 1440);
      expect(ByteData.sublistView(offline.bytes).getUint32(20), 2048);
    } finally {
      p.stdin.writeln('stop');
      await p.stdin.close();
      await p.exitCode.timeout(const Duration(seconds: 8), onTimeout: () {
        p.kill();
        return -1;
      });
      stdout.writeln((await stderrText)
          .split('\n')
          .where((line) => line.contains('ms'))
          .join('\n'));
    }
  }, skip: exe == null);
}
