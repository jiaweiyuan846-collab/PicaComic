import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/comic_source/comic_source.dart';

void main() {
  test('random categories honor the requested count', () {
    const category = RandomCategoryPart('group', ['a', 'b', 'c'], 2, 'search');
    expect(category.categories, hasLength(2));
    const none = RandomCategoryPart('group', ['a'], 0, 'search');
    expect(none.categories, isEmpty);
    final invalid = RandomCategoryPartWithRuntimeData(
        'group', () => ['a'], -1, 'search');
    expect(invalid.categories, isEmpty);
    final all = RandomCategoryPartWithRuntimeData(
        'group', () => ['a', 'b'], 5, 'search');
    expect(all.categories, ['a', 'b']);
  });
}
