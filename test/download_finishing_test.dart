// A slow computer may take longer than the usual 30 seconds.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/save_image.dart';
import 'package:pica_comic/tools/pdf.dart';
import 'package:sqlite3/sqlite3.dart';

import 'fake_webdav.dart';

/// Only counts how often it is started.
class _CountedDownload extends DownloadingHtComic {
  _CountedDownload(DownloadingHtComic item)
      : super(item.comic, item.onFinish, item.onError, item.updateInfo,
            item.id) {
    directory = item.directory;
    links = item.links;
  }

  int starts = 0;

  @override
  void start() => starts++;
}

class _InterruptedDownload extends DownloadingHtComic {
  _InterruptedDownload(DownloadingHtComic item)
      : super(item.comic, item.onFinish, item.onError, item.updateInfo, item.id) {
    directory = item.directory;
    links = {0: ['first', 'waiting']};
  }

  final waiting = Completer<void>();

  @override
  Stream<DownloadProgress> downloadImage(String link) async* {
    if (link == 'waiting') await waiting.future;
    yield DownloadProgress(1, 1, link, '', png);
  }
}

/// The moment between the last page of a download and its library record.
void main() {
  late Directory root;
  final manager = DownloadManager();

  setUpAll(() async {
    root = await initTestApp();
    SingleInstanceCookieJar('${root.path}/cookies.db');
    Directory('${root.path}/comic_source').createSync(recursive: true);
    appdata.settings[82] = '000000000000';
    try {
      await JsEngine().init();
    } catch (_) {
      // Restoring a backup reloads the sources, there are none.
    }
    await HistoryManager().init();
    await LocalFavoritesManager().init();
  });

  setUp(() async {
    resetSync();
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.settings[22] = createLibrary().path;
    await manager.init();
  });

  tearDown(() async {
    await Webdav.idle;
    manager.dispose();
    await deleteLibraries();
  });

  tearDownAll(() {
    SingleInstanceCookieJar.instance?.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The databases of the app stay open.
    }
  });

  File write(String name) => File('${manager.path}/$name')
    ..createSync(recursive: true)
    ..writeAsBytesSync(png);

  /// Everything of this comic was downloaded, nothing is requested any more.
  DownloadingItem addComic([String id = '201', String folder = 'Finishing']) {
    // Only so that adding it does not start it yet.
    manager.isDownloading = true;
    manager.addHtDownload(
        HtComicInfo(
        id, '', folder, 'cat', 1, const {}, '', 'u', '', 0, const []));
    write('$folder/0.png');
    return manager.downloading.last
      ..directory = folder
      ..links = {
        0: ['page']
      };
  }

  ComicItem series() => ComicItem(
      Profile('u', '', '', 0, 0, 'author', '', false, '', ''),
      'Series', '', '', 'author', '', [], [], 0, 0, false, false, //
      3, 'series', 1, '', ['Ep 1', 'Ep 2', 'Ep 3'], []);

  DownloadingItem addChapter(int ep) {
    manager.isDownloading = true;
    manager.addPicDownload(series(), [ep - 1]);
    write('Series/$ep/0.png');
    return manager.downloading.last
      ..directory = 'Series'
      ..links = {
        ep: ['page']
      };
  }

  Future<List<int>?> chapters() async =>
      (await manager.getComicOrNull('series'))?.downloadedEps;

  Iterable<String> ids(File queue) => [
        for (final item in jsonDecode(queue.readAsStringSync())['downloading'])
          item['id']
      ];

  Iterable<String> savedIds() => ids(File('${manager.path}/newDownload.json'));

  /// Until the last thing that finishing a download does.
  Future<void> settle() async {
    await manager.idle;
    await Future.delayed(Duration.zero);
    await manager.idle;
  }

  /// Continues the only download. It only checks its files.
  Future<void> resume() async {
    manager.start();
    await until(() => manager.downloading.isEmpty && !manager.isDownloading);
  }

  /// Until writing to the library works again.
  void Function() breakLibrary() {
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute('CREATE TRIGGER broken BEFORE INSERT ON download '
        "BEGIN SELECT RAISE(FAIL, 'broken'); END");
    return () {
      db.execute('DROP TRIGGER broken');
      db.dispose();
    };
  }

  test('closing during an unwritable queue flush keeps the new task', () async {
    addComic();
    await settle();
    final block = Directory('${manager.path}/newDownload.json.tmp')..createSync();
    addComic('202', 'Next');
    manager.dispose();
    await settle();
    block.deleteSync();
    await manager.init();
    expect(savedIds(), ['Ht201', 'Ht202']);
    expect(manager.isQueued('Ht202'), isTrue);
  });

  test('a failed queue write is retried before reopening the library', () async {
    addComic();
    await settle();
    final block = Directory('${manager.path}/newDownload.json.tmp')..createSync();
    addComic('202', 'Next');
    await settle();
    expect(savedIds(), ['Ht201']);
    block.deleteSync();
    manager.dispose();
    await manager.init();
    expect(manager.downloading.map((item) => item.id), ['Ht201', 'Ht202']);
    expect(savedIds(), ['Ht201', 'Ht202']);
  });

  test('a failed final queue write prevents a library swap', () async {
    final staged = createLibrary();
    manager.copyIndex(staged);
    final block = Directory('${manager.path}/newDownload.json.tmp')..createSync();
    final task = addComic();
    await settle();
    await expectLater(
        manager.replaceLibrary(staged).then((finish) => finish(false)),
        throwsA(isA<FileSystemException>()));
    expect(manager.downloading.single, same(task));
    block.deleteSync();
    manager.dispose();
    await manager.init();
    expect(manager.isQueued(task.id), isTrue);
  });

  test('queue-only restore refuses to overwrite a local folder', () async {
    addComic();
    await settle();
    final backup = await exportDataToFile(true, '${root.path}/collision.picadata');
    manager.dispose();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    final local = write('Finishing/private.txt')..writeAsBytesSync([9]);
    await expectLater(importBackup(backup, manual: true), throwsA(anything));
    expect(local.readAsBytesSync(), [9]);
    expect(manager.downloading, isEmpty);
  }, skip: zipMissing);

  test('a queue-only backup restores partial pages and keeps local books', () async {
    addComic();
    await settle();
    final backup = await exportDataToFile(true, '${root.path}/queued.picadata');
    manager.dispose();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    addComic('202', 'Local').onFinish!();
    await settle();
    final notices = <String>[];
    await importBackup(backup, manual: true, onNotice: notices.add);
    expect(manager.isQueued('Ht201'), isTrue);
    expect(notices, isEmpty);
    expect(manager.getImage('Ht202', 0, 0).readAsBytesSync(), png);
    manager.dispose();
    await manager.init();
    expect(manager.downloading.single.id, 'Ht201');
    await resume();
    expect(manager.getImage('Ht201', 0, 0).readAsBytesSync(), png);
    expect(manager.total, 2);
  }, skip: zipMissing);

  test('closing immediately after cancellation keeps recorded pages', () async {
    addChapter(1).onFinish!();
    await settle();
    final retry = addChapter(1);
    manager.cancel(retry.id);
    manager.dispose();
    await settle();
    await manager.init();
    expect(await chapters(), [0]);
    expect(manager.getImage('series', 1, 0).readAsBytesSync(), png);
  });

  test('canceling a retry keeps every already recorded chapter', () async {
    addChapter(1).onFinish!();
    await settle();
    final retry = addChapter(1);
    retry.trackCreatedFile(write('Series/2/0.png'));
    retry.links![2] = ['page'];
    manager.cancel(retry.id);
    await settle();
    expect(await chapters(), [0]);
    expect(manager.getImage('series', 1, 0).readAsBytesSync(), png);
    expect(Directory('${manager.path}/Series/2').existsSync(), isFalse);
  });

  for (final first in [true, false]) {
    test('R03 paused files stay owned after restart (first=$first)', () async {
      final task = addComic();
      final old = File('${task.path}/0.png');
      await task.onStart();
      final created = write('Finishing/1.png');
      final changed = write('Finishing/2.png');
      task.trackCreatedFile(created);
      task.trackCreatedFile(changed);
      changed.writeAsBytesSync([...png, 33]);
      if (!first) {
        final other = addChapter(1);
        manager.downloading.removeLast();
        manager.downloading.addFirst(other);
      }
      manager.pause();
      await settle();
      manager.dispose();
      await manager.init();
      expect(manager.isQueued(task.id), isTrue);
      manager.cancel(task.id);
      await settle();
      expect(old.readAsBytesSync(), png);
      expect(changed.readAsBytesSync(), [...png, 33]);
      expect(created.existsSync(), isFalse);
    });
  }

  test('S03 cancellation after interruption at first page removes that page', () async {
    final task = _InterruptedDownload(addComic() as DownloadingHtComic);
    final page = File('${task.path}/0.png')..deleteSync();
    manager.downloading
      ..removeLast()
      ..add(task);
    task.start();
    await until(page.existsSync);
    // Reopen exactly the queue that existed when the new page appeared.
    final queue = File('${manager.path}/newDownload.json');
    final atInterruption = queue.readAsBytesSync();
    manager.pause();
    task.waiting.complete();
    await settle();
    manager.dispose();
    await manager.idle;
    queue.writeAsBytesSync(atInterruption);
    await manager.init();
    expect(manager.isQueued(task.id), isTrue);
    manager.cancel(task.id);
    await settle();
    expect(page.existsSync(), isFalse);
  });

  test('R03 directory and ownership are durable before the first page', () async {
    final task = addComic();
    await settle();
    task.directory = null;
    await task.onStart();
    final queue = File('${manager.path}/newDownload.json');
    final saved = jsonDecode(queue.readAsStringSync())['downloading'].single;
    expect(saved['directory'], task.directory);
    expect(saved['created'], isEmpty);
  });

  test('full export never takes over an existing part file', () async {
    final out = '${root.path}/keep.picadata';
    final other = File('$out.part')..writeAsStringSync('keep');
    await exportDataToFile(true, out);
    expect(other.readAsStringSync(), 'keep');
    expect(File(out).lengthSync(), greaterThan(0));
  }, skip: zipMissing);

  test('a failed favorite image copy leaves no empty image on retry', () async {
    final source = File('${root.path}/retry.png');
    await expectLater(persistentCurrentImage(source, 'owner'),
        throwsA(isA<FileSystemException>()));
    source.writeAsBytesSync(png);
    final saved = await persistentCurrentImage(source, 'owner');
    expect(File(saved).readAsBytesSync(), png);
  });

  test('PDF export supports books without covers and skips partial files', () async {
    final page = write('NoCover/0.PNG');
    write('NoCover/.1-2.part');
    final out = File('${root.path}/no-cover.pdf');
    final font = File('fonts/NotoSansSC-Regular.ttf').readAsBytesSync();
    await createPdfFromComic(
        font: font.buffer.asByteData(),
        title: 'No cover', comicPath: page.parent.path, savePath: out.path);
    expect(out.readAsBytesSync().take(4), '%PDF'.codeUnits);
  });

  test('stale deletion metadata cannot remove a normal book directory', () async {
    addComic().onFinish!();
    await settle();
    manager.dispose();
    final db = sqlite3.open('${manager.path}/download.db');
    db.execute("INSERT INTO pending_delete VALUES ('Finishing','Old','old',NULL)");
    db.dispose();
    await manager.init();
    expect(manager.getImage('Ht201', 0, 0).readAsBytesSync(), png);
  });

  test('a restored task directory must be a single library folder', () async {
    final map = addComic().toMap();
    for (final name in ['.', '..', 'Book/chapter', 'Book\\chapter', '']) {
      map['directory'] = name;
      expect(() => downloadingItemFromMap(map, () {}, () {}, () async {}),
          throwsFormatException);
    }
  });

  test('a locked queue can be read again after unlocking', () async {
    addComic();
    await settle();
    manager.dispose();
    await settle();
    final file = File('${manager.path}/newDownload.json');
    final lock = file.openSync(mode: FileMode.append)
      ..lockSync(FileLock.blockingExclusive);
    try {
      await manager.init();
      expect(manager.queueNotice, isNotNull);
    } finally {
      lock.closeSync();
    }
    await manager.init();
    expect(manager.isQueued('Ht201'), isTrue);
    expect(savedIds(), ['Ht201']);
  }, skip: !Platform.isWindows);

  test('a backup that is made meanwhile contains the comic', () async {
    addComic('200', 'Other').onFinish!();
    await settle();
    final task = addComic();
    await settle();
    final backup = '${root.path}/finishing.picadata';
    task.onFinish!();
    expect(manager.isExists('Ht201'), isFalse, reason: 'not recorded yet');
    await exportDataToFile(true, backup);
    await settle();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.downloading, isEmpty);

    await importBackup(backup, manual: true);
    expect(manager.isExists('Ht200'), isTrue);
    expect([manager.isExists('Ht201'), manager.isQueued('Ht201')],
        unorderedEquals([true, false]));
    await resume();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.getImage('Ht201', 0, 0).readAsBytesSync(), png);
    expect(manager.total, 2);
  }, skip: zipMissing);

  test('the index has it at any time, and never as finished too early',
      () async {
    final task = addComic();
    final next = addComic('202', 'Next');
    await settle();
    task.onFinish!();
    var before = 0;
    while (true) {
      final copy = createLibrary();
      final finished = manager.copyIndex(copy);
      final db = sqlite3.open('${copy.path}/download.db');
      final recorded = db.select('SELECT id FROM download').isNotEmpty;
      db.dispose();
      expect(ids(File('${copy.path}/newDownload.json')),
          [if (!recorded) 'Ht201', 'Ht202']);
      expect(finished, recorded ? {'Finishing'} : isEmpty);
      if (recorded) break;
      before++;
      await Future.delayed(Duration.zero);
    }
    expect(before, greaterThan(0));
    manager.cancel(next.id);
  });

  test('it is still saved when the app is closed meanwhile', () async {
    final task = addComic();
    final next = addComic('202', 'Next');
    await settle();
    task.onFinish!();
    manager.cancel(next.id); // Saves the queue.
    manager.dispose();
    await settle();
    expect(savedIds(), ['Ht201']);

    await manager.init();
    expect(manager.isExists('Ht201'), isFalse);
    expect(manager.isQueued('Ht201'), isTrue);
    await resume();
    expect(manager.isExists('Ht201'), isTrue);
    expect(savedIds(), isEmpty);
  });

  test('closing the app meanwhile keeps the rest of the queue', () async {
    final task = addComic();
    addComic('202', 'Next');
    await settle();
    task.onFinish!();
    manager.dispose();
    await settle();
    expect(savedIds(), ['Ht201', 'Ht202']);
    final saved = jsonDecode(
        File('${manager.path}/newDownload.json').readAsStringSync())['downloading']
        as List;
    expect(saved[0]['finishingAt'], isA<int>());
    expect(saved[1].containsKey('finishingAt'), isFalse);
  });

  test('it is not recorded in a library that was opened meanwhile', () async {
    final task = addComic();
    await settle();
    task.onFinish!();
    manager.dispose();
    appdata.settings[22] = createLibrary().path;
    await manager.init();
    await settle();
    expect(manager.total, 0);
    expect(manager.downloading, isEmpty);
  });

  test('it is not listed twice when only the queue was not saved', () async {
    final task = addComic();
    addChapter(1); // Not finished, stays.
    await settle();
    manager.isDownloading = false;
    final queue = File('${manager.path}/newDownload.json');
    final preFinish = queue.readAsStringSync();
    final copy = createLibrary();
    task.onFinish!();
    manager.copyIndex(copy);
    final finishing = File('${copy.path}/newDownload.json').readAsStringSync();
    expect(finishing, contains('"finishingAt"'));
    await until(() => manager.isExists('Ht201'));
    manager.dispose();
    await settle();
    queue.writeAsStringSync(finishing);
    await manager.init();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.downloading.map((e) => e.id), ['series']);

    // An unmarked pre-finish queue is never dropped.
    manager.dispose();
    await settle();
    queue.writeAsStringSync(preFinish);
    await manager.init();
    expect(manager.downloading.map((e) => e.id), ['Ht201', 'series']);
  });

  test('it stays in the queue when it can not be recorded', () async {
    final task = addComic();
    final next = addComic('202', 'Next');
    await settle();
    final repair = breakLibrary();
    task.onFinish!();
    await settle();
    expect(manager.isExists('Ht201'), isFalse);
    expect(manager.downloading, [same(task), same(next)]);
    expect((manager.error, manager.isDownloading), (true, false));
    expect(savedIds(), ['Ht201', 'Ht202']);

    repair();
    manager.start();
    await until(() => manager.downloading.isEmpty && !manager.isDownloading);
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.isExists('Ht202'), isTrue);
  });

  test('the last one is still recorded when paused meanwhile', () async {
    final task = addComic();
    await settle();
    task.onFinish!();
    expect((manager.downloading.isEmpty, manager.isDownloading), (true, true));
    manager.pause();
    expect(manager.isDownloading, isFalse);
    await settle();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.isDownloading, isFalse);
    expect(savedIds(), isEmpty);
  });

  test('retrying at once starts it only once', () async {
    final task = _CountedDownload(addComic() as DownloadingHtComic);
    await settle();
    manager.downloading
      ..clear()
      ..add(task);
    final repair = breakLibrary();
    void retry() {
      if (!manager.error) return;
      repair();
      manager.start();
    }

    manager.addListener(retry);
    addTearDown(() => manager.removeListener(retry));
    task.onFinish!();
    await settle();
    expect(task.starts, 1);
    expect(manager.downloading, [same(task)]);
    expect(manager.isDownloading, isTrue);
  });

  test('it is not started or added again meanwhile', () async {
    final task = addComic();
    final next = addComic('202', 'Next');
    await settle();
    manager.pause();
    manager.isDownloading = true;
    task.onFinish!();
    expect(manager.downloading, [same(next)], reason: 'shown as finished');
    expect(manager.isQueued('Ht201'), isTrue);
    manager.moveToFirst(task); // A page that was not updated yet.
    // A duplicate must not mutate the next task's directory in the fixture.
    manager.addHtDownload(const HtComicInfo(
        '201', '', 'Finishing', 'cat', 1, {}, '', 'u', '', 0, []));
    expect(manager.downloading, [same(next)]);
    // The next one waits, only one is written to the library at a time.
    manager.pause();
    manager.start();
    await settle();
    await until(() => manager.downloading.isEmpty && !manager.isDownloading);
    expect(manager.total, 2);
  });

  test('chapters that are added meanwhile use the same folder', () async {
    final task = addChapter(1);
    await settle();
    task.onFinish!();
    final next = addChapter(2)..directory = null;
    manager.pause();
    manager.start();
    await until(() => manager.downloading.isEmpty && !manager.isDownloading);
    expect(next.directory, 'Series');
    expect(await chapters(), [0, 1]);
  });

  test('a new chapter of a comic is in the index as unfinished', () async {
    addChapter(1).onFinish!();
    await settle();
    final task = addChapter(2);
    await settle();
    task.onFinish!();
    final copy = createLibrary();
    expect(manager.copyIndex(copy), isEmpty);
    expect(ids(File('${copy.path}/newDownload.json')), ['series']);
    await settle();
    expect(await chapters(), [0, 1]);
  });

  test('deleting the comic or a chapter meanwhile', () async {
    addChapter(1).onFinish!();
    await settle();
    addChapter(2).onFinish!();
    final comic = (await manager.getComicOrNull('series'))!;
    expect(await manager.deleteEpisode(comic, 0), isNull);
    await settle();
    expect(await chapters(), [1]);
    expect(Directory('${manager.path}/Series/2').existsSync(), isTrue);

    for (final broken in [false, true]) {
      final task = addChapter(3);
      final repair = broken ? breakLibrary() : null;
      task.onFinish!();
      await manager.delete(['series']);
      await settle();
      repair?.call();
      expect(manager.isExists('series'), isFalse);
      expect(manager.downloading, isEmpty);
      expect(savedIds(), isEmpty);
      expect(Directory('${manager.path}/Series').existsSync(), isFalse);
      addChapter(1).onFinish!();
      await settle();
      expect(await chapters(), [0]);
    }
  });

  test('the download folder can not be changed meanwhile', () async {
    final task = addComic();
    final next = addComic('202', 'Next');
    await settle();
    final old = manager.path;
    task.onFinish!();
    manager.cancel(next.id);
    expect(manager.isDownloading, isFalse);
    final other = createLibrary();
    expect(await manager.updatePath(other.path), isNot('ok'));
    expect(manager.path, old);
    await settle();
    expect(await manager.updatePath(other.path), 'ok');
    expect(manager.getImage('Ht201', 0, 0).path, startsWith(other.path));
  });

  test('an unpacked archive is not downloaded again', () async {
    Future<bool> download() async {
      final finished = Completer<bool>();
      final task = EhDownloadingItem.fromMap({
        'gallery': {
          'title': 'Archive',
          'type': '',
          'time': '',
          'uploader': '',
          'stars': 0.0,
          'coverPath': '',
          'favorite': false,
          'link': 'https://e-hentai.org/g/1/a/',
          'maxPage': '2',
          'tags': <String, dynamic>{},
        },
        'downloadType': 1,
        '_currentBytes': 9,
        '_totalBytes': 9,
        'id': '1',
        'type': 1,
        'directory': 'Archive',
        '_downloadedNum': 0,
        '_downloadingEp': 0,
        'index': 0,
        'links': null,
      }, () => finished.complete(true), () => finished.complete(false),
          () async {}, '1');
      manager.downloading.add(task);
      task.start();
      final result = await finished.future;
      manager.downloading.clear();
      return result;
    }

    // Without its files it has to be, but there is no address for that here.
    expect(await download(), isFalse);
    write('Archive/0.png');
    expect(await download(), isFalse, reason: 'it has two pages');
    write('Archive/1.png');
    expect(await download(), isTrue);
  });

  for (final more in [false, true]) {
    testWidgets('Hitomi repair or update survives restart (more=$more)',
        (tester) async {
      HitomiComic book(int n) => HitomiComic(
          '34567',
          'Refresh',
          [],
          'fake',
          null,
          'cn',
          null,
          null,
          [],
          '',
          List.generate(
              n, (i) => HitomiFile('p$i', 'fake$i', false, false, 14, 10, '34567')),
          [],
          '');
      const page = HitomiComicPage.fromLink('synthetic-34567.html');
      final original = book(1);
      final desired = book(more ? 2 : 1);
      const id = 'hitomi34567';
      await tester.pumpWidget(MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const OverlayWidget(Scaffold())));
      App.mainNavigatorKey = App.navigatorKey;
      StateController.put(ComicPageLogic<HitomiComic>()..data = desired,
          tag: page.tag);
      addTearDown(
          () => StateController.remove<ComicPageLogic<HitomiComic>>(page.tag));

      await tester.runAsync(() async {
        manager.isDownloading = true;
        manager.addHitomiDownload(original, '', page.link);
        final first = manager.downloading.single;
        final oldFile = write('Refresh/0.png');
        first.directory = 'Refresh';
        first.links = await first.getLinks();
        first.onFinish!();
        await settle();
        expect(manager.isExists(id), isTrue);

        if (!more) oldFile.deleteSync();
        addComic('200', 'Other');
        await settle();
        await page.checkedDownload();
        await settle();
        manager.pause();
        expect(manager.isQueued(id), isTrue);

        manager.dispose();
        await manager.init();
      });
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
      expect(manager.isQueued(id), isTrue);
    });
  }

  test('startup dedup only removes tasks marked as finishing at or before DB write',
      () async {
    addComic('201', 'Recorded').onFinish!();
    await settle();
    expect(manager.isExists('Ht201'), isTrue);
    final db = sqlite3.open('${manager.path}/download.db');
    final dbTime = db
        .select('select time from download where id = ?', ['Ht201'])
        .first['time'] as int;
    db.dispose();

    // Unmarked task (legacy queue format without finishingAt) must be kept.
    final unmarked = addComic('201', 'Recorded').toMap()..remove('finishingAt');
    // Marked with a timestamp strictly newer than DB time must be kept.
    final newerMark = Map<String, dynamic>.from(unmarked)
      ..['finishingAt'] = dbTime + 1000;
    // Marked with an invalid type must be kept.
    final badMark = Map<String, dynamic>.from(unmarked)
      ..['finishingAt'] = 'not-a-number';
    // Marked at or before DB time must be removed.
    final committed = Map<String, dynamic>.from(unmarked)
      ..['finishingAt'] = dbTime;

    for (final (label, item, shouldKeep) in [
      ('unmarked', unmarked, true),
      ('newerMark', newerMark, true),
      ('badMark', badMark, true),
      ('committed', committed, false),
    ]) {
      manager.dispose();
      await settle();
      File('${manager.path}/newDownload.json')
          .writeAsStringSync(jsonEncode({'downloading': [item]}));
      await manager.init();
      expect(manager.isQueued('Ht201'), shouldKeep, reason: label);
    }
  });

  test('unwritable queue while finishing does not record and keeps pages safe on cancel',
      () async {
    // Chapterless comic: blocked queue never records into DB.
    final comic = addComic();
    await settle();
    final queue = File('${manager.path}/newDownload.json');
    final tempBlock = Directory('${manager.path}/newDownload.json.tmp');
    tempBlock.createSync();
    comic.onFinish!();
    await settle();
    expect(manager.isExists('Ht201'), isFalse);
    expect(manager.error, isTrue);
    expect(manager.isDownloading, isFalse);
    expect(manager.downloading, [same(comic)]);
    expect(queue.readAsStringSync().contains('"finishingAt"'), isFalse);

    manager.dispose();
    await settle();
    tempBlock.deleteSync();
    await manager.init();
    expect(manager.isExists('Ht201'), isFalse);
    expect(manager.isQueued('Ht201'), isTrue);
    manager.cancel('Ht201');
    await settle();

    // Multi-chapter comic: Ep 1 already recorded, Ep 2 finishing fails to save
    // queue; restarting and canceling Ep 2 must keep Ep 1 and its pages intact.
    addChapter(1).onFinish!();
    await settle();
    expect(await chapters(), [0]);
    final ep1Page = File('${manager.path}/Series/1/0.png');
    expect(ep1Page.existsSync(), isTrue);

    final ep2 = addChapter(2);
    await settle();
    tempBlock.createSync();
    ep2.onFinish!();
    await settle();
    expect(await chapters(), [0]);
    expect(manager.error, isTrue);
    expect(manager.downloading, [same(ep2)]);

    manager.dispose();
    await settle();
    tempBlock.deleteSync();
    await manager.init();
    expect(await chapters(), [0]);
    expect(manager.isQueued('series'), isTrue);

    manager.cancel('series');
    await settle();
    expect(manager.isExists('series'), isTrue);
    expect(await chapters(), [0]);
    expect(ep1Page.existsSync(), isTrue);
  });

  test('unwritable queue on first chapter never creates a phantom duplicate after restart',
      () async {
    final task = addChapter(1);
    await settle();
    final tempBlock = Directory('${manager.path}/newDownload.json.tmp')
      ..createSync();
    task.onFinish!();
    await settle();
    expect(manager.isExists('series'), isFalse);
    expect(manager.error, isTrue);
    expect(manager.downloading, [same(task)]);

    manager.dispose();
    await settle();
    tempBlock.deleteSync();
    await manager.init();
    final indexed = manager.isExists('series');
    final queued = manager.isQueued('series');
    expect(indexed, isFalse);
    expect(queued, isTrue);
    final firstPage = File('${manager.path}/Series/1/0.png');
    expect(firstPage.existsSync(), isTrue);
    manager.cancel('series');
    await settle();
    expect(manager.isExists('series'), isFalse);
  });

  test('transient unwritable queue retries and records on second attempt',
      () async {
    final task = addComic();
    await settle();
    final tempBlock = Directory('${manager.path}/newDownload.json.tmp')
      ..createSync();
    task.onFinish!();
    // Unblock after the first failed write, before the 200ms retry.
    await Future<void>.delayed(const Duration(milliseconds: 60));
    tempBlock.deleteSync();
    await settle();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.error, isFalse);
    expect(manager.downloading, isEmpty);
    expect(savedIds(), isEmpty);
  });

  test('locked database during finishing keeps task retryable without uncaught errors',
      () async {
    final task = addComic();
    await settle();
    final db = sqlite3.open('${manager.path}/download.db');
    final faults = <Object>[];
    try {
      db.execute('BEGIN EXCLUSIVE');
      runZonedGuarded<void>(() {
        task.onFinish!();
      }, (e, _) {
        faults.add(e);
      });
      await settle();
      expect(manager.downloading, [same(task)]);
      expect(manager.error, isTrue);
      expect(manager.isDownloading, isFalse);
      expect(task.finishingAt, isNull);
      expect(faults, isEmpty);
    } finally {
      db.execute('ROLLBACK');
      db.dispose();
    }
    expect(manager.isExists('Ht201'), isFalse);

    await resume();
    await settle();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.error, isFalse);
    expect(manager.downloading, isEmpty);
    expect(savedIds(), isEmpty);
  });

  // 1x1 valid GIF without trailing 0x3b trailer: isWholeImage returns null,
  // canDecode returns true.
  final gifNoTrailer = base64Decode(
      'R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA=');

  for (final variant in ['ok', 'gap', 'zero', 'garbage', 'cut', 'gifNoTrailer']) {
    test('EH archive restart checks every page ($variant)', () async {
      write('Archive/0.png');
      final second = write(variant == 'gap'
          ? 'Archive/2.png'
          : variant == 'gifNoTrailer'
              ? 'Archive/1.gif'
              : 'Archive/1.png');
      if (variant == 'zero') second.writeAsBytesSync([]);
      if (variant == 'garbage') second.writeAsBytesSync([1, 2, 3, 4]);
      if (variant == 'cut') second.writeAsBytesSync(png.sublist(0, 12));
      if (variant == 'gifNoTrailer') {
        expect(isWholeImage(gifNoTrailer), isNull);
        expect(await canDecode(gifNoTrailer), isTrue);
        second.writeAsBytesSync(gifNoTrailer);
      }
      final item = {
        'gallery': {
          'title': 'Archive',
          'type': '',
          'time': '',
          'uploader': '',
          'stars': 0.0,
          'coverPath': '',
          'favorite': false,
          'link': 'https://e-hentai.org/g/1/a/',
          'maxPage': '2',
          'tags': <String, dynamic>{},
        },
        'downloadType': 1,
        '_currentBytes': 9,
        '_totalBytes': 9,
        'id': '1',
        'type': 1,
        'directory': 'Archive',
        '_downloadedNum': 0,
        '_downloadingEp': 0,
        'index': 0,
        'links': null,
      };
      await settle();
      manager.dispose();
      File('${manager.path}/newDownload.json')
          .writeAsStringSync(jsonEncode({'downloading': [item]}));
      await manager.init();
      expect(manager.downloading.single.id, '1');
      manager.start();
      await until(() => !manager.isDownloading);
      await settle();
      final shouldFinish = variant == 'ok' || variant == 'gifNoTrailer';
      expect(manager.isExists('1'), shouldFinish);
      expect(manager.isQueued('1'), !shouldFinish);
      // A damaged page still prevents completion. A legacy task without an
      // unlock approval is now held for confirmation, not a queue-wide error.
      expect(manager.error, isFalse);
      expect(manager.waitingEhArchive('1') != null, !shouldFinish);
    });
  }
}
