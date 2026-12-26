import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;

import 'search.dart';

class PrintPage {
  final String path, digest;
  final int bytes, modified, width, height, hash;
  const PrintPage(
    this.path,
    this.bytes,
    this.modified,
    this.digest,
    this.width,
    this.height,
    this.hash,
  );
  bool get valid => width > 0 && height > 0 && digest.isNotEmpty;
  List<Object> encode() => [path, bytes, modified, digest, width, height, hash];
  factory PrintPage.read(List v) =>
      PrintPage(v[0], v[1], v[2], v[3], v[4], v[5], v[6]);
  bool same(PrintPage other) => valid && other.valid && digest == other.digest;
  // Nearly uniform pages are unreliable perceptual anchors.
  bool get informative {
    var bits = hash;
    for (int n = 0; n < 8; n++) {
      if (bits == 0) return false;
      bits &= bits - 1;
    }
    return true;
  }

  bool similar(PrintPage other) {
    if (!valid || !other.valid) return false;
    if (same(other)) return true;
    if (!informative ||
        !other.informative ||
        (width * other.height / (height * other.width) - 1).abs() > .08) {
      return false;
    }
    var diff = hash ^ other.hash;
    for (var i = 0; i < 7 && diff != 0; i++) {
      diff &= diff - 1;
    }
    return diff == 0;
  }
}

PrintPage fingerprint(File file, String path, FileStat stat) {
  String digest = '';
  try {
    if (stat.size > 32 * 1024 * 1024 || stat.size == 0) {
      throw const FormatException();
    }
    final bytes = file.readAsBytesSync();
    digest = sha256.convert(bytes).toString();
    final decoder = img.findDecoderForData(bytes);
    final info = decoder?.startDecode(bytes);
    if (info == null ||
        info.width * info.height > 24000000 ||
        info.numFrames > 1) {
      throw const FormatException();
    }
    final image = decoder!.decodeFrame(0)!;
    final small = img.copyResize(
      image,
      width: 9,
      height: 8,
      interpolation: img.Interpolation.average,
    );
    var hash = 0;
    for (int y = 0; y < 8; y++) {
      for (int x = 0; x < 8; x++) {
        hash = (hash << 1) |
            (small.getPixel(x, y).luminance >
                    small.getPixel(x + 1, y).luminance + 2
                ? 1
                : 0);
      }
    }
    return PrintPage(
      path,
      stat.size,
      stat.modified.microsecondsSinceEpoch,
      digest,
      image.width,
      image.height,
      hash,
    );
  } catch (_) {
    return PrintPage(
      path,
      stat.size,
      stat.modified.microsecondsSinceEpoch,
      digest,
      0,
      0,
      0,
    );
  }
}

class Volume {
  final String id, title, source, language, directory;
  final List<PrintPage> pages;
  final int bytes;
  final bool unsafe;
  Volume(
    this.id,
    this.title,
    this.source,
    this.language,
    this.directory,
    this.pages,
    this.bytes,
    this.unsafe,
  );
  bool get complete =>
      !unsafe && pages.isNotEmpty && pages.every((p) => p.valid);
}

typedef BookInput = ({
  String id,
  String title,
  String source,
  String language,
  String directory,
});

typedef ExpectedLayout = ({List<int>? chapters, int? pageCount});

final _expectedLayouts = <(String, String), ExpectedLayout>{};

void registerExpectedLayout(String root, String id, ExpectedLayout layout) {
  _expectedLayouts[(root, id)] = layout;
}

void clearExpectedLayouts([String? root]) {
  if (root == null) {
    _expectedLayouts.clear();
  } else {
    _expectedLayouts.removeWhere((k, _) => k.$1 == root);
  }
}

ExpectedLayout? lookupExpectedLayout(String root, String id) =>
    _expectedLayouts[(root, id)];

bool matchesExpectedLayout(
  Map<int, int> foundChapters,
  ExpectedLayout expected,
) {
  if (expected.chapters != null) {
    final expectedSet = expected.chapters!.toSet();
    if (expectedSet.isEmpty || foundChapters.containsKey(0)) return false;
    return foundChapters.length == expectedSet.length &&
        expectedSet.every((ch) => (foundChapters[ch] ?? 0) > 0);
  }
  if (foundChapters.keys.any((k) => k != 0)) return false;
  if (expected.pageCount != null &&
      (foundChapters[0] ?? 0) < expected.pageCount!) {
    return false;
  }
  return true;
}

bool volumeMatchesExpected(Volume v, ExpectedLayout expected) {
  final foundChapters = <int, int>{};
  for (final p in v.pages) {
    final slash = p.path.indexOf('/');
    final chapter = slash == -1 ? 0 : (int.tryParse(p.path.substring(0, slash)) ?? -1);
    if (chapter < 0) return false;
    foundChapters[chapter] = (foundChapters[chapter] ?? 0) + 1;
  }
  return matchesExpectedLayout(foundChapters, expected);
}

