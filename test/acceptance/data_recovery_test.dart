import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/hd/client.dart';
import 'package:pica_comic/hd/library.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/export_space.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/ios_files_backup.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sync_harness.dart';

class _Marks implements HdMarks {
  final added = <String>[];
  @override
  bool contains(String digest) => false;
  @override
  void add(String digest) => added.add(digest);
}

void main() {
  final manager = DownloadManager();
  late Directory root;
  late Directory scratch;

  setUpAll(() async {
    root = await initTestApp();
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync();
    appdata.settings[82] = '000000000000';
    await JsEngine().init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  Future<void> openLibrary() async {
    manager.dispose();
    await manager.idle;
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  }

  setUp(() async {
    resetSync();
    appdata.settings[45] = '';
    scratch = root.createTempSync('recovery-');
    await openLibrary();
  });

  tearDown(() async {
    await Webdav.idle;
    manager.dispose();
    await manager.idle;
    await deleteLibraries();
    scratch.deleteSync(recursive: true);
  });

  File page(String folder, [int i = 0]) => File('${manager.path}/$folder/$i.png');

  void record(String name, [String? folder]) {
    folder ??= name;
    page(folder).parent.createSync(recursive: true);
    page(folder).writeAsBytesSync([...png, 0]);
    final db = sqlite3.open('${manager.path}/download.db');
    try {
      final data = jsonEncode({
        'comicSize': 1.0, 'downloadedEps': [0], 'chapters': null,
        'id': 'src-$name', 'name': name, 'subTitle': '', 'tags': [],
        'sourceKey': 'src', 'sourceName': 'Source', 'cover': '', 'comicId': name,
      });
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
          ['src-$name', name, '', 1700000000000, folder, 1.0, data]);
    } finally {
      db.dispose();
    }
  }

  Map<String, dynamic> task(String id, String folder) => {
    'id': 'Ht$id', 'type': 4, 'directory': folder, 'index': 0,
    '_downloadedNum': 0, '_downloadingEp': 0, 'links': {'0': ['page']},
    'comic': HtComicInfo(id, '', folder, 'cat', 1, const {}, '', 'u', '', 0, const []).toJson(),
  };

  Future<String> package(List<Map<String, dynamic>> tasks,
      {bool full = false, bool lower = false, String? source}) async {
    if (full) record('remote');
    final path = await exportDataToFile(true, '${scratch.path}/source.picadata');
    final bytes = await repackZip(scratch, File(path).readAsBytesSync(), (dir) {
      final library = Directory('${dir.path}/download');
      final queue = File('${library.path}/newDownload.json');
      queue.writeAsStringSync(jsonEncode({'downloading': tasks}));
      if (lower) {
        final temp = queue.renameSync('${library.path}/pending');
        temp.renameSync('${library.path}/newdownload.json');
      }
      for (final job in tasks) {
        final folder = job['directory'];
        if (folder != null) {
          File('${library.path}/$folder/0.png')
            ..createSync(recursive: true)
            ..writeAsBytesSync(png);
        }
      }
      if (source != null) {
        File('${dir.path}/comic_source/fixture.js')
          ..createSync(recursive: true)
          ..writeAsStringSync(source);
      }
    });
    File(path).writeAsBytesSync(bytes);
    await openLibrary();
    record('local');
    return path;
  }

  test('R01 lowercase queue never replaces the completed library', () async {
    final path = await package([task('1', 'partial')], lower: true);
    await importBackup(path, manual: true);
    expect(manager.isExists('src-local'), isTrue);
    expect(page('local').readAsBytesSync(), [...png, 0]);
  });

  File queueFile() => File('${manager.path}/newDownload.json');

  test('R02 an incomplete UTF8 character never blocks opening books', () async {
    record('readable');
    manager.dispose();
    await manager.idle;
    final bytes = utf8.encode('{"downloading":[{"title":"新').toList()..removeLast();
    queueFile().writeAsBytesSync(bytes);
    for (var i = 0; i < 2; i++) {
      await manager.init();
      expect(manager.isExists('src-readable'), isTrue);
      manager.dispose();
      await manager.idle;
    }
  });

  test('R02 unreadable queue entries are preserved before saving others', () async {
    manager.dispose();
    await manager.idle;
    final bytes = utf8.encode(jsonEncode({'downloading': [task('11', 'a'), {'type': 66}]}));
    queueFile().writeAsBytesSync(bytes);
    await manager.init();
    expect(manager.isQueued('Ht11'), isTrue);
    manager.isDownloading = true;
    manager.addHtDownload(const HtComicInfo('12', '', 'b', 'cat', 1, {}, '', 'u', '', 0, []));
    await manager.idle;
    expect(Directory(manager.path!).listSync().whereType<File>()
        .where((f) => f.path.endsWith('.bad')).map((f) => f.readAsBytesSync()),
        contains(equals(bytes)));
  });

  test('R02 unlocking before adding a task restores the previous queue', () async {
    manager.dispose();
    await manager.idle;
    queueFile().writeAsStringSync(jsonEncode({'downloading': [task('11', 'a')]}));
    final lock = queueFile().openSync(mode: FileMode.append)
      ..lockSync(FileLock.blockingExclusive);
    try {
      try {
        await manager.init();
      } on FileSystemException {
        // Startup may report a temporary lock.
      }
    } finally {
      lock.closeSync();
    }
    manager.isDownloading = true;
    manager.addHtDownload(const HtComicInfo('12', '', 'b', 'cat', 1, {}, '', 'u', '', 0, []));
    await manager.idle;
    manager.dispose();
    await manager.idle;
    await manager.init();
    expect(manager.downloading.map((d) => d.id), ['Ht11', 'Ht12']);
  }, skip: !Platform.isWindows);

  test('S01 closing with a blocked rename keeps a recoverable queue', () async {
    final blocked = Directory(queueFile().path)..createSync();
    manager.isDownloading = true;
    manager.addHtDownload(const HtComicInfo('12', '', 'b', 'cat', 1, {}, '', 'u', '', 0, []));
    await manager.idle;
    manager.dispose();
    await manager.idle;
    blocked.deleteSync();
    await manager.init();
    expect(manager.isQueued('Ht12'), isTrue);
  });

  test('R03 a stale task cannot remove another book on cancellation', () async {
    record('owned');
    manager.dispose();
    await manager.idle;
    queueFile().writeAsStringSync(jsonEncode({'downloading': [task('33', 'owned')]}));
    await manager.init();
    manager.cancel('Ht33');
    await manager.idle;
    expect(page('owned').readAsBytesSync(), [...png, 0]);
    expect(manager.isExists('src-owned'), isTrue);
  });

  test('R03 a shared folder cannot be assigned to two restored books', () async {
    final path = await package([task('31', 'shared'), task('32', 'shared')]);
    await expectLater(importBackup(path, manual: true), throwsA(anything));
    expect(page('local').readAsBytesSync(), [...png, 0]);
    expect(manager.downloading, isEmpty);
  });

  for (final full in [false, true]) {
    test('R04 queue from a bundled custom source survives reload (full=$full)', () async {
      const source = 'class Fixture extends ComicSource {\n'
          'name = "Fixture"; key = "fixture"; version = "1.0.0";\n'
          'minAppVersion = "1.0.0"; comic = {}; init() {}\n}';
      final job = task('1', 'partial')
        ..['id'] = 'fixture-1'
        ..['type'] = 6
        ..['_downloadEps'] = <int>[]
        ..['comic'] = {
          'title': 'Fixture', 'subTitle': '', 'description': '', 'cover': '',
          'tags': {}, 'sourceKey': 'fixture', 'comicId': '1'
        };
      final file = File('${root.path}/comic_source/fixture.js');
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (file.existsSync()) file.deleteSync();
        await ComicSource.reload();
      });
      final path = await package([job], full: full, source: source);
      expect(ComicSource.find('fixture'), isNull);
      await importBackup(path, manual: true);
      expect(ComicSource.find('fixture'), isNotNull);
      expect(manager.isQueued('fixture-1'), isTrue);
      manager.isDownloading = true;
      manager.addHtDownload(const HtComicInfo('12', '', 'b', 'cat', 1, {}, '', 'u', '', 0, []));
      await manager.idle;
      manager.dispose();
      await manager.init();
      expect(manager.isQueued('fixture-1'), isTrue);
    });
  }

  test('R04 an unreadable task stops full replacement', () async {
    final path = await package([task('2', 'broken')..remove('type')], full: true);
    await expectLater(importBackup(path, manual: true), throwsA(anything));
    expect(manager.isExists('src-local'), isTrue);
    expect(page('local').readAsBytesSync(), [...png, 0]);
  });

  for (final webp in [true, false]) {
    test('R05 a structurally wrapped bad page cannot replace a library (webp=$webp)', () async {
      final bad = webp
          ? <int>[...'RIFF'.codeUnits, 12, 0, 0, 0, ...'WEBPVP8 '.codeUnits, 0, 0, 0, 0]
          : (png.toList()..[42] ^= 1);
      final data = Uint8List.fromList(bad);
      expect(await canDecode(data), isFalse);
      final path = await package([], full: true);
      final bytes = await repackZip(scratch, File(path).readAsBytesSync(), (dir) {
        File('${dir.path}/download/remote/0.png').writeAsBytesSync(data);
      });
      File(path).writeAsBytesSync(bytes);
      await expectLater(importBackup(path, manual: true), throwsA(anything));
      expect(page('local').readAsBytesSync(), [...png, 0]);
      expect(await isUsableImage(data), isFalse);
    });
  }

  Uint8List tiffPage() {
    // Synthetic 32 x 32 YUV410P TIFF, generated and decoded by FFmpeg.
    // Some platform codecs cannot read the subsampled color planes.
    return base64Decode(
        'SUkqANkBAAB4nK3Tz0sCQRQH8H9hzl5CikDCwuiQUNFNkgjmIpWQGV4alC5mRK2Zq9AviImg'
        'sg5eJNpL1KFTQXipNKIGIooiOtRl/ol4u1nPt9e+8F08rOxn3+xjrDnGBm+ONamkEyGFk4Kp'
        'lFI+lGMDrgqF5+FOKaFOUkkLhXPLKvVpkkKGcPRSDu7k6J+7I4Lkse4j+VpQJJ6iJOnogbfD'
        'rxqrNxwMyrTOFcEAv+xqrc1Zi+TQSz1319Tzvkg93gL1dAfJ5Pn4m/Nk1ijLrtsy1HyGeirt'
        'Ls/V/3iiL+R0WHaNesy0az5t1HN/Qz0fBvW0uM6rq5d6xtye1V/Lz5kZBvXs+6mnek49T2nq'
        '8RvUM9hPPYln/OXaX6/kIl/CDT2c1moXuK3mSWVvCzcY2jkoV3AzHkvOx3HPOocCgQHc15lw'
        'ZGoat3abiEUjuJufYMATS5XBgDdh+BIM9vbaGyxFdhkMeD7VCTDg+YSTYPibjhBzo2CA7W3k'
        'KA4GvO8r299bQyXWCAAIAAgASAAAAAEAAABIAAAAAQAAAExhdmM2My4xLjEwMgAPAAAAAQAA'
        'AOsAAAABAAAAgAAAAAEAAADwAAAAAQAAAIAAAAABAAAA8AAAAAEAAAAQAP4ABAABAAAAAAAA'
        'AAABBAABAAAAIAAAAAEBBAABAAAAIAAAAAIBAwADAAAAhgEAAAMBAwABAAAAsoAAAAYBAwAB'
        'AAAABgAAABEBBAABAAAACAAAABUBAwABAAAAAwAAABYBBAABAAAAIAAAABcBBAABAAAAfgEA'
        'ABoBBQABAAAAjAEAABsBBQABAAAAlAEAACgBAwABAAAAAgAAADEBAgANAAAAnAEAABICAwAC'
        'AAAABAAEABQCBQAGAAAAqQEAAAAAAAA=');
  }

  test('R05 legacy TIFF pages survive a full backup and restore', () async {
    record('legacy');
    final bytes = tiffPage();
    expect(isWholeImage(bytes), isTrue);
    final file = page('legacy').renameSync('${manager.path}/legacy/0.tiff');
    file.writeAsBytesSync(bytes);
    final out = await exportDataToFile(true, '${scratch.path}/tiff.picadata');
    if (!await canDecode(bytes)) expect(exportMessage, isNotEmpty);
    await openLibrary();
    final notices = <String>[];
    await importBackup(out, manual: true, onNotice: notices.add);
    if (!await canDecode(bytes)) expect(notices, isNotEmpty);
    expect(File('${manager.path}/legacy/0.tiff').readAsBytesSync(), bytes);
  });

  test('R06 unknown length does not let a shorter book replace the old backup', () async {
    record('unknown');
    page('unknown', 1).writeAsBytesSync([...png, 1]);
    final out = await exportDataToFile(true, '${scratch.path}/old.picadata');
    final original = File(out).readAsBytesSync();
    page('unknown', 1).deleteSync();
    final saved = await exportDataToFile(true, out);
    expect(saved, isNot(out));
    expect(File(out).readAsBytesSync(), original);
    expect(exportMessage, contains(File(saved).uri.pathSegments.last));
    await openLibrary();
    await importBackup(out, manual: true);
    expect(page('unknown', 1).readAsBytesSync(), [...png, 1]);
    await importBackup(saved, manual: true);
    expect(page('unknown').readAsBytesSync(), [...png, 0]);
  });

  test('R06 full export never unpacks a second copy of the pages', () async {
    record('stream');
    for (int i = 1; i < 80; i++) {
      page('stream', i).writeAsBytesSync([...png, i]);
    }
    var extracted = false;
    final timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final staging = Directory('${App.cachePath}/export_staging');
      if (!staging.existsSync()) return;
      for (final job in staging.listSync().whereType<Directory>()) {
        if (File('${job.path}/verify/download/stream/0.png').existsSync()) {
          extracted = true;
        }
      }
    });
    try {
      await exportDataToFile(true, '${scratch.path}/stream.picadata');
    } finally {
      timer.cancel();
    }
    expect(extracted, isFalse);
  });

  test('R06 low free space stops before compression and preserves the old file', () async {
    record('large');
    final out = File('${scratch.path}/old.picadata')..writeAsStringSync('old');
    await expectLater(exportDataToFile(true, out.path, available: (_) async => 1),
        throwsA(predicate((e) => e.toString().contains('预计需要'))));
    expect(exportMessage, contains('当前仅剩'));
    expect(out.readAsStringSync(), 'old');
    expect(File('${out.path}.part').existsSync(), isFalse);
    if (Platform.isWindows) {
      expect(await availableExportBytes(scratch.path), greaterThan(0));
    }
  });

  test('R06 a missing only page cannot replace a good export', () async {
    record('book');
    final path = await exportDataToFile(true, '${scratch.path}/book.picadata');
    final before = File(path).readAsBytesSync();
    page('book').deleteSync();
    await expectLater(exportDataToFile(true, path), throwsA(anything));
    expect(File(path).readAsBytesSync(), before);
  });

  Future<IosBackupProgress> copyBooks() => runIosFilesBackup(
      comics: manager.getAll(), cancelToken: IosBackupCancelToken(), onProgress: (_) {});

  Future<Directory> backupBook() async {
    final backup = await getIosFilesBackupRoot();
    addTearDown(() {
      if (backup.existsSync()) backup.deleteSync(recursive: true);
    });
    record('ios');
    page('ios', 1).writeAsBytesSync([...png, 1]);
    expect((await copyBooks()).copiedComics, 1);
    return Directory('${backup.path}/ios');
  }

  test('S04 Files reports only verified pages until the book is published', () async {
    final folder = await backupBook();
    File('${manager.path}/ios/cover.jpg').writeAsBytesSync(png);
    page('ios', 1).writeAsBytesSync([...png, 88]);
    final verified = <int>[];
    final result = await runIosFilesBackup(
      comics: manager.getAll(),
      cancelToken: IosBackupCancelToken(),
      onProgress: (progress) {
        if (progress.completedComics != 0 || progress.verifiedPages == 0) return;
        verified.add(progress.verifiedPages);
        expect(progress.copiedFiles, 0);
        expect(progress.skippedFiles, 0);
        expect(File('${folder.path}/1.png').readAsBytesSync(), [...png, 1]);
      },
    );
    expect(verified, containsAllInOrder([1, 2]));
    expect(verified, everyElement(lessThanOrEqualTo(2)));
    expect(result.copiedComics, 1);
    expect(File('${folder.path}/1.png').readAsBytesSync(), [...png, 88]);
  });

  test('R23 bad TIFF deflate data cannot overwrite a good Files page', () async {
    final folder = await backupBook();
    final good = tiffPage();
    final source = page('ios').renameSync('${manager.path}/ios/0.tiff');
    source.writeAsBytesSync(good);
    expect((await copyBooks()).copiedComics, 1);
    final copy = File('${folder.path}/0.tiff');
    expect(copy.readAsBytesSync(), good);

    final broken = tiffPage()..[8] ^= 1;
    source.writeAsBytesSync(broken);
    final result = await copyBooks();
    expect(copy.readAsBytesSync(), good);
    expect(result.failedComics, 1);
    expect(await inspectBackupImage(broken), BackupImage.damaged);
  });

  test('R19 broken signatures and short files are damaged, not unsupported', () async {
    for (final bytes in [
      [1, 2],
      png.toList()..[0] ^= 1,
      [...'II'.codeUnits, 42, 0, 0, 0, 0, 0],
      [0, 0, 0, 16, ...'ftypavif'.codeUnits, 0, 0, 0, 0],
      [0, 0, 0, 16, ...'ftypabcd'.codeUnits, 0, 0, 0, 0],
      [
        0, 0, 0, 16, ...'ftypavif'.codeUnits, 0, 0, 0, 0,
        0, 0, 0, 24, ...'meta'.codeUnits, ...List.filled(16, 0),
        0, 0, 0, 16, ...'mdat'.codeUnits, ...List.filled(8, 0),
      ],
    ]) {
      final data = Uint8List.fromList(bytes);
      expect(await canDecode(data), isFalse);
      expect(await inspectBackupImage(data), BackupImage.damaged);
    }
  });

  test('R19 a bad PNG signature cannot replace a Files page', () async {
    final folder = await backupBook();
    final before = snapshotDir(folder);
    page('ios').writeAsBytesSync([...png, 0]..[0] ^= 1);
    final result = await copyBooks();
    expect(result.failedComics, 1);
    expectDirBytesEqual(folder, before);
  });

  test('R19 a two-byte cover cannot replace a good Files cover', () async {
    final folder = await backupBook();
    final cover = File('${folder.path}/cover.jpg')..writeAsBytesSync(png);
    File('${manager.path}/ios/cover.jpg').writeAsBytesSync([1, 2]);
    page('ios', 1).writeAsBytesSync([...png, 77]);
    final result = await copyBooks();
    expect(result.copiedComics, 1);
    expect(result.errorMessage, isNotEmpty);
    expect(cover.readAsBytesSync(), png);
    expect(File('${folder.path}/1.png').readAsBytesSync(), [...png, 77]);
  });

  test('R07 damaged attachments preserve good copies and allow new pages', () async {
    final folder = await backupBook();
    final cover = File('${folder.path}/cover.jpg')..writeAsBytesSync(png);
    final extra = File('${folder.path}/0.jpg')..writeAsBytesSync(png);
    for (final name in ['cover.jpg', '0.jpg']) {
      File('${manager.path}/ios/$name')
        ..writeAsBytesSync(png.take(12).toList())
        ..setLastModifiedSync(DateTime(2000));
    }
    page('ios', 1).writeAsBytesSync([...png, 77]);
    final result = await copyBooks();
    expect(result.copiedComics, 1);
    expect(result.errorMessage, isNotEmpty);
    expect(cover.readAsBytesSync(), png);
    expect(extra.readAsBytesSync(), png);
    expect(File('${folder.path}/1.png').readAsBytesSync(), [...png, 77]);
  });

  test('R07 same-size damaged source cannot overwrite a good Files page', () async {
    final folder = await backupBook();
    final before = snapshotDir(folder);
    page('ios').writeAsBytesSync([...png, 0]..[42] ^= 1);
    await copyBooks();
    expectDirBytesEqual(folder, before);
  });

  test('R07 broken images never count as backed up', () async {
    await backupBook();
    page('ios').writeAsBytesSync(List.filled(png.length + 1, 0));
    expect((await copyBooks()).failedComics, 1);
  });

  test('R08 locked second page leaves the entire previous backup intact', () async {
    final folder = await backupBook();
    final before = snapshotDir(folder);
    page('ios').writeAsBytesSync([...png, 8]);
    final lock = page('ios', 1).openSync(mode: FileMode.append)
      ..lockSync(FileLock.blockingExclusive);
    try {
      await copyBooks();
      expectDirBytesEqual(folder, before);
    } finally {
      lock.closeSync();
    }
  }, skip: !Platform.isWindows);

  test('S02 in-flight download files are not sent to Files', () async {
    final folder = await backupBook();
    for (final name in ['temp.zip', 'temp.zip.download', 'cover.jpg.tmp']) {
      File('${manager.path}/ios/$name').writeAsBytesSync([1]);
    }
    final before = snapshotDir(folder);
    await copyBooks();
    expectDirBytesEqual(folder, before);
  });

  for (final switchRoot in [false, true]) {
    test('R09 replacing the book with identical first page stops HD (switchRoot=$switchRoot)', () async {
      record('original', 'shared');
      page('shared', 1).writeAsBytesSync([...png, 1]);
      final first = page('shared');
      final second = page('shared', 1);
      final marks = _Marks();
      final lib = HdLibrary(scratch, scratch, () async => 1024 * mib, marks);
      final sent = <int>[];
      await expectLater(lib.batch(manager.path!, {'src-original': 'shared'},
          (bytes, _) async {
        sent.add(bytes.last);
        if (sent.length == 1) {
          if (switchRoot) {
            await openLibrary();
          } else {
            final db = sqlite3.open('${manager.path}/download.db');
            db.execute('DELETE FROM download');
            db.dispose();
          }
          record('replacement', 'shared');
          page('shared', 1).writeAsBytesSync([...png, 44]);
        }
        return Uint8List.fromList([...png, 55]);
      }, HdCancel(), (_, __, ___, ____) {}, replace: true), throwsA(isA<HdError>()));
      expect(sent, [0]);
      expect(first.readAsBytesSync(), [...png, 0]);
      expect(second.readAsBytesSync(), [...png, switchRoot ? 1 : 44]);
      expect(marks.added, isEmpty);
    });
  }

  test('R09 HD size completion cannot resurrect a removed book', () async {
    record('gone');
    final pending = manager.pagesReplaced(['src-gone']);
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute("DELETE FROM download WHERE id = 'src-gone'");
    db.dispose();
    await pending;
    expect(manager.isExists('src-gone'), isFalse);
  });

  test('R09 HD size completion cannot redirect a replacement book', () async {
    record('same', 'old');
    final pending = manager.pagesReplaced(['src-same']);
    page('new').parent.createSync();
    page('new').writeAsBytesSync([...png, 1]);
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute("UPDATE download SET directory='new' WHERE id='src-same'");
    db.dispose();
    await pending;
    expect(manager.getDirectory('src-same'), 'new');
    expect(manager.getImage('src-same', 0, 0).readAsBytesSync(), [...png, 1]);
  });

  test('R09 a batch cannot update the same id in another library', () async {
    record('same', 'first');
    expect(manager.getDirectory('src-same'), 'first');
    final finish = manager.preparePagesReplaced(['src-same']);
    await openLibrary();
    record('same', 'second');
    await finish();
    expect(manager.getDirectory('src-same'), 'second');
    expect((await manager.getComicOrNull('src-same'))!.comicSize, 1.0);
  });
}
