// A slow computer may take longer than the usual 30 seconds.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/tools/io_tools.dart';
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
    final old = queue.readAsStringSync();
    task.onFinish!();
    await until(() => manager.isExists('Ht201'));
    manager.dispose();
    await settle();
    queue.writeAsStringSync(old);
    await manager.init();
    expect(manager.isExists('Ht201'), isTrue);
    expect(manager.downloading.map((e) => e.id), ['series']);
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
    addComic();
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
}
