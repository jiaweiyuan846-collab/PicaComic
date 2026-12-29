import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:pdf/widgets.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/tools/page_files.dart';

Future<void> createPdfFromComic({
  required String title,
  required String comicPath,
  required String savePath,
  required ByteData font,
  List<String>? chapters,
  List<int>? chapterIndexes,
}) async{
  final pdf = Document(
    theme: ThemeData(
      defaultTextStyle: TextStyle(
        font: Font.ttf(font)
      )
    )
  );

  // add cover
  final cover = File("$comicPath/cover.jpg");
  final imageData = cover.existsSync() ? cover.readAsBytesSync() : null;
  pdf.addPage(Page(
    build: (Context context) {
      return Column(
        children: [
          SizedBox(
            width: double.infinity,
            height: 100,
            child: Center(
              child: Text(title, style: const TextStyle(fontSize: 20)),
            )
          ),
          if (imageData != null && imageData.isNotEmpty)
            Expanded(
              child: Image(MemoryImage(imageData), fit: BoxFit.contain)
            )
        ]
      );
    },
  ));

  void addPages(Map<int, File> pages) {
    if (pages.isEmpty) throw const FormatException('No comic pages');
    for (final index in pages.keys.toList()..sort()) {
      final bytes = pages[index]!.readAsBytesSync();
      pdf.addPage(Page(
        build: (_) => Image(MemoryImage(bytes), fit: BoxFit.contain),
      ));
    }
  }

  final pages = pageFiles(Directory(comicPath));
  if (pages.isNotEmpty) {
    addPages(pages);
  } else {
    if (chapterIndexes == null || chapterIndexes.isEmpty) {
      throw const FormatException('No comic pages');
    }
    for (final index in chapterIndexes) {
      final directory = Directory("$comicPath/${index + 1}");
      if (chapters != null && index >= 0 && index < chapters.length) {
        final title = chapters[index];
        pdf.addPage(Page(
          build: (_) => Center(
            child: Text(title, style: const TextStyle(fontSize: 20)),
          ),
        ));
      }
      addPages(pageFiles(directory));
    }
  }

  final file = File(savePath);
  file.writeAsBytesSync(await pdf.save());
}

Future<void> createPdfFromComicWithIsolate({
  required String title,
  required String comicPath,
  required String savePath,
  List<String>? chapters,
  List<int>? chapterIndexes,
}) async{
  var fontData = await _loadFont();

  return Isolate.run(() => createPdfFromComic(
    title: title,
    comicPath: comicPath,
    savePath: savePath,
    font: fontData,
    chapters: chapters,
    chapterIndexes: chapterIndexes
  ));
}

Future<ByteData> _loadFont() async{
  if(Platform.isWindows) {
    return await rootBundle.load("fonts/NotoSansSC-Regular.ttf");
  }
  var fontFile = File("${App.dataPath}/font.ttf");
  if(!fontFile.existsSync()){
    throw Exception("Font file not found");
  }
  return fontFile.readAsBytes().then((value) => ByteData.sublistView(value));
}