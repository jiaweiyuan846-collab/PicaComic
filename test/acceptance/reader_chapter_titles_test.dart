import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

void main() {
  test('repeated Picacg chapter titles retain all chapter positions', () {
    const names = ['Intro', 'Part', 'Part', 'Intro'];
    final data = PicacgReadingData('Book', 'book', names);
    expect(data.eps.values, orderedEquals(names));
    expect(data.chapterCount, 4);
    expect(data.isLastChapter(2), isFalse);
    expect(data.isLastChapter(4), isTrue);
  });
}
