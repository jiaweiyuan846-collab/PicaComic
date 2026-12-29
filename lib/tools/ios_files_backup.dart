import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/tools/image_check.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart' show directoriesOverlap, isUnfinishedDownload, sameContent;
import 'package:pica_comic/tools/page_files.dart';
import 'package:pica_comic/tools/translations.dart';

const String kIosFilesBackupFolderName = 'PicaComic_Backup';
const String kIosFilesMetadataFileName = 'pica_metadata.json';

/// Returns `<Documents>/PicaComic_Backup` exposed to the iOS Files app.
Future<Directory> getIosFilesBackupRoot() async {
  final docsDir = await getApplicationDocumentsDirectory();
  return Directory('${docsDir.path}${Platform.pathSeparator}$kIosFilesBackupFolderName');
}

/// Progress snapshot emitted while backing up comics to the iOS Files app.
class IosBackupProgress {
  final int totalComics;
  final int completedComics;
  final int copiedComics;
  final int skippedComics;
  final int failedComics;
  final int copiedFiles;
  final int skippedFiles;
  final String currentComicName;
  final int verifiedPages;
  final bool isDone;
  final bool isCancelled;
  final String? errorMessage;

  const IosBackupProgress({
    required this.totalComics,
    required this.completedComics,
    required this.copiedComics,
    required this.skippedComics,
    required this.failedComics,
    required this.copiedFiles,
    required this.skippedFiles,
    required this.currentComicName,
    this.verifiedPages = 0,
    this.isDone = false,
    this.isCancelled = false,
    this.errorMessage,
  });

  double get fraction {
    if (totalComics <= 0) return isDone ? 1.0 : 0.0;
    return (completedComics / totalComics).clamp(0.0, 1.0);
  }
}

enum _FileCopyOutcome {
  copied,
  skipped,
  cancelled,
}

class IosBackupCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

/// Entry point: back up all downloaded comics to the iOS Files app.
Future<void> backupAllComicsToIosFiles(BuildContext context) async {
  if (downloadManager.path == null) {
    await downloadManager.init();
  }
  final comics = DownloadManager().getAll();
  if (comics.isEmpty) {
    showToast(message: "没有已下载的漫画".tl);
    return;
  }
  if (!context.mounted) return;
  await showIosFilesBackupDialog(context, comics);
}

/// Entry point: show progress dialog and back up [comics] to `Documents/PicaComic_Backup`.
Future<void> showIosFilesBackupDialog(
  BuildContext context,
  List<DownloadedItem> comics,
) async {
  if (comics.isEmpty) {
    showToast(message: "没有已下载的漫画".tl);
    return;
  }
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => _IosFilesBackupDialog(comics: comics),
  );
}

/// Entry point: clear ONLY `Documents/PicaComic_Backup` with secondary confirmation.
Future<void> showClearIosFilesBackupDialog(BuildContext context) async {
  final backupRoot = await getIosFilesBackupRoot();
  if (!await backupRoot.exists()) {
    showToast(message: "「文件」App 备份目录为空".tl);
    return;
  }
  if (!context.mounted) return;
  showConfirmDialog(
    context,
    "清空「文件」App 备份目录".tl,
    "仅会删除「文件」App 中的 PicaComic_Backup 备份副本以释放存储空间，绝不会删除应用内原有已下载漫画。是否继续?".tl,
    () async {
      try {
        final deleted = await clearIosFilesBackup();
        if (deleted) {
          showToast(message: "已清空「文件」App 备份目录".tl);
        } else {
          showToast(message: "「文件」App 备份目录为空".tl);
        }
      } catch (e, s) {
        LogManager.addLog(LogLevel.error, "IO", "Failed to clear iOS backup\n$e\n$s");
        showToast(message: "清空备份目录失败".tl);
      }
    },
  );
}

/// Safely removes ONLY `Documents/PicaComic_Backup`.
/// Never touches `DownloadManager().path` (`Library/Application Support/download`).
Future<bool> clearIosFilesBackup() async {
  final backupRoot = await getIosFilesBackupRoot();
  final expectedSuffix = '${Platform.pathSeparator}$kIosFilesBackupFolderName';
  if (!backupRoot.path.endsWith(expectedSuffix) &&
      !backupRoot.path.endsWith('/$kIosFilesBackupFolderName')) {
    throw StateError('Refusing to clear unexpected path: ${backupRoot.path}');
  }
  final downloadPath = downloadManager.path;
  if (downloadPath != null &&
      directoriesOverlap(downloadPath, backupRoot.path)) {
    throw StateError('Refusing to delete active download directory.');
  }
  if (!await backupRoot.exists()) {
    return false;
  }
  await backupRoot.delete(recursive: true);
  return true;
}

