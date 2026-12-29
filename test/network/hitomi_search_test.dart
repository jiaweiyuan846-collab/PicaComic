import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/network/hitomi_network/search.dart';

class _Search extends HitomiSearch {
  _Search(super.keyword);

  final queries = <String, List<int>>{
    'books': [9, 7, 5, 3, 1],
    'omit': [10, 7, 4],
    'more': [3, 1],
    'none': [],
  };

  @override
  Future<void> getTagIndexVersion() async {}

  @override
  Future<List<int>> getGalleryIdsForQuery(String query) async => queries[query]!;

  @override
  Future<List<int>> getGalleryIdsFromNozomi(
      String? area, String tag, String language) async {
    expect((area, tag, language), ('tag', 'female:sample', 'english'));
    return queries['books']!;
  }
}

class _CyclicIndex extends HitomiSearch {
  _CyclicIndex() : super('sample') {
    tagIndexVersion = 'test';
  }

  int calls = 0;
  final root = Node([Uint8List.fromList([2])], [[0, 8]], [42, 0]);

  @override
  Future<Node?> getNodeAtAddress(String field, int address) async =>
      ++calls > 3 ? null : root;

  @override
  Future<Uint8List?> getUrlAtRange(String url, List<int> range) async {
    calls++;
    return null;
  }
}

void main() {
  test('exclusions keep unlisted results and the remaining tail', () async {
    expect((await _Search('books -omit').search()).data, [9, 5, 3, 1]);
    expect((await _Search('books -none').search()).data, [9, 7, 5, 3, 1]);
    expect((await _Search('books -omit -more').search()).data, [9, 5]);
  });

  test('language plus a namespaced tag retains the full tag and exclusions',
      () async {
    final result = await _Search('female:sample language:english -more').search();
    expect(result.data, [9, 7, 5]);
  });

  test('cyclic index cannot keep fetching the same child', () async {
    final search = _CyclicIndex();
    await expectLater(search.bSearch('field', Uint8List.fromList([1]), search.root),
        throwsFormatException);
    expect(search.calls, 1);
  });

  test('reject invalid index lengths before requesting data', () async {
    final search = _CyclicIndex();
    for (final length in [0, -1, 100000001]) {
      await expectLater(
          search.getGalleryIdsFromData([0, length]), throwsFormatException);
    }
    expect(search.calls, 0);
  });

  test('index decoder respects byte offsets and keeps child positions', () async {
    final bytes = Uint8List(4 + 8 + 17 * 8);
    final data = ByteData.sublistView(bytes, 4);
    data.setUint64(8, 300);
    data.setUint64(16, 100);
    data.setUint64(24, 500);
    final node = await _Search('').decodeNodeData(Uint8List.sublistView(bytes, 4));
    expect(node!.subNodeAddresses.take(3), [300, 100, 500]);
  });
}