String childPath(String root, String name, {int? recycled}) {
  if (name.isEmpty ||
      name.trim().isEmpty ||
      (name.startsWith('.') &&
          (recycled == null || name != '.pica-recycle-$recycled')) ||
      name.contains(RegExp(r'[/\\:\x00]'))) {
    throw const FormatException('目录异常');
  }
  var resolved = name;
  if (Platform.isWindows) {
    final stripped = name.replaceFirst(RegExp(r'[.\s]+$'), '');
    if (stripped.isNotEmpty) resolved = stripped;
  }
  final path = '$root/$resolved';
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw const FormatException('目录缺失或链接');
  }
  return path;
}

Volume scanVolume(
  String root,
  BookInput book,
  Directory? cache, {
  int? recycled,
  ExpectedLayout? expected,
}) =>
    scanPages(root, book, cache, recycled: recycled, expected: expected).last!;

/// Yields null after each page, when no file is open, and the result last.
Iterable<Volume?> scanPages(
  String root,
  BookInput book,
  Directory? cache, {
  int? recycled,
  ExpectedLayout? expected,
  void Function(int)? progress,
}) sync* {
  final dir = childPath(root, book.directory, recycled: recycled);
  final old = <String, PrintPage>{};
  final index = cache == null
      ? null
      : File(
          '${cache.path}/${sha256.convert(utf8.encode('$dir/${book.id}'))}.json',
        );
  if (index != null && index.existsSync()) {
    try {
      for (final row in jsonDecode(index.readAsStringSync()) as List) {
        final page = PrintPage.read(row);
        old[page.path] = page;
      }
    } catch (_) {
      old.clear();
    }
  }
  final pages = <(int, int, PrintPage)>[];
  final chapterDirs = <int>{};
  int bytes = 0;
  bool unsafe = false;
  final components = RegExp(r'^(?:(\d+)/)?(\d+)\.[a-zA-Z0-9]+$');
  for (final entry in Directory(
    dir,
  ).listSync(recursive: true, followLinks: false)) {
    final relative = entry.path.substring(dir.length + 1).replaceAll('\\', '/');
    if (entry is Directory) {
      final ep = int.tryParse(relative);
      if (ep == null || ep <= 0) {
        unsafe = true;
      } else {
        chapterDirs.add(ep);
      }
      continue;
    }
    if (entry is! File) {
      unsafe = true;
      continue;
    }
    final stat = entry.statSync();
    bytes += stat.size;
    if (RegExp(
      r'^cover\.(jpg|jpeg|png|webp)$',
      caseSensitive: false,
    ).hasMatch(relative)) {
      continue;
    }
    final match = components.firstMatch(relative);
    if (match == null) {
      unsafe = true;
      continue;
    }
    final cached = old[relative];
    final page = cached != null &&
            cached.valid &&
            cached.bytes == stat.size &&
            cached.modified == stat.modified.microsecondsSinceEpoch
        ? cached
        : fingerprint(entry, relative, stat);
    pages.add((int.parse(match[1] ?? '0'), int.parse(match[2]!), page));
    if (pages.length % 12 == 0) progress?.call(pages.length);
    yield null;
  }
  pages.sort(
    (a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1),
  );
  int previous = -1, number = -1;
  final foundChapters = <int, int>{};
  for (final (chapter, page, _) in pages) {
    if (chapter != previous) number = -1;
    if (page != number + 1) unsafe = true;
    number = page;
    previous = chapter;
    foundChapters[chapter] = (foundChapters[chapter] ?? 0) + 1;
  }
  if (chapterDirs.any((ep) => !foundChapters.containsKey(ep))) {
    unsafe = true;
  }
  if (chapterDirs.isNotEmpty && foundChapters.containsKey(0)) {
    unsafe = true;
  }
  final layout = expected ??
      (recycled == null ? lookupExpectedLayout(root, book.id) : null);
  if (layout != null && !matchesExpectedLayout(foundChapters, layout)) {
    unsafe = true;
  }
  final list = pages.map((e) => e.$3).toList();
  if (index != null) {
    try {
      cache!.createSync(recursive: true);
      final tmp = File('${index.path}.tmp');
      tmp.writeAsStringSync(jsonEncode(list.map((e) => e.encode()).toList()));
      tmp.renameSync(index.path);
    } on FileSystemException {
      /* cache is optional */
    }
  }
  yield Volume(
    book.id,
    book.title,
    book.source,
    book.language,
    book.directory,
    list,
    bytes,
    unsafe,
  );
}