/// Streams [comics] from `DownloadManager().path` into `Documents/PicaComic_Backup`.
/// Source files are read-only and never modified or deleted.
Future<IosBackupProgress> runIosFilesBackup({
  required List<DownloadedItem> comics,
  required IosBackupCancelToken cancelToken,
  required void Function(IosBackupProgress progress) onProgress,
}) async {
  final Directory backupRoot;
  final String downloadBasePath;
  try {
    if (downloadManager.path == null) await downloadManager.init();
    downloadBasePath = downloadManager.path ?? '';
    if (downloadBasePath.isEmpty) {
      throw StateError('Download directory is not initialized.');
    }
    backupRoot = await getIosFilesBackupRoot();
    if (directoriesOverlap(downloadBasePath, backupRoot.path)) {
      throw StateError('Backup and download directories overlap.');
    }
    await backupRoot.create(recursive: true);
  } catch (e) {
    final err = IosBackupProgress(
      totalComics: comics.length,
      completedComics: 0,
      copiedComics: 0,
      skippedComics: 0,
      failedComics: comics.length,
      copiedFiles: 0,
      skippedFiles: 0,
      currentComicName: '',
      isDone: true,
      errorMessage: e.toString(),
    );
    onProgress(err);
    return err;
  }

  final usedLowerFolderNames = <String>{};
  int completedComics = 0;
  int copiedComics = 0;
  int skippedComics = 0;
  int failedComics = 0;
  int copiedFiles = 0;
  int skippedFiles = 0;
  int ignoredAttachments = 0, unsupportedImages = 0;
  String currentComicName = '';
  int verifiedPages = 0;
  DateTime lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);

  void emit({bool force = false, bool isDone = false, bool isCancelled = false}) {
    final now = DateTime.now();
    if (!force && now.difference(lastUiEmit).inMilliseconds < 150) {
      return;
    }
    lastUiEmit = now;
    onProgress(
      IosBackupProgress(
        totalComics: comics.length,
        completedComics: completedComics,
        copiedComics: copiedComics,
        skippedComics: skippedComics,
        failedComics: failedComics,
        copiedFiles: copiedFiles,
        skippedFiles: skippedFiles,
        currentComicName: currentComicName,
        verifiedPages: verifiedPages,
        isDone: isDone,
        isCancelled: isCancelled,
      ),
    );
  }

  for (final comic in comics) {
    if (cancelToken.isCancelled) {
      break;
    }
    currentComicName = comic.name;
    verifiedPages = 0;
    emit(force: true);

    _BookUpdate? pending;
    try {
      final srcDir = await _resolveSourceComicDir(downloadBasePath, comic);
      if (srcDir == null || !await srcDir.exists()) {
        failedComics++;
        completedComics++;
        LogManager.addLog(
          LogLevel.error,
          "IO",
          "iOS backup skipped missing comic directory for id=${comic.id} name=${comic.name}",
        );
        emit(force: true);
        continue;
      }

      final update = pending = _BookUpdate(await backupRoot.createTemp('.pica-'));
      final requiredPages = <String>{};
      final layout = DownloadManager.expectedLayout(comic);
      final chapters = layout.chapters ?? const [0];
      if (chapters.isEmpty) throw const FormatException('No chapters');
      for (final chapter in chapters) {
        final dir = chapter == 0 ? srcDir : Directory('${srcDir.path}/$chapter');
        final pages = pageFiles(dir);
        if (pages.isEmpty || pages.length < (layout.pageCount ?? 1)) {
          throw const FormatException('Missing comic pages');
        }
        for (var i = 0; i < pages.length; i++) {
          final page = pages[i];
          if (page == null) throw const FormatException('Missing comic page');
          requiredPages.add(page.absolute.uri.toString());
        }
      }

      final folderName = await _resolveComicDestFolderName(
        backupRoot: backupRoot,
        comic: comic,
        usedLowerNames: usedLowerFolderNames,
      );
      final destComicDir = Directory(
        '${backupRoot.path}${Platform.pathSeparator}$folderName',
      );
      update.checkFolder(destComicDir);

      final entries = await srcDir.list(followLinks: false).toList();
      final coverFiles = <File>[];
      final rootRegularFiles = <File>[];
      final numericEpDirs = <Directory>[];
      final otherSubDirs = <Directory>[];

      for (final entity in entries) {
        final name = entity.name;
        if (_skipBackupEntry(entity)) {
          continue;
        }
        if (entity is File) {
          final lower = name.toLowerCase();
          if (lower.startsWith('cover.')) {
            coverFiles.add(entity);
          } else if (lower != 'info.json') {
            rootRegularFiles.add(entity);
          }
        } else if (entity is Directory) {
          if (int.tryParse(name) != null) {
            numericEpDirs.add(entity);
          } else {
            otherSubDirs.add(entity);
          }
        }
      }

      numericEpDirs.sort(
        (a, b) => int.parse(a.name).compareTo(int.parse(b.name)),
      );
      otherSubDirs.sort((a, b) => _compareFileNames(a.name, b.name));
      rootRegularFiles.sort((a, b) => _compareFileNames(a.name, b.name));
      coverFiles.sort((a, b) => _compareFileNames(a.name, b.name));

      final chapterEntries = <Map<String, dynamic>>[];
      final epFolderByDirPath = <String, String>{};
      if (numericEpDirs.isNotEmpty) {
        final maxEp = numericEpDirs.map((d) => int.parse(d.name)).reduce(max);
        final padWidth = max(3, maxEp.toString().length);
        final usedEpLowerNames = <String>{};
        for (final epDir in numericEpDirs) {
          final epNum = int.parse(epDir.name);
          final epIndex = epNum - 1;
          final rawEpTitle =
              (epIndex >= 0 && epIndex < comic.eps.length) ? comic.eps[epIndex].trim() : '';
          final displayTitle = rawEpTitle.isEmpty ? 'Chapter $epNum' : rawEpTitle;
          final safeEpTitle = _safeSegment(displayTitle, 'Chapter $epNum', maxBytes: 120);
          final prefix = epNum.toString().padLeft(padWidth, '0');
          var epFolder = '${prefix}_$safeEpTitle';
          int dup = 2;
          while (usedEpLowerNames.contains(epFolder.toLowerCase())) {
            epFolder = '${prefix}_${safeEpTitle}_$dup';
            dup++;
          }
          usedEpLowerNames.add(epFolder.toLowerCase());
          epFolderByDirPath[epDir.path] = epFolder;
          chapterEntries.add({
            'index': epNum,
            'title': displayTitle,
            'folder': epFolder,
          });
        }
      }

      final metadataFile = File(
        '${destComicDir.path}${Platform.pathSeparator}$kIosFilesMetadataFileName',
      );
      update.watch(metadataFile);
      final hadMetadataBefore = metadataFile.existsSync();
      if (hadMetadataBefore && await _readMetadataComicId(metadataFile) != comic.id) {
        throw StateError('Backup owner changed');
      }

      int copiedInComic = 0;
      int skippedInComic = 0;
      bool cancelledMidComic = false;

      Future<bool> copyOne(File src, File dst) async {
        final key = src.absolute.uri.toString();
        final outcome = await _copyFileStreaming(
          src,
          dst,
          update,
          requiredPage: requiredPages.contains(key),
          onUnsupported: () => unsupportedImages++,
          onBadAttachment: () => ignoredAttachments++,
          isCancelled: () => cancelToken.isCancelled,
        );
        switch (outcome) {
          case _FileCopyOutcome.copied:
            copiedInComic++;
          case _FileCopyOutcome.skipped:
            skippedInComic++;
          case _FileCopyOutcome.cancelled:
            cancelledMidComic = true;
            return false;
        }
        final isPage = requiredPages.remove(key);
        if (isPage) verifiedPages++;
        emit(force: isPage && (verifiedPages == 1 || requiredPages.isEmpty));
        return true;
      }

      // 1. Copy cover file(s)
      for (final cover in coverFiles) {
        final dst = File('${destComicDir.path}${Platform.pathSeparator}${cover.name}');
        if (!await copyOne(cover, dst)) {
          break;
        }
      }

      // 2. Copy chapter directories (multi-episode comics)
      if (!cancelledMidComic) {
        for (final epDir in numericEpDirs) {
          if (cancelToken.isCancelled) {
            cancelledMidComic = true;
            break;
          }
          final epFolderName = epFolderByDirPath[epDir.path]!;
          final destEpDir = Directory(
            '${destComicDir.path}${Platform.pathSeparator}$epFolderName',
          );
          update.checkFolder(destEpDir);

          final epFiles = (await epDir.list(followLinks: false).toList())
              .whereType<File>()
              .where((f) => !_skipBackupEntry(f))
              .toList()
            ..sort((a, b) => _compareFileNames(a.name, b.name));

          for (final file in epFiles) {
            final dst = File('${destEpDir.path}${Platform.pathSeparator}${file.name}');
            if (!await copyOne(file, dst)) {
              break;
            }
          }
          if (cancelledMidComic) {
            break;
          }
        }
      }

      // 3. Copy any non-numeric subdirectories (defensive fallback)
      if (!cancelledMidComic) {
        for (final subDir in otherSubDirs) {
          if (cancelToken.isCancelled) {
            cancelledMidComic = true;
            break;
          }
          final safeSubName = _safeSegment(subDir.name, 'sub', maxBytes: 120);
          final destSubDir = Directory(
            '${destComicDir.path}${Platform.pathSeparator}$safeSubName',
          );
          update.checkFolder(destSubDir);
          final ok = await _copyDirectoryRecursive(
            subDir,
            destSubDir,
            copyOne: copyOne,
            isCancelled: () => cancelToken.isCancelled,
          );
          if (!ok) {
            cancelledMidComic = true;
            break;
          }
        }
      }

      // 4. Copy flat root images (single-chapter comics)
      if (!cancelledMidComic) {
        for (final file in rootRegularFiles) {
          final dst = File('${destComicDir.path}${Platform.pathSeparator}${file.name}');
          if (!await copyOne(file, dst)) {
            break;
          }
        }
      }

      if (cancelledMidComic || cancelToken.isCancelled) {
        break;
      }

      if (requiredPages.isNotEmpty) throw const FormatException('Missing pages');
      if (!hadMetadataBefore || copiedInComic > 0 ||
          !await _isMetadataComplete(metadataFile, comic.id)) {
        final marker = update.stage(metadataFile);
        await _writeComicMetadata(
          metadataFile: marker,
          comic: comic,
          chapters: chapterEntries,
          complete: true,
        );
        if (!await _isMetadataComplete(marker, comic.id)) {
          throw const FormatException('Incomplete backup metadata');
        }
        if (cancelToken.isCancelled) break;
        if (downloadManager.path != downloadBasePath ||
            downloadManager.getDirectory(comic.id) != srcDir.name) {
          throw StateError('Download directory changed');
        }
        update.publish(metadataFile);
      }

      copiedFiles += copiedInComic;
      skippedFiles += skippedInComic;
      if (copiedInComic > 0) {
        copiedComics++;
      } else {
        skippedComics++;
      }
      completedComics++;
      emit(force: true);
    } catch (e, s) {
      failedComics++;
      completedComics++;
      LogManager.addLog(
        LogLevel.error,
        "IO",
        "Failed to back up comic id=${comic.id} name=${comic.name}\n$e\n$s",
      );
      emit(force: true);
    } finally {
      await pending?.clean();
    }
  }

  final warnings = [
    if (ignoredAttachments > 0) '已跳过 $ignoredAttachments 张损坏的封面或重复图片，保留原有副本',
    if (unsupportedImages > 0) '$unsupportedImages 张图片无法在本机解码，已按原样备份',
  ];
  final finalProgress = IosBackupProgress(
    errorMessage: warnings.isEmpty ? null : warnings.join('\n'),
    totalComics: comics.length,
    completedComics: completedComics,
    copiedComics: copiedComics,
    skippedComics: skippedComics,
    failedComics: failedComics,
    copiedFiles: copiedFiles,
    skippedFiles: skippedFiles,
    currentComicName: currentComicName,
    isDone: true,
    isCancelled: cancelToken.isCancelled,
  );
  onProgress(finalProgress);
  return finalProgress;
}

