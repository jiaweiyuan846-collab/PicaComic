import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/library/series.dart';

typedef Item = ({String id, String title, String source, String author});
Item item(String id, String title, {String source = 'jm', String author = ''}) =>
    (id: id, title: title, source: source, author: author);

List<Series<Item>> group(List<Item> items,
        [Map<String, String> manual = const {}]) =>
    groupSeries(items,
        title: (i) => i.title,
        source: (i) => i.source,
        author: (i) => i.author,
        override: (i) => manual[i.id]);

List<String> ids(List<Series<Item>> groups) =>
    groups.map((g) => g.items.map((i) => i.id).join('+')).toList();

void main() {
  test('volume markers are separated from the title', () {
    for (final (title, core, order) in [
      ('夏日物语 第3话', '夏日物语', [3.0]),
      ('夏日物语 第十二話 海边', '夏日物语', [12.0]),
      ('夏日物语 第二季 第3话', '夏日物语', [2.0, 3.0]),
      ('[作者] 夏日物语 2 [汉化组]', '夏日物语', [2.0]),
      ('(C99) [Circle] Summer Story Vol.4 (Original) [Chinese]', 'summer story', [4.0]),
      ('Summer Story Ch. 10.5', 'summer story', [10.5]),
      ('夏日物语（３）', '夏日物语', [3.0]),
      ('夏日物语【第2话】', '夏日物语', [2.0]),
      ('夏日物语 1-5', '夏日物语', [1.0]),
      ('夏日物语 #7', '夏日物语', [7.0]),
      ('夏日物语 后篇', '夏日物语', [3.0]),
      ('夏日物语 第1卷 上', '夏日物语', [1.0, 1.0]),
      ('夏日物语 第1卷（下）', '夏日物语', [1.0, 3.0]),
      ('夏日物语 第2卷下', '夏日物语', [2.0, 3.0]),
      ('夏日物语 第3话 海边 后篇', '夏日物语', [3.0, 3.0]),
      ('夏日物语 第3话 天下', '夏日物语', [3.0]),
      ('夏日物语 III', '夏日物语', [3.0]),
      ('夏日物语 5 完', '夏日物语', [5.0]),
      ('夏日物语', '夏日物语', <double>[]),
      ('夏日物语 2023', '夏日物语 2023', <double>[]),
      ('天下', '天下', <double>[]),
      ('最后一回', '最后一回', <double>[]),
      ('Batch 3', 'batch', [3.0]),
      ('86', '86', <double>[]),
      ('[作者]', '[作者]', <double>[]),
    ]) {
      final parsed = SeriesTitle.parse(title);
      if (title != '[作者]') expect(parsed.core, core, reason: title);
      expect(parsed.order, order, reason: title);
    }
    expect(SeriesTitle.parse('[某汉化组] [作者] 夏 1').author, '作者');
  });

  test('chapters are merged in reading order and unrelated comics stay', () {
    final groups = group([
      item('10', '夏日物语 第10话'),
      item('x', '别的漫画'),
      item('2', '夏日物语 第2话'),
      item('1', '夏日物语'),
    ]);
    expect(ids(groups), ['1+2+10', 'x']);
    expect(groups.first.title, '夏日物语');
    expect(groups.first.manual, isFalse);
    expect(groups.last.merged, isFalse);
    expect(displayTitle('[Artist] Summer Story Vol.2'), 'Summer Story');
  });

  test('the parts of a volume are in order', () {
    expect(
        ids(group([
          item('2', '夏日物语 第2卷'),
          item('1c', '夏日物语 第1卷 下'),
          item('1b', '夏日物语 第1卷 中'),
          item('1a', '夏日物语 第1卷 上'),
        ])),
        ['1a+1b+1c+2']);
  });

  test('sources and different authors are not mixed', () {
    expect(ids(group([item('a', '夏 1'), item('b', '夏 2', source: 'nhentai')])),
        ['a', 'b']);
    expect(
        ids(group([
          item('a', '夏 1', author: '甲'),
          item('b', '[乙] 夏 2'),
          item('c', '夏 2', author: '甲'),
          item('d', '夏 3'),
        ])),
        ['a+c', 'b', 'd']);
  });

  test('manual merge, split and following volumes', () {
    final items = [
      item('a', '夏日 1'),
      item('b', '夏日 2'),
      item('c', '完全不同的名字'),
      item('d', '夏日 3'),
    ];
    final merged = group(items, {'a': '我的合集', 'c': '我的合集'});
    expect(ids(merged), ['a+c+b+d']);
    expect(merged.single.title, '我的合集');
    expect(merged.single.manual, isTrue);
    expect(ids(group(items, {'b': ''})), ['a+d', 'b', 'c']);
  });

  test('chapters are named by what differs from the series title', () {
    expect(volumeLabel('[作者] 夏日物语 第3话 海边 [汉化]', '夏日物语'), '第3话 海边 [汉化]');
    expect(volumeLabel('夏日物语 2', '夏日物语'), '2');
    expect(volumeLabel('夏日物语', '夏日物语'), '夏日物语');
    expect(volumeLabel('另一本 2', '夏日物语'), '另一本 2');
  });
}
