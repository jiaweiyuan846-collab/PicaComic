import 'search.dart';

/// Recognises separately downloaded volumes of one work by title. Nothing here
/// touches files: a series is only a way to present and read the downloads.
class SeriesTitle {
  const SeriesTitle(this.core, this.author, this.order);

  /// Title without brackets and volume marker, used as the group key.
  final String core;

  /// Taken from a leading `[author]` tag, empty when unknown.
  final String author;

  /// Numbers of the volume marker, `[]` when the title has none. A part follows
  /// its volume: `[1, 3]` for "第1卷 下".
  final List<double> order;

  static final _bracket =
      RegExp(r'\[([^\[\]]*)\]|\(([^()]*)\)|【([^【】]*)】|「([^「」]*)」');
  static final _noise = RegExp(
      r'汉化|漢化|翻译|翻譯|中国|中國|中文|日文|英文|chinese|japanese|english|korean|'
      r'digital|dl版|无修|無修|去码|雑誌|自翻|机翻|個人|个人|掃|扫图|^c\d+$|^\d+$');
  static const _han = '零〇一二三四五六七八九十百两';
  static const _unit = '话|話|章|回|卷|巻|集|部|册|冊|期|弹|彈|季|篇';

  /// Explicit markers may be followed by a chapter title.
  static final _explicit = RegExp(
      '第\\s*(\\d+(?:\\.\\d+)?|[$_han]+)\\s*(?:$_unit)|'
      '(?:^|[^a-z])(?:vol(?:ume)?|ch(?:apter)?|ep(?:isode)?|part|act)\\s*\\.?\\s*(\\d+(?:\\.\\d+)?)|'
      '#\\s*(\\d+(?:\\.\\d+)?)');

  /// Bare markers are only trusted at the end of the title.
  static final _tail = RegExp('(\\d+(?:\\.\\d+)?)\\s*(?:$_unit)?'
      '(?:\\s*[-~+&]\\s*\\d+(?:\\.\\d+)?\\s*(?:$_unit)?)?\$');
  static final _word = RegExp(
      r'(?:[\s\-_:]+(上|中|下|前|后|後|ii|iii|iv|v|vi|vii|viii|ix|x)|'
      r'(上|中|下|前|后|後)(?:篇|编|編|卷|巻|册|冊))$');
  /// The part of a numbered volume, in what follows the number.
  static final _part = RegExp(r'(?:(?:^|[\s\-_:]+)(上|中|下|前|后|後)|'
      r'(上|中|下|前|后|後)(?:篇|编|編|卷|巻|册|冊))$');
  static const _words = {
    '上': 1, '前': 1, '中': 2, '下': 3, '后': 3, '後': 3, //
    'ii': 2, 'iii': 3, 'iv': 4, 'v': 5, 'vi': 6, 'vii': 7, 'viii': 8, 'ix': 9,
    'x': 10,
  };
  static final _end = RegExp(r'[\s\-_:]+(?:完结?|完結|end|fin)$');
  static final _edges = RegExp(r'^[\s\-_~:,.|/]+|[\s\-_~:,.|/]+$');

  static double _number(String text) {
    final digits = double.tryParse(text);
    if (digits != null) return digits;
    int total = 0, current = 0;
    for (final c in text.split('')) {
      if (c == '十' || c == '百') {
        total += (current == 0 ? 1 : current) * (c == '十' ? 10 : 100);
        current = 0;
      } else {
        current = c == '〇' ? 0 : (c == '两' ? 2 : '零一二三四五六七八九'.indexOf(c));
      }
    }
    return (total + current).toDouble();
  }

  static String _trim(String text) {
    while (true) {
      final next = text.replaceAll(_edges, '');
      if (next == text) return text;
      text = next;
    }
  }

  factory SeriesTitle.parse(String title) {
    String author = '';
    // A marker in brackets such as "(3)" or "【第2话】" is part of the title.
    final text = normalize(title).replaceAllMapped(_bracket, (m) {
      final inner = (m[1] ?? m[2] ?? m[3] ?? m[4] ?? '').trim();
      if (_explicit.hasMatch(inner) ||
          (m.start > 0 && RegExp(r'^\d{1,3}(\.\d+)?$').hasMatch(inner)) ||
          const {'上', '中', '下', '前', '后', '後'}.contains(inner)) {
        return ' $inner ';
      }
      if (author.isEmpty && m[1] != null && !_noise.hasMatch(inner)) {
        author = inner;
      }
      return ' ';
    }).replaceAll(RegExp(r'\s+'), ' ');
    final plain = _trim(text);
    var core = _trim(plain.replaceAll(_end, ''));
    final order = <double>[];

    for (final m in _explicit.allMatches(core)) {
      order.add(_number((m[1] ?? m[2] ?? m[3])!));
    }
    if (order.isNotEmpty) {
      final rest = core.substring(_explicit.allMatches(core).last.end);
      if (_part.firstMatch(rest) case final part?) {
        order.add(_words[part[1] ?? part[2]]!.toDouble());
      }
      core = _trim(core.substring(0, _explicit.firstMatch(core)!.start));
    } else {
      final tail = _tail.firstMatch(core), word = _word.firstMatch(core);
      final value = tail == null ? null : double.parse(tail[1]!);
      // "2023" at the end is far more likely a year than a volume.
      if (tail != null && !(value! >= 1900 && value < 2100)) {
        order.add(value);
        core = _trim(core.substring(0, tail.start));
      } else if (word != null) {
        order.add(_words[word[1] ?? word[2]]!.toDouble());
        core = _trim(core.substring(0, word.start));
      }
    }
    if (core.isEmpty) return SeriesTitle(plain, author, const []);
    return SeriesTitle(core, author, order);
  }