Future<bool> _copyDirectoryRecursive(
  Directory srcDir,
  Directory dstDir, {
  required Future<bool> Function(File src, File dst) copyOne,
  required bool Function() isCancelled,
}) async {
  final type = FileSystemEntity.typeSync(dstDir.path, followLinks: false);
  if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.directory) {
    throw const FileSystemException('Unsafe backup folder');
  }
  final entries = await srcDir.list(followLinks: false).toList()
    ..sort((a, b) => _compareFileNames(a.name, b.name));
  for (final entity in entries) {
    if (isCancelled()) return false;
    if (_skipBackupEntry(entity)) continue;
    if (entity is File) {
      final dst = File('${dstDir.path}${Platform.pathSeparator}${entity.name}');
      if (!await copyOne(entity, dst)) {
        return false;
      }
    } else if (entity is Directory) {
      final childDst = Directory(
        '${dstDir.path}${Platform.pathSeparator}${_safeSegment(entity.name, 'dir', maxBytes: 120)}',
      );
      if (!await _copyDirectoryRecursive(
        entity,
        childDst,
        copyOne: copyOne,
        isCancelled: isCancelled,
      )) {
        return false;
      }
    }
  }
  return true;
}

Future<Directory?> _resolveSourceComicDir(
  String downloadBasePath,
  DownloadedItem comic,
) async {
  final candidates = <String>[];
  try {
    candidates.add(downloadManager.getDirectory(comic.id));
  } catch (_) {
    // Fallback to comic.directory if DB lookup fails
  }
  if (comic.directory != null && comic.directory!.isNotEmpty) {
    if (!candidates.contains(comic.directory!)) {
      candidates.add(comic.directory!);
    }
  }
  for (final rel in candidates) {
    final dir = Directory('$downloadBasePath${Platform.pathSeparator}$rel');
    if (await dir.exists()) {
      return dir;
    }
  }
  return null;
}

