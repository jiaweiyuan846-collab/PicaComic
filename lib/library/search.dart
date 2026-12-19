import 'dart:async';

/// The identity of a remote item is scoped to its source.
typedef VersionId = (String, String);
typedef Fetch<T> = Future<(List<T>, int?)> Function(
  int page,
  bool Function() cancelled,
);

class SearchLane<T> {
  SearchLane(
    this.source,
    this.fetch,
    this.identity,
    this.changed, {
    this.timeout = const Duration(seconds: 24),
  });
  final String source;
  final Fetch<T> fetch;
  final VersionId Function(T) identity;
  final void Function() changed;
  final Duration timeout;
  final items = <VersionId, T>{};
  bool busy = false, done = false, cancelled = false;
  int next = 1, _generation = 0;
  String? failure;

  void cancel() {
    cancelled = true;
    busy = false;
    _generation++;
  }

  Future<void> more() async {
    if (busy || done || cancelled) return;
    final generation = ++_generation;
    bool stale() => generation != _generation;
    busy = true;
    failure = null;
    changed();
    try {
      final (values, last) = await fetch(next, stale).timeout(timeout);
      if (stale()) return;
      final before = items.length;
      items.addAll({for (final value in values) identity(value): value});
      done = last == null ? items.length == before : next >= last;
      next++;
    } catch (e) {
      if (!stale()) failure = e is TimeoutException ? '超时' : '加载失败';
    } finally {
      if (!stale()) {
        _generation++;
        busy = false;
        changed();
      }
    }
  }
}

String normalize(String text) {
  final width = String.fromCharCodes(
    text.runes.map((n) => n >= 0xff01 && n <= 0xff5e ? n - 0xfee0 : n),
  );
  return width.toLowerCase().replaceAll(RegExp(r'[\s　]+'), ' ').trim();
}

String languageOf(String text) {
  final value = text.toLowerCase();
  if (RegExp(r'汉化|漢化|中文|中国語|中國語|简体|繁体|\b(chinese|zh|chs|cht)\b')
      .hasMatch(value)) {
    return '中文';
  }
  if (RegExp(r'日文|日本語|\b(japanese|ja|jp)\b').hasMatch(value)) return '日文';
  if (RegExp(r'英文|英語|\b(english|en)\b').hasMatch(value)) return '英文';
  if (RegExp(r'韩文|韓文|한국어|\b(korean|ko|kr)\b').hasMatch(value)) return '韩文';
  return '未知';
}

class Edition {
  Edition(this.id, String title, String author, this.cover, this.pages)
      : title = normalize(title)
            .replaceAll(
              RegExp(r'\[(中文|中国語|日文|英文|chinese|japanese|english|汉化|漢化)\]'),
              '',
            )
            .trim(),
        author = normalize(author);
  final VersionId id;
  final String title, author, cover;
  final int? pages;
  bool matches(Edition other) {
    if (id.$1 == other.id.$1 ||
        title != other.title ||
        title.runes.length < 3) {
      return false;
    }
    bool known(String a) => !const {
          '',
          '未知',
          '佚名',
          'unknown',
          '匿名',
          'n/a',
          '无',
          '-',
          'none',
        }.contains(a);
    final both = known(author) && known(other.author);
    if (both && author != other.author) return false;
    if (pages != null &&
        other.pages != null &&
        (pages! - other.pages!).abs() > 2) {
      return false;
    }
    final sameCover = cover.startsWith('https://') &&
        cover == other.cover &&
        !RegExp(
          'default|placeholder|noimage|avatar',
          caseSensitive: false,
        ).hasMatch(cover);
    return both || (sameCover && pages != null && pages == other.pages);
  }
}

/// Manual decisions only apply to this search. Pairwise checks prevent bridge
/// editions with missing metadata from joining incompatible works.
class Groups {
  final _manual = <VersionId, int>{};
  int _serial = 0;
  void together(Iterable<VersionId> ids) {
    _serial++;
    for (final id in ids) {
      _manual[id] = _serial;
    }
  }

  void apart(VersionId id) => together([id]);
  List<List<VersionId>> build(Iterable<Edition> editions) {
    final result = <List<VersionId>>[];
    final byTitle = <String, List<List<Edition>>>{};
    final manual = <int, List<VersionId>>{};
    final membership = <List<Edition>, List<VersionId>>{};
    for (final e in editions) {
      final number = _manual[e.id];
      if (number != null) {
        manual.putIfAbsent(number, () {
          final ids = <VersionId>[];
          result.add(ids);
          return ids;
        }).add(e.id);
        continue;
      }
      final sets = byTitle.putIfAbsent(e.title, () => []);
      final match = sets.where((g) => g.every(e.matches)).firstOrNull;
      if (match == null) {
        final group = [e];
        sets.add(group);
        result.add(membership[group] = [e.id]);
      } else {
        match.add(e);
        membership[match]!.add(e.id);
      }
    }
    return result;
  }
}