typedef Pairing = (int?, int?);

/// Preserve reading order, preferring exact anchors and allowing insertions.
/// Bounded lookahead keeps long works linear.
List<Pairing> align(List<PrintPage> a, List<PrintPage> b) {
  final lines = <Pairing>[];
  int i = 0, j = 0;
  while (i < a.length && j < b.length) {
    if (a[i].same(b[j])) {
      lines.add((i++, j++));
      continue;
    }
    int? jump;
    bool left = false;
    for (int k = 1; k <= 16; k++) {
      if (j + k < b.length && a[i].same(b[j + k])) {
        jump = k;
        break;
      }
      if (i + k < a.length && a[i + k].same(b[j])) {
        jump = k;
        left = true;
        break;
      }
      if (k >= 3 && a[i].similar(b[j])) break;
    }
    if (jump == null && !a[i].similar(b[j])) {
      for (int k = 1; k <= 16; k++) {
        if (j + k < b.length && a[i].similar(b[j + k])) {
          jump = k;
          break;
        }
        if (i + k < a.length && a[i + k].similar(b[j])) {
          jump = k;
          left = true;
          break;
        }
      }
    }
    if (jump == null) {
      lines.add((i++, j++));
    } else {
      for (int k = 0; k < jump; k++) {
        lines.add(left ? (i++, null) : (null, j++));
      }
    }
  }
  while (i < a.length) {
    lines.add((i++, null));
  }
  while (j < b.length) {
    lines.add((null, j++));
  }
  return lines;
}

class Comparison {
  final Volume a, b;
  final int exact, near;
  Comparison(this.a, this.b, this.exact, this.near);
  int get total => max(a.pages.length, b.pages.length);
  double get ratio => total == 0 ? 0 : near / total;
  bool get identical => a.complete && b.complete && exact == total;
  String get kind {
    if (identical) return '正文逐页相同';
    if (!a.complete || !b.complete) return '文件异常 · 需核查';
    if (ratio < .8 || a.pages.length != b.pages.length || near < total) {
      return '部分重叠 / 增删页';
    }
    if (a.language != b.language && ![a.language, b.language].contains('未知')) {
      return '疑似不同译本';
    }
    if (a.pages.indexed.any((e) =>
        e.$2.width != b.pages[e.$1].width ||
        e.$2.height != b.pages[e.$1].height)) {
      return '疑似不同分辨率 / 画质';
    }
    return '疑似重压缩 / 画质或文字差异';
  }
}

Comparison compare(Volume a, Volume b) {
  int exact = 0, near = 0;
  for (final (i, j) in align(a.pages, b.pages)) {
    if (i == null || j == null) continue;
    final p = a.pages[i], q = b.pages[j];
    if (p.same(q)) exact++;
    if (p.similar(q)) near++;
  }
  return Comparison(a, b, exact, near);
}

/// Sparse inverted index. Suppress very frequent pages such as credits.
/// Eight independent 8-bit bands preserve recall for up to seven changed bits.
class Candidates {
  final _exact = <String, List<Volume>>{};
  final _bands = <int, List<Volume>>{};
  final _titles = <String, List<Volume>>{};
  final _whole = <String, Volume>{};
  Iterable<Comparison> add(Volume v) sync* {
    if (v.pages.isEmpty) return;
    final scores = <Volume, int>{};
    void hit(List<Volume> bucket, int weight) {
      if (bucket.length > 48 || bucket.lastOrNull == v) return;
      for (final other in bucket) {
        scores[other] = (scores[other] ?? 0) + weight;
      }
      bucket.add(v);
    }

    final key = sha256
        .convert(utf8.encode(v.pages.map((p) => p.digest).join()))
        .toString();
    if (v.complete) {
      final previous = _whole.putIfAbsent(key, () => v);
      if (previous != v) scores[previous] = 100000000;
    }
    hit(_titles.putIfAbsent(normalize(v.title), () => []), 50);
    for (final page in v.pages.where((p) => p.valid)) {
      hit(_exact.putIfAbsent(page.digest, () => []), 30);
      if (!page.informative) continue;
      for (var band = 0; band < 8; band++) {
        final value = band * 256 + ((page.hash >> (8 * band)) & 255);
        hit(_bands.putIfAbsent(value, () => []), 1);
      }
    }
    final ordered = scores.keys.toList()
      ..sort((a, b) => scores[b]!.compareTo(scores[a]!));
    for (final other in ordered.take(32)) {
      final result = compare(other, v);
      final minLength = min(other.pages.length, v.pages.length);
      if (result.identical ||
          (result.near >= 3 && result.near >= minLength * .3)) {
        yield result;
      }
    }
  }
}