Future<String> _resolveComicDestFolderName({
  required Directory backupRoot,
  required DownloadedItem comic,
  required Set<String> usedLowerNames,
}) async {
  final shortId = _shortId(comic.id);
  final baseName = _safeSegment(comic.name, 'comic_$shortId', maxBytes: 180);

  Future<bool> canUse(String candidate) async {
    if (usedLowerNames.contains(candidate.toLowerCase())) {
      return false;
    }
    final dir = Directory('${backupRoot.path}${Platform.pathSeparator}$candidate');
    if (!await dir.exists()) {
      return true;
    }
    final existingId = await _readMetadataComicId(
      File('${dir.path}${Platform.pathSeparator}$kIosFilesMetadataFileName'),
    );
    return existingId == comic.id;
  }

  if (await canUse(baseName)) {
    usedLowerNames.add(baseName.toLowerCase());
    return baseName;
  }

  final withId = '${baseName}_$shortId';
  if (await canUse(withId)) {
    usedLowerNames.add(withId.toLowerCase());
    return withId;
  }

  int counter = 2;
  while (true) {
    final fallback = '${baseName}_${shortId}_$counter';
    if (await canUse(fallback)) {
      usedLowerNames.add(fallback.toLowerCase());
      return fallback;
    }
    counter++;
  }
}

