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
}
