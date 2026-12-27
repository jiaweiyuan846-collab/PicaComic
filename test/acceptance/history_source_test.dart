import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/nhentai_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'reader_test_harness.dart';

/// The history has one row per id. Comics of different sources with the same
/// id must not use or change the row of each other.
void main() {
  final h = ReaderTestHarness();
  final notice = find.textContaining('编号相同');
  var seq = 500000;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await h.setUpAll();
  });
  setUp(() {
    h.resetSettings();
    appdata.settings[9] = '1';
    appdata.settings[92] = '1';
  });
  tearDown(ComicSource.sources.clear);
  tearDownAll(h.tearDownAll);

  String newId() => '${++seq}';

  Future<void> record(String id, HistoryType type,
      {int ep = 2,
      int page = 7,
      Set<int> read = const {1, 2},
      int? maxPage = 10,
      bool? finished = false,
      String title = 'Old comic'}) {
    return HistoryManager().saveReadHistory(
        History(type, DateTime.now(), title, 'author', 'cover', ep, page, id,
            {...read}, maxPage)
          ..finished = finished,
        false);
  }

  /// The row as it is stored, with its time and tick.
  List<Object?> row(String id) {
    final db = sqlite3.open('${App.dataPath}/history.db');
    try {
      return [
        ...db
            .select('SELECT * FROM history WHERE target = ?;', [id])
            .single
            .values,
        ...db
            .select('SELECT tick FROM read_clock WHERE target = ?;', [id])
            .single
            .values,
      ];
    } finally {
      db.dispose();
    }
  }

  FavoriteItem favorite(String id, FavoriteType type) => FavoriteItem(
      target: id, name: 'New', coverPath: '', author: '', type: type, tags: []);

  _Nh nh(String id) => _Nh('NH comic', id)..historyModel = _nhInfo(id);

  Future<void> openNext(WidgetTester tester, ReadingData next) async {
    await h.open(tester, h.createComic([1]), ep: 1);
    final page = tester.widget<ComicReadingPage>(find.byType(ComicReadingPage));
    page.openNext(h.logic(), next);
    await h.settle(tester);
  }

  for (final (name, old, type, create) in [
    ('JM to nhentai', HistoryType.jmComic, FavoriteType.nhentai, _Nh.new),
    ('nhentai to JM', HistoryType.nhentai, FavoriteType.jm, _Jm.new),
  ]) {
    test('$name: the other comic has no progress', () async {
      final id = newId();
      await record(id, old, finished: true);
      final before = row(id);
      final book = NextBook.favorite(favorite(id, type));
      expect(book.isRead, isFalse);
      expect(book.progress, '还没看过');
      final data = create('New', id);
      expect(data.history, isNull);
      expect(data.start, (1, 0));
      expect(row(id), before);
    });

    testWidgets('$name: reading from the next page keeps the row',
        (tester) async {
      final id = newId();
      await record(id, old);
      final before = row(id);
      final data = create('New', id)
        ..historyModel = _Model(id, HistoryType(old.value == 2 ? 5 : 2));
      await openNext(tester, data);
      expect(h.position(), (1, 1));
      await h.flingPage(tester, '1');
      await h.flingPage(tester, '1');
      expect(h.position(), (1, 3));
      await h.close(tester);
      expect(row(id), before);
      expect(create('New', id).history, isNull);
    });
  }

  testWidgets('without a history model the row is kept as well',
      (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic);
    final before = row(id);
    await openNext(tester, _Nh('New', id));
    expect(h.position(), (1, 1));
    await h.flingPage(tester, '1');
    await h.close(tester);
    expect(row(id), before);
  });

  testWidgets('reading from the page of the comic', (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic);
    final before = row(id);
    final info = _nhInfo(id);
    final logic = ComicPageLogic<NhentaiComic>();
    logic.get(() async => Res(info), (_) async => false, () => id);
    await tester.pump(const Duration(seconds: 1));
    expect(logic.data, info);
    expect(logic.history, isNull);
    logic.reloadHistory();
    expect(logic.history, isNull);
    for (final history in [
      await History.createIfNull(logic.history, info),
      await History.findOrCreate(info),
    ]) {
      expect((history.title, history.ep, history.page), ('NH comic', 0, 0));
      expect(row(id), before);
    }
    await h.open(tester, _Nh('NH comic', id));
    expect(h.position(), (1, 1));
    await h.flingPage(tester, '1');
    await h.close(tester);
    expect(row(id), before);
  });

  testWidgets('tells it once, with the other comic', (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic, title: 'JM comic');
    await h.open(tester, nh(id));
    expect(notice, findsOneWidget);
    final text = tester.widget<Text>(notice).data!;
    expect(text, contains('《JM comic》（禁漫天堂）'));
    expect(text, contains('历史记录'));
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    expect(notice, findsNothing);
    await h.flingPage(tester, '1');
    expect(notice, findsNothing);
    await h.flingPage(tester, '1');
    expect(notice, findsNothing);
    await h.close(tester);
    expect(notice, findsNothing);
  });

  testWidgets('a long notice fits a phone', (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic, title: '很长的标题' * 30);
    await h.open(tester, nh(id), size: const Size(320, 640));
    expect(tester.takeException(), isNull);
    final text = tester.renderObject<RenderBox>(notice);
    expect(text.size.width, lessThan(320));
    expect(tester.widget<Text>(notice).data, endsWith('先在历史记录里删掉那本。'));
    await h.close(tester);
  });

  testWidgets('progress is saved after the other row was deleted',
      (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic);
    HistoryManager().remove(id);
    await h.open(tester, nh(id));
    expect(notice, findsNothing);
    await h.flingPage(tester, '1');
    await h.close(tester);
    final saved = HistoryManager().findSync(id)!;
    expect((saved.type, saved.title, saved.page),
        (HistoryType.nhentai, 'NH comic', 2));
  });

  testWidgets('a series saves its other volumes', (tester) async {
    final id = newId();
    await record(id, HistoryType.jmComic, title: 'JM comic');
    final before = row(id);
    final first = h.createComic([2], chapters: false, withHistory: false);
    final last = h.createComic([3], chapters: false, withHistory: false);
    SeriesReadingData series() => SeriesReadingData('Series', [
          SeriesChapter(h.reopenData(first)..historyModel = first.historyModel,
              1, 'Vol 1'),
          SeriesChapter(nh(id), 1, 'Vol 2'),
          SeriesChapter(
              h.reopenData(last)..historyModel = last.historyModel, 1, 'Vol 3'),
        ]);
    await h.open(tester, series(), ep: 1);
    expect(notice, findsOneWidget);
    expect(
        tester.widget<Text>(notice).data, startsWith('《NH comic》和《JM comic》'));
    await h.flingPage(tester, '1');
    await h.flingPage(tester, '1');
    expect(h.position(), (2, 1));
    await h.close(tester);
    expect(row(id), before);
    expect(h.saved(first)?.finished, isTrue);
    // The row of the other comic is newer than nothing of this series.
    expect(series().resume.$1, lessThan(3));

    await h.open(tester, series(), ep: 3);
    await h.flingPage(tester, '1');
    await h.close(tester);
    expect(row(id), before);
    expect(h.saved(last)?.page, 2);
    expect(series().resume, (3, 2));
  });

  for (final (name, type) in [
    ('of a removed source', const HistoryType(987654321)),
    ('with the number of the favorites', const HistoryType(6)),
    ('with the key as number', HistoryType('nhentai'.hashCode)),
    ('of the same source', HistoryType.nhentai),
  ]) {
    testWidgets('a row $name continues and is saved', (tester) async {
      final id = newId();
      await record(id, type, ep: 1, page: 2, read: {1}, maxPage: 3);
      final item = NextBook.favorite(favorite(id, FavoriteType.nhentai));
      expect(item.progress, '看到第2页');
      await openNext(tester, nh(id));
      expect(notice, findsNothing);
      expect(h.position(), (1, 2));
      await h.flingPage(tester, '1');
      await h.close(tester);
      final saved = HistoryManager().findSync(id)!;
      expect((saved.type, saved.page, saved.finished), (type, 3, true));
    });
  }

  test('a custom source with the name of a built-in one is the same', () async {
    ComicSource.sources
        .add(ComicSource.named(name: 'NHentai', key: 'my_nh', filePath: ''));
    ComicSource.sources
        .add(ComicSource.named(name: 'Other', key: 'my_other', filePath: ''));
    final same = newId(), other = newId();
    await record(same, HistoryType('my_nh'.hashCode));
    await record(other, HistoryType('my_other'.hashCode));
    expect(_Nh('New', same).history?.page, 7);
    expect(_Nh('New', other).history, isNull);
  });

  testWidgets('the label of a list belongs to the source', (tester) async {
    appdata.settings[73] = '1';
    addTearDown(() => appdata.settings[73] = '0');
    final id = newId();
    await record(id, HistoryType.jmComic);
    final label = find.byWidgetPredicate((w) =>
        w is CustomPaint &&
        w.painter.runtimeType.toString() == '_ReadingHistoryPainter');
    for (final (type, count) in [
      (FavoriteType.jm, 1),
      (FavoriteType.nhentai, 0),
      // Unknown source
      (null, 1),
    ]) {
      await tester.pumpWidget(MaterialApp(
          home: Material(
              child: Center(
                  child: SizedBox(
                      width: 400,
                      height: 160,
                      child: _Tile(
                          id, type == null ? null : favorite(id, type)))))));
      expect(label, findsNWidgets(count), reason: '$type');
    }
  });
}

