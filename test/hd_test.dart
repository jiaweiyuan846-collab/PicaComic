import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/hd/client.dart';
import 'package:pica_comic/hd/library.dart';

class Marks implements HdMarks {
  final digests = <String>{};
  @override
  void add(String digest) {
    beforeAdd?.call();
    digests.add(digest);
  }

  void Function()? beforeAdd;
  @override
  bool contains(String digest) => digests.contains(digest);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late HdLibrary lib;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('pica-hd-test-');
    lib = HdLibrary(Directory('${dir.path}/persistent'),
        Directory('${dir.path}/cache'), () async => 2048 * mib, Marks(),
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
  test('pages that are saved at the same time can both trim the cache',
      () async {
    lib.cache.createSync(recursive: true);
    for (int i = 0; i < 30; i++) {
      File('${lib.cache.path}/${'$i'.padLeft(64, '0')}.hd')
          .writeAsBytesSync(Uint8List(10));
    }
    await Future.wait([for (int i = 0; i < 4; i++) lib.trim()]);
    expect(await lib.size(lib.cache), lessThanOrEqualTo(45));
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
    final low = HdLibrary(lib.base, lib.cache, () async => 64 * mib, Marks());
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
  test('working folder cleanup leaves unrelated files intact', () async {
    final extra = File('${dir.path}/.pica-hd-work/notes')
      ..createSync(recursive: true)
      ..writeAsBytesSync([5]);
    final page = File('${dir.path}/book/0.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync([7]);
    await lib.batch(dir.path, {'a': 'book'}, (data, c) async => Uint8List(5),
        HdCancel(), (_, __, ___, ____) {}, replace: true);
    expect(page.lengthSync(), 5);
    expect(extra.readAsBytesSync(), [5]);
  });

  group('replacing the originals', () {
    final books = {'a': 'first', 'b': 'second'};
    late List<File> pages;
    List<int> contents() => [for (final p in pages) p.readAsBytesSync().first];
    void ignore(int a, int b, int c, String d) {}
    Future<void> replace(HdRequest send, [HdCancel? cancel, HdProgress? p]) =>
        lib.batch(dir.path, books, send, cancel ?? HdCancel(), p ?? ignore,
            replace: true);
    Future<Uint8List> enhance(Uint8List data, HdCancel _) async =>
        Uint8List.fromList([data.first + 100, 1, 2]);

    setUp(() {
      Directory('${dir.path}/first/1').createSync(recursive: true);
      Directory('${dir.path}/second').createSync();
      pages = [
        for (final (i, path) in [
          'first/1/0.png',
          'first/1/1.jpg',
          'second/0.webp',
          'first/cover.jpg'
        ].indexed)
          File('${dir.path}/$path')..writeAsBytesSync([i])
      ];
    });
    tearDown(() {
      expect(Directory('${dir.path}/.pica-hd-work').existsSync(), isFalse);
    });

    test('S05 the digest scan reports progress before sending pages', () async {
      final scanning = <String>[];
      var requested = false;
      await replace((data, c) {
        requested = true;
        return enhance(data, c);
      }, null, (done, total, reused, message) {
        if (!requested && message.contains('核对')) {
          expect((done, reused), (0, 0));
          scanning.add(message);
        }
      });
      expect(scanning.first, contains('0 页'));
      expect(scanning.last, contains('3 页'));
      expect(requested, isTrue);
    });

    test('R09 a later page changed in place is never sent', () async {
      final sent = <int>[];
      await expectLater(replace((data, c) {
        sent.add(data.first);
        final before = pages[1].lastModifiedSync();
        pages[1]..writeAsBytesSync([44])..setLastModifiedSync(before);
        return enhance(data, c);
      }), throwsA(isA<HdError>()));
      expect(sent, [0]);
      expect(pages[1].readAsBytesSync(), [44]);
    });

    test('R10 changing the page while marking prevents the final rename', () async {
      (lib.marks as Marks).beforeAdd = () => pages.first.writeAsBytesSync([77]);
      await expectLater(replace(enhance), throwsA(isA<HdError>()));
      expect(contents(), [77, 1, 2, 3]);
    });

    test('R11 only the page selected by the reader is sent and replaced', () async {
      final old = pages[1]..setLastModifiedSync(DateTime(2020));
      final fresh = File('${dir.path}/first/1/1.png')..writeAsBytesSync([9]);
      final sent = <int>[];
      await replace((data, c) {
        sent.add(data.first);
        return enhance(data, c);
      });
      expect(sent, [0, 9, 2]);
      expect(old.readAsBytesSync(), [1]);
      expect(fresh.readAsBytesSync().first, 109);
    });

    test('a changed source page is not overwritten by a late result', () async {
      await expectLater(replace((data, c) {
        pages.first.writeAsBytesSync([42]);
        return enhance(data, c);
      }), throwsA(isA<HdError>()));
      expect(contents(), [42, 1, 2, 3]);
      expect((lib.marks as Marks).digests, isEmpty);
    });

    test('only numbered image pages are sent for replacement', () async {
      final note = File('${dir.path}/second/1.txt')..writeAsBytesSync([7]);
      final extra = File('${dir.path}/second/1')..writeAsBytesSync([8]);
      final sent = <int>[];
      await replace((data, c) {
        sent.add(data.first);
        return enhance(data, c);
      });
      expect(sent, [0, 1, 2, 8]);
      expect(note.readAsBytesSync(), [7]);
      expect(extra.readAsBytesSync().first, 108);
    });

    test('keeps names, covers and page count, uses no second copy', () async {
      await replace(enhance);
      expect(contents(), [100, 101, 102, 3]);
      expect(Directory('${dir.path}/first/1').listSync(), hasLength(2));
      expect(await lib.size(lib.base), 0);
      expect(await lib.size(lib.cache), 0);
    });
    test('never enhances a replaced page again', () async {
      int calls = 0, reused = 0;
      Future<Uint8List> count(Uint8List data, HdCancel c) {
        calls++;
        return enhance(data, c);
      }

      await replace(count);
      await replace(count, null, (_, __, r, ____) => reused = r);
      expect((calls, reused), (3, 3));
      expect(contents(), [100, 101, 102, 3]);
      final shown = await lib.page(
          'a', pages.first.readAsBytesSync(), null, HdCancel(),
          persist: false);
      expect(shown.bytes.first, 100);
    });
    test('failure or cancel leaves complete pages and can be resumed',
        () async {
      int calls = 0;
      await expectLater(
          replace((data, c) async =>
              ++calls == 2 ? throw const HdUnreachable('lost') : enhance(data, c)),
          throwsA(isA<HdUnreachable>()));
      expect(contents(), [100, 1, 2, 3]);
      final cancel = HdCancel();
      await expectLater(replace((data, c) {
        cancel.cancel();
        return enhance(data, c);
      }, cancel), throwsA(isA<HdError>()));
      expect(contents(), [100, 1, 2, 3]);
      await replace(enhance);
      expect(contents(), [100, 101, 102, 3]);
    });
    test('unsupported pages are skipped and stay untouched', () async {
      String last = '';
      await replace(
          (data, c) async => data.first == 1
              ? throw const HdError('仅支持静态图')
              : enhance(data, c),
          null,
          (_, __, ___, m) => last = m);
      expect(contents(), [100, 1, 102, 3]);
      expect(last, contains('1 页'));
    });
    test('a copy stored earlier is used instead of the computer', () async {
      await lib.batch(dir.path, books, enhance, HdCancel(), ignore);
      expect(contents(), [0, 1, 2, 3]);
      await replace((_, __) => throw StateError('not needed'));
      expect(contents(), [100, 101, 102, 3]);
      expect(await lib.size(lib.base), 0);
    });
  });
  test('unreachable computers are explained by their network', () {
    expect(HdUnreachable.explain('172.25.112.1', ['192.168.0.12']),
        contains('不在同一网段'));
    expect(HdUnreachable.explain('192.168.0.107', ['192.168.0.12']),
        contains('防火墙'));
    expect(HdUnreachable.explain('192.168.0.107', []), contains('防火墙'));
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
          throwsA(isA<HdUnreachable>()));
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
      Future<(int, int)> sizeOf(Uint8List data) async {
        final image = await ui.ImageDescriptor.encoded(
            await ui.ImmutableBuffer.fromUint8List(data));
        return (image.width, image.height);
      }

      expect(await sizeOf(offline.bytes), (1440, 2048));
      await lib.batch(dir.path, books, client.enhance, HdCancel(),
          (_, __, ___, ____) {},
          replace: true);
      final replaced = File('${dir.path}/two/0.png').readAsBytesSync();
      expect(await sizeOf(replaced), (1440, 2048));
      // JPEG, although older versions of the computer program return PNG.
      expect(replaced.sublist(0, 2), client.compact ? [0xff, 0xd8] : [137, 80]);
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