  int compareTo(SeriesTitle other) {
    // The first volume is often not numbered.
    final a = order.isEmpty ? const [1.0] : order;
    final b = other.order.isEmpty ? const [1.0] : other.order;
    for (int i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return a[i].compareTo(b[i]);
    }
    return a.length.compareTo(b.length);
  }
}

class Series<T> {
  Series(this.title, this.items, this.manual);

  final String title;

  /// In reading order, never empty.
  final List<T> items;

  /// Merged by the user instead of recognised by title.
  final bool manual;

  bool get merged => items.length > 1;
}

/// Groups [items], keeping the position of the first member of each group.
///
/// [override] returns the name of a user defined series, an empty string for an
/// item the user wants to keep apart, or null to decide by title. Automatic
/// groups never mix sources or different known authors.
List<Series<T>> groupSeries<T>(
  Iterable<T> items, {
  required String Function(T) title,
  required String Function(T) source,
  required String Function(T) author,
  required String? Function(T) override,
}) {
  final parsed = <T, SeriesTitle>{};
  final keys = <T, String>{};
  final buckets = <String, List<T>>{};
  final manualByCore = <String, String>{};
  String coreKey(T item) => '${source(item)}\n${parsed[item]!.core}';
  String authorOf(T item) {
    final value = normalize(author(item));
    return value.isEmpty ? parsed[item]!.author : value;
  }

  for (final item in items) {
    parsed[item] = SeriesTitle.parse(title(item));
    final name = override(item);
    if (name == null) {
      buckets.putIfAbsent(coreKey(item), () => []).add(item);
    } else if (name.isNotEmpty) {
      keys[item] = 'm$name';
      manualByCore.putIfAbsent(coreKey(item), () => name);
    }
  }
  for (final entry in buckets.entries) {
    // New volumes follow the series the user already merged.
    final joined = manualByCore[entry.key];
    final authors = entry.value.map(authorOf).toSet()..remove('');
    for (final item in entry.value) {
      if (joined != null) {
        keys[item] = 'm$joined';
      } else if (authors.length < 2) {
        keys[item] = 'a${entry.key}';
      } else if (authorOf(item).isNotEmpty) {
        keys[item] = 'a${entry.key}\n${authorOf(item)}';
      }
    }
  }

  final result = <List<T>>[];
  final groups = <String, List<T>>{};
  for (final item in items) {
    final key = keys[item];
    final group = key == null ? null : groups[key];
    if (group != null) {
      group.add(item);
    } else {
      final created = [item];
      result.add(created);
      if (key != null) groups[key] = created;
    }
  }
  return result.map((group) {
    if (group.length == 1) return Series(title(group.first), group, false);
    final position = {for (final (i, item) in group.indexed) item: i};
    group.sort((a, b) {
      final order = parsed[a]!.compareTo(parsed[b]!);
      return order == 0 ? position[a]!.compareTo(position[b]!) : order;
    });
    final key = keys[group.first]!;
    final manual = key.startsWith('m');
    return Series(
        manual ? key.substring(1) : displayTitle(title(group.first)),
        group,
        manual);
  }).toList();
}

/// The original spelling of the title without its volume marker.
String displayTitle(String title) {
  final core = SeriesTitle.parse(title).core;
  final text = title.replaceAll(RegExp(r'\s+'), ' ').trim();
  final at = normalize(text).indexOf(core);
  // [normalize] keeps the length of a string without repeated blanks.
  if (at < 0 || at + core.length > text.length) return text;
  return text.substring(at, at + core.length);
}

/// What distinguishes [title] inside a series named by [core], e.g. "第2话".
String volumeLabel(String title, String core) {
  final text = title.replaceAll(RegExp(r'\s+'), ' ').trim();
  final at = core.isEmpty ? -1 : normalize(text).indexOf(core);
  if (at < 0 || at + core.length > text.length) return text;
  final label = text
      .substring(at + core.length)
      .replaceAll(RegExp(r'^[\s\-_~:,.|/)\]】」]+'), '');
  return SeriesTitle.parse(title).order.isEmpty || label.isEmpty ? text : label;
}