NhentaiComic _nhInfo(String id) =>
    NhentaiComic(id, 'NH comic', '', '', {}, false, [], [], '');

class _Model with HistoryMixin {
  _Model(this.target, this.historyType);

  @override
  final String target;
  @override
  final HistoryType historyType;
  @override
  String get title => 'New';
  @override
  String? get subTitle => null;
  @override
  String get cover => '';
}

class _Nh extends NhentaiReadingData {
  _Nh(super.title, super.id);

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async =>
      const Res(['1', '2', '3']);

  @override
  ImageProvider createImageProvider(int ep, int page, String url) =>
      FakeImage('nh/$id/$page', null);
}

class _Jm extends JmReadingData {
  _Jm(String title, String id) : super(title, id, ['1', '2'], ['1', '2']);

  @override
  Future<Res<List<String>>> loadEpNetwork(int ep) async =>
      const Res(['1', '2', '3']);

  @override
  ImageProvider createImageProvider(int ep, int page, String url) =>
      FakeImage('jm/$id/$ep/$page', null);
}

class _Tile extends ComicTile {
  const _Tile(this.comicID, this.favoriteItem);

  @override
  final String comicID;
  @override
  final FavoriteItem? favoriteItem;
  @override
  Widget get image => const SizedBox();
  @override
  String get title => 'title';
  @override
  String get subTitle => '';
  @override
  String get description => '';
  @override
  void onTap_() {}
}
