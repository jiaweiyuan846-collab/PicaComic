import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/library/search.dart';

void main() {
  test(
      'missing author, conflicting author, sequel, different length stay separate',
      () {
    final g = Groups();
    final works = [
      Edition(('a', '1'), 'ＡＢＣ [中文]', 'Author', '', 28),
      Edition(('b', '1'), 'abc', 'author', '', 29),
      Edition(('c', '1'), 'abc', '', '', 28),
      Edition(('d', '1'), 'ABC', 'other', '', 28),
      Edition(('e', '1'), 'ABC 2', 'author', '', 28),
      Edition(('f', '1'), 'ABC', 'author', '', 50),
      Edition(('a', '2'), 'ABC', 'author', '', 28),
    ];
    expect(g.build(works).map((e) => e.length), [2, 1, 1, 1, 1, 1]);
    g.apart(works[1].id);
    expect(g.build(works).length, 7);
    g.together([works[2].id, works[3].id]);
    expect(g.build(works)[2].length, 2);
    expect(languageOf('language:chinese'), '中文');
  });
  test('same default cover does not group unknown authors', () {
    Edition entry(String id) =>
        Edition((id, '1'), 'abc', '', 'https://host/default.jpg', 40);
    expect(entry('a').matches(entry('b')), isFalse);
  });
  test(
      'late completion cannot overwrite retry, other sources finish independently',
      () async {
    final gate = Completer<(List<String>, int?)>();
    final visits = <int>[];
    final slow = SearchLane<String>(
      'a',
      (page, _) async {
        visits.add(page);
        if (visits.length == 1) return gate.future;
        return (['v$page'], 2);
      },
      (s) => ('a', s),
      () {},
      timeout: const Duration(milliseconds: 10),
    );
    final fast = SearchLane<String>(
      'b',
      (page, _) async => (['ok'], 1),
      (s) => ('b', s),
      () {},
    );
    await Future.wait([slow.more(), slow.more(), fast.more()]);
    expect(fast.done, isTrue);
    expect(slow.failure, '超时');
    await slow.more();
    await slow.more();
    gate.complete((['old'], 1));
    expect(visits, [1, 1, 2]);
    expect(slow.items.values, ['v1', 'v2']);
    expect(slow.done, isTrue);
  });
  test('cancel discards old results', () async {
    final lane = SearchLane<int>(
      's',
      (page, _) async => ([1], 1),
      (n) => ('s', '$n'),
      () {},
    );
    final p = lane.more();
    lane.cancel();
    await p;
    expect(lane.items, isEmpty);
  });
}
