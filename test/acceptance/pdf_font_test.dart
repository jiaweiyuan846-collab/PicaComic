import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the PDF exporter can load its Windows font from the bundle', () async {
    final font = await rootBundle.load('fonts/NotoSansSC-Regular.ttf');
    expect(font.lengthInBytes, greaterThan(1000));
    expect(font.getUint32(0), 0x00010000);
  });
}
