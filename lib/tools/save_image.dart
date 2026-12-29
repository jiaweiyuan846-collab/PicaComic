import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_image_gallery_saver/flutter_image_gallery_saver.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/tools/file_type.dart';
import 'package:pica_comic/tools/io_extensions.dart' show FileExtension;
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:share_plus/share_plus.dart';

import '../foundation/app.dart';

///保存图片
void saveImage(File file) async {
  final imageSaver = ImageGallerySaver();
  var data = await file.readAsBytes();
  var type = detectFileType(data);
  var fileName = file.name;
  if(!fileName.contains('.')) {
    fileName += type.ext;
  }
  if (App.isAndroid || App.isIOS) {
    await imageSaver.saveImage(data);
    showToast(message: "已保存".tl);
  } else if (App.isDesktop) {
    try {
      final String? path =
          (await getSaveLocation(suggestedName: fileName))?.path;
      if (path != null) {
        final mimeType = type.mime;
        final XFile xFile =
            XFile.fromData(data, mimeType: mimeType, name: fileName);
        await xFile.saveTo(path);
      }
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Save Image", "$e\n$s");
    }
  }
}

/// [owner] identifies the comic, its chapter and page. Downloaded images are
/// only named by their page, without it one chapter or page could overwrite
/// another.
Future<String> persistentCurrentImage(File file, String owner) async {
  final prefix = md5.convert(utf8.encode(owner)).toString();
  var newFile = File("${App.dataPath}/images/$prefix-${file.name}");
  if (!await newFile.exists() || await newFile.length() == 0) {
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw const FileSystemException('Empty image');
    newFile.parent.createSync(recursive: true);
    newFile.replaceSync(bytes);
  }
  return newFile.path;
}

/// Whether [name] was made by [persistentCurrentImage] with an owner. Older
/// names may be shared by favorites of different comics.
bool hasImageOwner(String name) => RegExp(r'^[0-9a-f]{32}-').hasMatch(name);

void shareImage(File file) {
  Share.shareXFiles([XFile(file.path)]);
}