Future<String?> _readMetadataComicId(File metadataFile) async {
  try {
    if (!await metadataFile.exists()) return null;
    final raw = await metadataFile.readAsString();
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      final id = decoded['id'];
      return id is String ? id : null;
    }
  } catch (_) {
    // Treat malformed metadata as unknown owner to avoid overwriting
  }
  return null;
}

Future<bool> _isMetadataComplete(File metadataFile, String comicId) async {
  try {
    if (!await metadataFile.exists()) return false;
    final raw = await metadataFile.readAsString();
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      return decoded['id'] == comicId && decoded['complete'] == true;
    }
  } catch (_) {
    return false;
  }
  return false;
}

Future<void> _writeComicMetadata({
  required File metadataFile,
  required DownloadedItem comic,
  required List<Map<String, dynamic>> chapters,
  required bool complete,
}) async {
  final sourceName = comic is CustomDownloadedItem ? comic.sourceName : null;
  final data = <String, dynamic>{
    'id': comic.id,
    'title': comic.name,
    'subtitle': comic.subTitle,
    'type': comic.type.name,
    if (sourceName != null) 'sourceName': sourceName,
    'tags': comic.tags,
    'downloadedEps': comic.downloadedEps,
    'chapters': chapters,
    'complete': complete,
    'backupUpdatedAt': DateTime.now().toUtc().toIso8601String(),
  };
  final encoded = const JsonEncoder.withIndent('  ').convert(data);
  metadataFile.replaceWithStringSync(encoded);
}

