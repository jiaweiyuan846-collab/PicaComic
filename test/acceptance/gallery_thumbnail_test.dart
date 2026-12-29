import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';

class _Image extends ImageProvider<_Image> {
  final stream = _Stream();

  @override
  Future<_Image> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_Image key, ImageDecoderCallback decode) =>
      stream;
}

class _Stream extends ImageStreamCompleter {
  bool get listening => hasListeners;
}

void main() {
  testWidgets('gallery thumbnails detach old and disposed streams',
      (tester) async {
    Future<void> show(_Image image) => tester.pumpWidget(MaterialApp(
        home: EhThumbnailLoader(image: image, width: 1, pageSize: 1, index: 0)));

    final first = _Image();
    final second = _Image();
    await show(first);
    // Drop the cache's own listener, leaving the thumbnail's listener.
    await first.evict();
    expect(first.stream.listening, isTrue);
    await show(second);
    expect(first.stream.listening, isFalse);
    await second.evict();
    expect(second.stream.listening, isTrue);
    await tester.pumpWidget(const SizedBox());
    expect(second.stream.listening, isFalse);
  });
}
