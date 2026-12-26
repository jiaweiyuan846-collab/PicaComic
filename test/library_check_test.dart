import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:pica_comic/library/fingerprint.dart';
import 'package:pica_comic/library/recycle.dart';
import 'package:pica_comic/library/scan.dart';

BookInput book(String id, {String lang = '中文'}) =>
    (id: id, title: '同名', source: id, language: lang, directory: id);

void main() {
  late Directory root, cache;
  late String path;
  File page(String id, int n) => File('$path/$id/$n.png');
  void make(String id, List<int> seeds, {bool jpeg = false}) {
    Directory('$path/$id').createSync();
    for (final (i, seed) in seeds.indexed) {
      final random = Random(seed);
      final image = img.Image(width: 90, height: 120);
      for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 9; x++) {
          final c = random.nextInt(255);
          img.fillRect(image,
              x1: x * 10,
              y1: y * 15,
              x2: x * 10 + 9,
              y2: y * 15 + 14,
              color: img.ColorRgb8(c, c, c));
        }
      }
      page(id, i).writeAsBytesSync(
          jpeg ? img.encodeJpg(image, quality: 85) : img.encodePng(image));
    }
  }

  Volume scan(String id, {String lang = '中文'}) =>
      scanVolume(path, book(id, lang: lang), cache);
  setUp(() {
    root = Directory.systemTemp.createTempSync('pica-check-');
    path = root.path;
    cache = Directory('$path/cache');
    make('a', [1, 2, 3, 4]);
  });
  tearDown(() => root.deleteSync(recursive: true));
  test(
      'recompressed pages, language differences and insertions are never exact duplicates',
      () {
    make('b', [1, 2, 3, 4], jpeg: true);
    make('c', [1, 9, 2, 3, 4]);
    final a = scan('a'), b = scan('b'), c = scan('c');
    expect(compare(a, b).kind, contains('重压缩'));
    expect(compare(a, scan('b', lang: '日文')).kind, contains('译本'));
    expect(compare(a, c).kind, contains('增删页'));
    expect(
        align(a.pages, c.pages), [(0, 0), (null, 1), (1, 2), (2, 3), (3, 4)]);
    final candidates = Candidates();
    expect(candidates.add(a), isEmpty);
    expect(candidates.add(b).single.identical, isFalse);
    expect(candidates.add(c).first.exact, 4);
  });
  test(
      'shared cover, first page and identical title alone do not produce a match',
      () {
    make('b', [1, 6, 7, 8]);
    for (final id in ['a', 'b']) {
      page('a', 0).copySync('$path/$id/cover.jpg');
    }
    final index = Candidates();
    expect(index.add(scan('a')), isEmpty);
    expect(index.add(scan('b')), isEmpty);
  });
  test('changed resolution and shared short prefix stay advisory', () {
    make('b', [1, 2, 3, 4]);
    final a = scan('a');
    for (int i = 0; i < 4; i++) {
      final file = page('b', i);
      file.writeAsBytesSync(img.encodePng(img.copyResize(
          img.decodePng(file.readAsBytesSync())!,
          width: 180,
          height: 240)));
    }
    expect(compare(a, scan('b')).kind, contains('分辨率'));
    make('c', [1, 2]);
    final candidates = Candidates();
    expect(candidates.add(a), isEmpty);
    expect(candidates.add(scan('c')), isEmpty);
  });
  test('incremental refresh, bad images, missing files and traversal', () {
    final original = scan('a');
    expect(cache.listSync(), hasLength(1));
    page('a', 2).writeAsBytesSync([1, 2, 3]);
    final invalid = scan('a');
    expect(invalid.pages[2].valid, isFalse);
    expect(compare(original, invalid).identical, isFalse);
    expect(compare(invalid, invalid).identical, isFalse);
    expect(invalid.pages.first.same(original.pages.first), isTrue);
    page('a', 2).deleteSync();
    expect(scan('a').unsafe, isTrue);
    expect(() => scan('..'), throwsFormatException);
    expect(() => scan('a/../a'), throwsFormatException);
  });
  test('isolate reports batches, missing volumes and cancellation', () async {
    make('b', [1, 2, 3, 4]);
    make('c', List.generate(15, (i) => i));
    final books = [book('a'), book('b'), book('c'), book('missing')];
    final updates = await scanLibrary(path, books, cache.path).toList();
    expect(updates.last.issue, isNotNull);
    expect(updates.last.pages, 23);
    expect(updates[1].matches.single.identical, isTrue);
    expect(updates.any((u) => u.pages == 20), isTrue);
    final first = await scanLibrary(path, books, null).take(1).toList();
    expect(first.single.books, 1);
  });
  test('no page stays open after a cancellation', () async {
    // Reading takes most of the time with these.
    for (int i = 0; i < 1500; i++) {
      page('a', i).writeAsBytesSync([1, 2, 3]);
    }
    final books = List.filled(20, book('a'));
    for (int round = 0; round < 40; round++) {
      final updates = StreamIterator(scanLibrary(path, books, null));
      expect(await updates.moveNext(), isTrue);
      // At a different moment each time.
      await Future.delayed(Duration(milliseconds: round % 8));
      await updates.cancel();
      // Not possible while a file in it is open.
      Directory('$path/a').renameSync('$path/moved');
      Directory('$path/moved').renameSync('$path/a');
    }
  }, skip: !Platform.isWindows);
  group('recycle', () {
    late Database db;
    late RecycleBin bin;
    bool busy = false;
    setUp(() {
      if (Platform.isWindows) {
        open.overrideFor(OperatingSystem.windows,
            () => DynamicLibrary.open('winsqlite3.dll'));
      }
      db = sqlite3.openInMemory();
      db.execute(
          'CREATE TABLE download(id TEXT PRIMARY KEY,title,subtitle,time,directory,size,json)');
      db.execute("CREATE TABLE metadata(favorites,tags,progress)");
      db.execute("INSERT INTO metadata VALUES(1,'tag',34)");
      make('b', [1, 2, 3, 4]);
      for (final id in ['a', 'b']) {
        db.execute(
            "INSERT INTO download VALUES(?,'title','author',42,?,9,'original')",
            [id, id]);
      }
      busy = false;
      bin = RecycleBin(db, path, (s) => s, () => busy);
    });
    tearDown(() => db.dispose());
    test(
        'undo survives reopening and preserves complete row, favorites, tags, progress and files',
        () {
      bin.move(scan('a'), scan('b'));
      expect(page('b', 0).existsSync(), isFalse);
      expect(db.select('SELECT * FROM download'), hasLength(1));
      final reopened = RecycleBin(db, path, (s) => s, () => false);
      final token = reopened.entries.single['token'];
      Directory('$path/b').createSync();
      expect(() => reopened.undo(token), throwsStateError);
      Directory('$path/b').deleteSync();
      reopened.undo(token);
      expect(reopened.entries, isEmpty);
      expect(db.select("SELECT * FROM download WHERE id='b'").single.values,
          ['b', 'title', 'author', 42, 'b', 9, 'original']);
      expect(db.select('SELECT * FROM metadata').single.values, [1, 'tag', 34]);
      expect(compare(scan('a'), scan('b')).identical, isTrue);
    });
    test('queue, stale scan and different content block moves', () {
      final a = scan('a'), b = scan('b');
      busy = true;
      expect(() => bin.move(a, b), throwsStateError);
      busy = false;
      page('b', 0).writeAsBytesSync([]);
      expect(() => bin.move(a, b), throwsStateError);
      expect(() => bin.move(a, scan('b')), throwsStateError);
      expect(bin.entries, isEmpty);
    });
    test('purge requires a surviving exact keeper and an active confirmation',
        () async {
      bin.move(scan('a'), scan('b'));
      final token = bin.entries.single['token'];
      await bin.purge(token, () => false);
      expect(bin.entries, hasLength(1));
      final data = page('a', 0).readAsBytesSync();
      page('a', 0).writeAsBytesSync([1, 2, 3]);
      await expectLater(bin.purge(token, () => true), throwsStateError);
      expect(bin.entries, hasLength(1));
      page('a', 0).writeAsBytesSync(data);
      await bin.purge(token, () => true);
      expect(bin.entries, isEmpty);
      expect(scan('a').complete, isTrue);
      expect(db.select('SELECT * FROM metadata').single.values, [1, 'tag', 34]);
    });
    test('database failure rolls back rename', () {
      db.execute(
          "CREATE TRIGGER reject BEFORE DELETE ON download BEGIN SELECT RAISE(ABORT,'busy'); END");
      expect(() => bin.move(scan('a'), scan('b')),
          throwsA(isA<SqliteException>()));
      expect(bin.entries, isEmpty);
      expect(page('b', 0).existsSync(), isTrue);
      expect(db.select('SELECT * FROM download'), hasLength(2));
    });
  });
}