bool _skipBackupEntry(FileSystemEntity entry) =>
    entry.name.startsWith('.') ||
    entry.name.endsWith('.pica_part') ||
    isUnfinishedDownload(entry);

/// Stage only changed files. Move the old completion marker out first, and
/// restore it last on rollback, so it never describes a half-published book.
class _BookUpdate {
  _BookUpdate(this.work);

  final Directory work;
  final _watched = <String, FileStat>{};
  final _files = <String, File>{};
  bool _keepOld = false;

  void checkFolder(Directory directory) {
    final type = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (type != FileSystemEntityType.directory &&
        type != FileSystemEntityType.notFound) {
      throw const FileSystemException('Unsafe backup folder');
    }
  }

  void watch(File file) {
    if (FileSystemEntity.isLinkSync(file.path)) {
      throw const FileSystemException('Unexpected link');
    }
    _watched.putIfAbsent(file.path, file.statSync);
  }

  File stage(File dst) {
    if (_files.containsKey(dst.path)) throw StateError('Duplicate backup file');
    return _files[dst.path] = File('${work.path}/new-${_files.length}');
  }

  void publish(File marker) {
    for (final entry in _watched.entries) {
      final current = FileStat.statSync(entry.key);
      final old = entry.value;
      if (current.type != old.type || current.size != old.size ||
          current.modified != old.modified || FileSystemEntity.isLinkSync(entry.key)) {
        throw const FileSystemException('Files changed during backup');
      }
    }
    final saved = <String, File>{};
    final written = <File>[];
    void save(File file) {
      if (file.existsSync()) {
        final backup = file.renameSync('${work.path}/old-${saved.length}');
        saved[file.path] = backup;
      }
    }

    try {
      save(marker);
      for (final entry in _files.entries) {
        final dst = File(entry.key);
        dst.parent.createSync(recursive: true);
        if (dst.path != marker.path) save(dst);
        written.add(entry.value.renameSync(dst.path));
      }
    } catch (_) {
      _keepOld = true;
      for (final file in written.reversed) {
        file.deleteSync();
      }
      for (final path in saved.keys.toList().reversed) {
        saved[path]!.renameSync(path);
      }
      _keepOld = false;
      rethrow;
    }
  }

  Future<void> clean() async {
    if (!_keepOld) await work.deleteIgnoreError(recursive: true);
  }
}

Future<_FileCopyOutcome> _copyFileStreaming(
  File src,
  File dst,
  _BookUpdate update, {
  required bool requiredPage,
  required void Function() onUnsupported,
  required void Function() onBadAttachment,
  required bool Function() isCancelled,
}) async {
  if (isCancelled()) return _FileCopyOutcome.cancelled;
  update.watch(src);
  update.watch(dst);
  final same = await dst.exists() && await sameContent(src, dst);
  final candidate = same ? dst : update.stage(dst);
  if (!same) {
    final output = await candidate.open(mode: FileMode.writeOnly);
    try {
      await for (final chunk in src.openRead()) {
        if (isCancelled()) return _FileCopyOutcome.cancelled;
        await output.writeFrom(chunk);
      }
      await output.flush();
    } finally {
      await output.close();
    }
    if (!await sameContent(src, candidate)) {
      throw const FileSystemException('Incomplete backup file');
    }
  }
  if (isCancelled()) return _FileCopyOutcome.cancelled;
  if (isImageName(src.name) || pageNumber(src.name) != null) {
    switch (await inspectBackupImage(await candidate.readAsBytes())) {
      case BackupImage.valid:
        break;
      case BackupImage.unsupported:
        onUnsupported();
      case BackupImage.damaged:
        if (requiredPage) throw const FormatException('Damaged backup image');
        if (!same) update._files.remove(dst.path);
        onBadAttachment();
        return _FileCopyOutcome.skipped;
    }
  }
  return same ? _FileCopyOutcome.skipped : _FileCopyOutcome.copied;
}

String _shortId(String id) {
  return md5.convert(utf8.encode(id)).toString().substring(0, 8);
}

