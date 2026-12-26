import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart';

import 'fake_webdav.dart';

class _Comic with HistoryMixin {
  @override
  final String target;

  _Comic(this.target);

  @override
  String get title => 'new title';
  @override
  String get subTitle => 'author';
  @override
  String get cover => 'cover';
  @override
  HistoryType get historyType => HistoryType.picacg;
}

/// Entries that the app can not read, which exist in databases of users.
void main() {
  late Directory root;
  late FakeWebdav server;

  /// Another connection, to see what is really stored.
  late Database db;

  setUpAll(() async {
    root = await initTestApp();
    HttpOverrides.global = null;
    await HistoryManager().init();
    db = sqlite3.open('${root.path}/history.db');
  });
  setUp(() async {
    server = FakeWebdav();
    await server.start();
    resetSync();
    appdata.settings[45] = '';
    Webdav.importer = (_) async => true;
    Webdav.exporter = (_) async =>
        (File('${root.path}/export')..writeAsBytesSync(emptyZip)).path;
  });
  tearDown(() async {
    appdata.settings[45] = '';
    await Webdav.idle;
    await server.stop();
  });
  tearDownAll(() {
    db.dispose();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // The database of the app stays open.
    }
  });

  /// [values]: time, type, ep, page, readEpisode, max_page
  void store(String target, String values) {
    db
      ..execute('delete from history')
      ..execute("insert into history (target, title, subtitle, cover, "
          "time, type, ep, page, readEpisode, max_page) values "
          "('$target', 'old title', '', '', $values)");
    HistoryManager().updateCache();
  }

  Map<String, dynamic> stored(String target) => Map.of(
      db.select('select * from history where target = ?', [target]).single);

  /// Opens a comic like the reader does.
  ReadingData open(String target) =>
      PicacgReadingData('title', target, ['1', '2', '3'])
        ..historyModel = _Comic(target);

  // The position in the entry, and what is left of it.
  for (final (name, values, ep, page, episodes, maxPage) in [
    ('no page', "1, 0, 2, NULL, '1,2', 9", 2, 1, {1, 2}, 9),
    ('a page that is no number', "1, 0, 2, 'x', '[1, 2]', 9", 2, 1, {1, 2}, 9),
    ('no page and no chapter', "1, 0, NULL, NULL, '3', NULL", 0, 0, {3}, null),
    ('no chapter', "1, 0, NULL, 7, '', 9", 0, 0, <int>{}, 9),
    ('no time', "NULL, 0, 2, 7, '1,2', 9", 2, 7, {1, 2}, 9),
    ('an impossible time', "9e18, 0, 2, 7, '1,2', 9", 2, 7, {1, 2}, 9),
    ('no type', "1, NULL, 2, 7, '1', 9", 2, 7, {1}, 9),
    ('an odd page count', "1, 0, 2, 7, '1', 'x'", 2, 7, {1}, null),
    ('nothing', 'NULL, NULL, NULL, NULL, NULL, NULL', 0, 0, <int>{}, null),
  ]) {
    test('an entry with $name keeps the rest and saves progress', () async {
      store('odd', values);
      expect(HistoryManager().findSync('odd'), isNull);
      final history = open('odd').ensureHistory()!;
      expect((history.ep, history.page, history.maxPage), (ep, page, maxPage));
      expect(history.readEpisode, episodes);
      expect(history.title, 'new title');
      expect(DateTime.now().difference(history.time).inMinutes, 0);

      history
        ..ep = 3
        ..page = 4
        ..maxPage = 12
        ..readEpisode.add(3);
      await HistoryManager().saveReadHistory(history, false);
      final read = open('odd').history!;
      expect((read.ep, read.page, read.maxPage), (3, 4, 12));
      expect(read.readEpisode, {...episodes, 3});
      expect(HistoryManager().getAll().single.target, 'odd');
      expect(HistoryManager().unreadable, 0);
    });

    test('a comic page gets the rest of an entry with $name', () async {
      store('odd', values);
      // Saved again when the comic is closed, so it must not be empty.
      final history = await History.findOrCreate(_Comic('odd'));
      expect((history.ep, history.page, history.maxPage), (ep, page, maxPage));
      expect(history.readEpisode, episodes);
    });
  }

  test('an odd entry is written and uploaded once, not for each page',
      () async {
    store('odd', "1, 0, 2, NULL, '1', 9");
    appdata.settings[45] = server.config;
    final data = open('odd');
    int version() => db.select('pragma data_version').single.columnAt(0) as int;
    final versions = <int>{version()};
    for (int i = 0; i < 4; i++) {
      expect(data.ensureHistory(), isNotNull);
      await Future.delayed(const Duration(milliseconds: 250));
      versions.add(version());
    }
    await Webdav.idle;
    expect(versions, hasLength(2));
    expect(server.requests.where((r) => r.startsWith('PUT')), hasLength(1));
  });

  test('a readable entry only gets a new time', () async {
    // Also in the formats that are not written anymore.
    for (final episodes in ["'1,2'", "'[1, 2]'", "'what'", 'NULL']) {
      store('fine', '1, 3, 2, 7, $episodes, 9');
      final before = stored('fine');
      final item = History.fromModel(model: _Comic('fine'), ep: 5, page: 6);
      await HistoryManager().addHistory(item);
      final after = stored('fine');
      expect(after.remove('time'), greaterThan(before.remove('time') as int));
      expect(after, before);
      expect((item.ep, item.page), (5, 6));
      expect(item.readEpisode, isEmpty);
    }
  });

  test('a comic without an entry gets a new one', () async {
    db.execute('delete from history');
    HistoryManager().updateCache();
    final history = open('new').ensureHistory()!;
    expect((history.ep, history.page), (0, 0));
    expect(stored('new')['title'], 'new title');
    expect(HistoryManager().count(), 1);
  });

  test('whether a comic was finished is only concluded when it is certain', () {
    bool finished(int ep, int page, int? maxPage, Set<int> read, int? chapters) =>
        History(HistoryType.picacg, DateTime.now(), '', '', '', ep, page, 'id',
                read, maxPage)
            .isFinished(chapters);
    // Without chapters
    expect(finished(1, 9, 9, {1}, 0), isTrue);
    expect(finished(1, 8, 9, {1}, 0), isFalse);
    expect(finished(1, 9, null, {1}, 0), isFalse);
    expect(finished(0, 0, 9, {1}, 0), isFalse);
    expect(finished(0, 0, 1, {1}, 0), isTrue);
    // Finished, or at the first page
    expect(finished(0, 0, 9, {1, 2}, 2), isTrue);
    expect(finished(0, 0, 9, {1}, 2), isFalse);
    expect(finished(0, 0, 9, {1}, 1), isFalse);
    // The last page of the first chapter
    expect(finished(1, 9, 9, {1}, 2), isFalse);
    // The number of chapters is not known
    expect(finished(0, 0, 9, {1, 2}, null), isFalse);
    expect(finished(1, 9, 9, {1}, null), isFalse);
    // Only opened its page
    expect(finished(0, 0, 1, {}, 0), isFalse);
  });

  test('a database of an earlier version gets the new column', () async {
    db
      ..execute('drop table history')
      ..execute('create table history (target text primary key, title text, '
          'subtitle text, cover text, time int, type int, ep int, page int, '
          'readEpisode text, max_page int)')
      ..execute("insert into history values "
          "('old', 'title', '', '', 1, 0, 0, 0, '1,2,3', 9)");
    await HistoryManager().init();
    HistoryManager().updateCache();
    expect(HistoryManager().findSync('old')!.finished, isNull);

    // The comic has three chapters, and is opened at its beginning again
    final history = open('old').history!;
    expect(history.finished, isTrue);
    history.ep = history.page = 1;
    await HistoryManager().saveReadHistory(history, false);
    expect(stored('old')['finished'], 1);
    expect((stored('old')['ep'], stored('old')['title']), (1, 'title'));
  });
}