String _safeSegment(String raw, String fallback, {int maxBytes = 180}) {
  var cleaned = raw
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // Strip leading/trailing dots to avoid hidden files or invalid Windows names.
  cleaned = cleaned.replaceAll(RegExp(r'^\.+|\.+$'), '').trim();
  if (cleaned.isEmpty) {
    cleaned = fallback;
  }
  while (utf8.encode(cleaned).length > maxBytes && cleaned.length > 1) {
    cleaned = cleaned.substring(0, cleaned.length - 1).trim();
  }
  cleaned = cleaned.replaceAll(RegExp(r'\.+$'), '').trim();
  return cleaned.isEmpty ? fallback : cleaned;
}

int _compareFileNames(String a, String b) {
  final stemA = a.replaceFirst(RegExp(r'\.[^.]+$'), '');
  final stemB = b.replaceFirst(RegExp(r'\.[^.]+$'), '');
  final numA = int.tryParse(stemA);
  final numB = int.tryParse(stemB);
  if (numA != null && numB != null) {
    final cmp = numA.compareTo(numB);
    if (cmp != 0) return cmp;
  }
  return a.compareTo(b);
}

class _IosFilesBackupDialog extends StatefulWidget {
  const _IosFilesBackupDialog({required this.comics});

  final List<DownloadedItem> comics;

  @override
  State<_IosFilesBackupDialog> createState() => _IosFilesBackupDialogState();
}

class _IosFilesBackupDialogState extends State<_IosFilesBackupDialog> {
  final _cancelToken = IosBackupCancelToken();
  late IosBackupProgress _progress;
  bool _cancelling = false;

  @override
  void initState() {
    super.initState();
    _progress = IosBackupProgress(
      totalComics: widget.comics.length,
      completedComics: 0,
      copiedComics: 0,
      skippedComics: 0,
      failedComics: 0,
      copiedFiles: 0,
      skippedFiles: 0,
      currentComicName: widget.comics.first.name,
    );
    Future.microtask(_start);
  }

  Future<void> _start() async {
    await runIosFilesBackup(
      comics: widget.comics,
      cancelToken: _cancelToken,
      onProgress: (progress) {
        if (!mounted) return;
        setState(() {
          _progress = progress;
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final title = _progress.isDone
        ? (_progress.isCancelled ? "已取消备份".tl : "备份完成".tl)
        : "正在备份到「文件」App".tl;

    return PopScope(
      canPop: _progress.isDone,
      child: AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 340,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: _progress.fraction),
              const SizedBox(height: 12),
              Text(
                "进度: @done / @total".tlParams({
                  'done': _progress.completedComics.toString(),
                  'total': _progress.totalComics.toString(),
                }),
              ),
              const SizedBox(height: 6),
              if (!_progress.isDone && _progress.currentComicName.isNotEmpty)
                Text(
                  "当前漫画: @name".tlParams({
                    'name': '已核对 ${_progress.verifiedPages} 页 · '
                        '${_progress.currentComicName}',
                  }),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              if (_progress.errorMessage != null) ...[
                const SizedBox(height: 6),
                Text(
                  _progress.errorMessage!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                "新复制: @copied 本  跳过: @skipped 本  失败: @failed 本".tlParams({
                  'copied': _progress.copiedComics.toString(),
                  'skipped': _progress.skippedComics.toString(),
                  'failed': _progress.failedComics.toString(),
                }),
              ),
              const SizedBox(height: 4),
              Text(
                "文件明细: 复制 @copied / 跳过 @skipped".tlParams({
                  'copied': _progress.copiedFiles.toString(),
                  'skipped': _progress.skippedFiles.toString(),
                }),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (_progress.isDone) ...[
                const SizedBox(height: 10),
                Text(
                  "保存位置:「文件」App → 我的 iPhone → Pica Comic → PicaComic_Backup".tl,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (!_progress.isDone)
            TextButton(
              onPressed: _cancelling
                  ? null
                  : () {
                      setState(() {
                        _cancelling = true;
                      });
                      _cancelToken.cancel();
                    },
              child: Text(_cancelling ? "正在取消...".tl : "取消".tl),
            )
          else
            FilledButton(
              onPressed: () => App.back(context),
              child: Text("完成".tl),
            ),
        ],
      ),
    );
  }
}
