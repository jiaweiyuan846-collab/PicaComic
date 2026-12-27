import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/def.dart';
import 'package:pica_comic/network/webdav.dart';
import 'package:sqlite3/sqlite3.dart';

part "image_favorites.dart";

abstract mixin class HistoryMixin {
  String get title;

  String? get subTitle;

  String get cover;

  String get target;

  Object? get maxPage => null;

  HistoryType get historyType;
}

final class HistoryType {
  static HistoryType get picacg => const HistoryType(0);

  static HistoryType get ehentai => const HistoryType(1);

  static HistoryType get jmComic => const HistoryType(2);

  static HistoryType get hitomi => const HistoryType(3);

  static HistoryType get htmanga => const HistoryType(4);

  static HistoryType get nhentai => const HistoryType(5);

  final int value;

  String get name {
    if (value >= 0 && value <= 5) {
      return ["picacg", "ehentai", "jm", "hitomi", "htmanga", "nhentai"][value];
    } else {
      return ComicSource.fromIntKey(value)?.name ?? "Unknown";
    }
  }

  const HistoryType(this.value);

  @override
  bool operator ==(Object other) =>
      other is HistoryType && other.value == value;

  @override
  int get hashCode => value.hashCode;

  ComicSource? get comicSource {
    if (value >= 0 && value <= 5) {
      return ComicSource.find(name);
    } else {
      return ComicSource.fromIntKey(value);
    }
  }

  /// Also finds built-in sources that are turned off. The same source can have
  /// several numbers: nhentai is 5 here and 6 in the favorites, and a custom
  /// source uses the hash of its key.
  ComicSource? get _knownSource {
    final key = value >= 0 && value < builtInSources.length
        ? builtInSources[value]
        : value == 6
            ? "nhentai"
            : builtInSources.where((e) => e.hashCode == value).firstOrNull;
    return key == null
        ? ComicSource.fromIntKey(value)
        : ComicSource.builtIn.firstWhere((e) => e.key == key);
  }

  String get sourceName => _knownSource?.name ?? name;

  /// Whether both sources are known and are not the same one. An entry of an
  /// unknown source can belong to any, its progress must not be lost.
  bool conflictsWith(HistoryType other) {
    if (value == other.value) return false;
    final a = _knownSource, b = other._knownSource;
    if (a == null || b == null) return false;
    final names = {a.key.toLowerCase(), a.name.toLowerCase()};
    return !names.contains(b.key.toLowerCase()) &&
        !names.contains(b.name.toLowerCase());
  }
}

base class History extends LinkedListEntry<History> {
  HistoryType type;

  DateTime time;

  String title;

  String subtitle;

  String cover;

  /// 标记为0表示没有阅读位置记录
  int ep;

  int page;

  String target;

  Set<int> readEpisode;

  int? maxPage;

  /// 是否看完过, 由阅读器记录. 旧版本没有记录, 此时为空, 见[isFinished]
  bool? finished;

  History(this.type, this.time, this.title, this.subtitle, this.cover, this.ep,
      this.page, this.target,
      [this.readEpisode = const <int>{}, this.maxPage]);

  History.fromModel(
      {required HistoryMixin model,
      required this.ep,
      required this.page,
      this.readEpisode = const <int>{},
      DateTime? time})
      : type = model.historyType,
        title = model.title,
        subtitle = model.subTitle ?? '',
        cover = model.cover,
        target = model.target,
        time = time ?? DateTime.now();

  Map<String, dynamic> toMap() => {
        "type": type.value,
        "time": time.millisecondsSinceEpoch,
        "title": title,
        "subtitle": subtitle,
        "cover": cover,
        "ep": ep,
        "page": page,
        "target": target,
        "readEpisode": readEpisode.toList(),
        "max_page": maxPage,
        "finished": finished
      };

  History.fromMap(Map<String, dynamic> map)
      : type = HistoryType(map["type"]),
        time = DateTime.fromMillisecondsSinceEpoch(map["time"]),
        title = map["title"],
        subtitle = map["subtitle"],
        cover = map["cover"],
        ep = map["ep"],
        page = map["page"],
        target = map["target"],
        readEpisode = Set<int>.from(
            (map["readEpisode"] as List<dynamic>?)?.toSet() ?? const <int>{}),
        maxPage = map["max_page"],
        finished = map["finished"];

  /// 是否看完过. [chapters]为章节数, 没有章节时为0, 不知道时为空.
  ///
  /// 没有记录时从阅读位置推断, 不能确定则视为没有看完
  bool isFinished(int? chapters) {
    if (finished case final finished?) return finished;
    if (chapters == null || readEpisode.isEmpty) return false;
    if (ep == 0) {
      // 有章节的漫画看完后与停在第一页时相同
      return chapters > 1 ? readEpisode.contains(chapters) : maxPage == 1;
    }
    return ep == (chapters == 0 ? 1 : chapters) &&
        maxPage != null &&
        page >= maxPage!;
  }

  @override
  String toString() {
    return 'NewHistory{type: $type, time: $time, title: $title, subtitle: $subtitle, cover: $cover, ep: $ep, page: $page, target: $target}';
  }

  History.fromRow(Row row)
      : type = HistoryType(row["type"]),
        time = DateTime.fromMillisecondsSinceEpoch(row["time"]),
        title = row["title"] ?? "",
        subtitle = row["subtitle"] ?? "",
        cover = row["cover"] ?? "",
        ep = row["ep"],
        page = row["page"],
        target = row["target"],
        readEpisode = _parseEpisodes(row["readEpisode"]) ?? {},
        maxPage = row["max_page"],
        finished = row["finished"] == null ? null : row["finished"] == 1;

  /// Reads "1,2", and "[1, 2]" of other versions. Null if it is neither.
  static Set<int>? _parseEpisodes(Object? value) {
    if (value == null) return {};
    var text = value.toString().trim();
    if (text.startsWith('[') && text.endsWith(']')) {
      text = text.substring(1, text.length - 1);
    }
    final res = <int>{};
    for (final item in text.split(',')) {
      if (item.trim().isEmpty) continue;
      final episode = int.tryParse(item.trim());
      if (episode == null) return null;
      res.add(episode);
    }
    return res;
  }

  static Future<History> findOrCreate(
    HistoryMixin model, {
    int ep = 0,
    int page = 0,
  }) async {
    var history = await HistoryManager().find(model.target, model.historyType);
    if (history != null) {
      return history;
    }
    history = History.fromModel(model: model, ep: ep, page: page);
    HistoryManager().addHistory(history);
    return history;
  }

  static Future<History> createIfNull(
      History? history, HistoryMixin model) async {
    if (history != null) {
      return history;
    }
    history = History.fromModel(model: model, ep: 0, page: 0);
    HistoryManager().addHistory(history);
    return history;
  }
}

class HistoryManager {
  static HistoryManager? cache;

  HistoryManager.create();

  factory HistoryManager() =>
      cache == null ? (cache = HistoryManager.create()) : cache!;

  late Database _db;

  int get length => _db.select("select count(*) from history;").first[0] as int;

  Map<String, bool>? _cachedHistory;

  static const _columns = [
    'target', 'title', 'subtitle', 'cover', 'time', 'type', 'ep', 'page', //
    'readEpisode', 'max_page', 'finished'
  ];

  /// How many entries the last [getAll] could not read.
  int unreadable = 0;

  /// Read a history database from a backup. Throws if it is not usable.
  ///
  /// Also returns the ticks of the positions that have a valid one, and how
  /// many rows were left out because they are not readable. A single odd one
  /// does not make the backup unusable.
  static (List<List<Object?>>, List<ImageFavorite>, Map<String, int>, int)
      readBackup(File file) {
    // An empty file is exported when there was no database.
    if (!file.existsSync() || file.lengthSync() == 0) return ([], [], {}, 0);
    var db = sqlite3.open(file.path);
    try {
      if (db.select("PRAGMA quick_check(1);").first.columnAt(0) != "ok") {
        throw const FormatException("Damaged history database");
      }
      var rows = db.select("select * from history order by time DESC;");
      var history = rows.map(_normalize).whereType<List<Object?>>().toList();
      bool has(String table) => db.select(
          "SELECT 1 FROM sqlite_master WHERE name = ?;", [table]).isNotEmpty;
      final ticks = <String, int>{
        if (has('read_clock'))
          for (final row in db.select("SELECT target, tick FROM read_clock;"))
            if ((row['target'], row['tick'])
                case (final String target, final int tick))
              target: tick
      };
      final clock = <String, int>{
        for (final row in history)
          if (ticks[row[0]] case final tick?
              when Webdav.isTick(tick) &&
                  (row[6] as int) >= 0 &&
                  (row[7] as int) >= 0 &&
                  row[8] != '')
            row[0] as String: tick
      };
      var images = <ImageFavorite>[
        if (has('image_favorites'))
          for (var e in db.select("select * from image_favorites;"))
            ImageFavorite(e["id"], e["cover"], e["title"], e["ep"], e["page"],
                jsonDecode(e["other"]))
      ];
      return (history, images, clock, rows.length - history.length);
    } finally {
      db.dispose();
    }
  }

  /// The values that [_insert] needs, or null if the app can not read [row].
  static List<Object?>? _normalize(Row row) {
    const texts = ['title', 'subtitle', 'cover'];
    if (row['target'] is! String ||
        texts.any((name) => row[name] is! String?) ||
        ['type', 'ep', 'page'].any((name) => row[name] is! int) ||
        (row['max_page'] is! int?) ||
        History._parseEpisodes(row['readEpisode']) == null) {
      return null;
    }
    try {
      return toRow(History.fromRow(row));
    } catch (_) {
      return null; // The time is not valid.
    }
  }

  /// Skips what can not be read, so that the other entries stay available.
  static List<History> _readRows(ResultSet rows) {
    final res = <History>[];
    for (final row in rows) {
      try {
        res.add(History.fromRow(row));
      } catch (_) {
        // counted by [getAll]
      }
    }
    return res;
  }

  static const _removeTrigger =
      "CREATE TRIGGER remove_read_clock AFTER DELETE ON history\n"
      "  BEGIN\n"
      "    INSERT OR REPLACE INTO read_removed (target, type, tick)\n"
      "      SELECT target, old.type, max(tick) FROM (\n"
      "        SELECT target, tick FROM read_clock\n"
      "          WHERE target = old.target AND typeof(old.type) = 'integer'\n"
      "        UNION ALL SELECT target, tick FROM read_removed\n"
      "          WHERE target = old.target AND type = old.type\n"
      "            AND typeof(old.type) = 'integer'\n"
      "        UNION ALL SELECT old.target, old.time\n"
      "          WHERE typeof(old.type) = 'integer'\n"
      "            AND typeof(old.time) = 'integer'\n"
      "            AND (old.ep > 0 OR old.readEpisode NOT IN ('', '[]'))\n"
      "      ) GROUP BY target;\n"
      "    DELETE FROM read_clock WHERE target = old.target;\n"
      "  END";

  /// Which position is the latest is decided by a tick. It is the time, but
  /// always later than every tick this device knows of the same comic. So
  /// whoever continues after a sync is newer, no matter what the clocks of the
  /// devices say. Other comics do not matter, their time can be a wrong one.
  ///
  /// Only pages that were shown get one, it is then also [History.time]. When
  /// a history is removed its tick is kept for a while in read_removed, what is
  /// read after that has to be later on the other devices too.
  /// The table history stays the same for older versions.
  void _ensureClock({bool inTransaction = false}) {
    final hasClock = _db
        .select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'read_clock';")
        .isNotEmpty;
    final hasRemoved = _db
        .select("PRAGMA table_info(read_removed);")
        .any((row) => row["name"] == "type");
    final trigger = _db
        .select(
            "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'remove_read_clock';")
        .firstOrNull
        ?.columnAt(0);
    if (!hasClock || !hasRemoved || trigger != _removeTrigger) {
      void migrate() {
        _db.execute("""
          CREATE TABLE IF NOT EXISTS read_clock (
            target TEXT PRIMARY KEY,
            tick INTEGER NOT NULL
          );
        """);
        if (!hasRemoved) {
          _db.execute("""
            DROP TABLE IF EXISTS read_removed;
            CREATE TABLE read_removed (
              target TEXT NOT NULL,
              type INTEGER NOT NULL,
              tick INTEGER NOT NULL,
              PRIMARY KEY (target, type)
            );
          """);
        }
        _db.execute("DROP TRIGGER IF EXISTS remove_read_clock;");
        _db.execute("$_removeTrigger;");
      }

      if (inTransaction) {
        migrate();
      } else {
        _db.execute("BEGIN IMMEDIATE;");
        try {
          migrate();
          _db.execute("COMMIT;");
        } catch (_) {
          _db.execute("ROLLBACK;");
          rethrow;
        }
      }
    }
    // Longer than any correction of the clock, see [SyncState.readClock]. After
    // that the current time is later anyway.
    _db.execute("DELETE FROM read_removed WHERE tick < ?;",
        [Webdav.now() - Duration.millisecondsPerDay * 7]);
  }

  int? _tickOf(String target) => _db
      .select("SELECT tick FROM read_clock WHERE target = ?;", [target])
      .firstOrNull
      ?.columnAt(0) as int?;

  void _stamp(String target, int tick) => _db.execute(
      "INSERT OR REPLACE INTO read_clock VALUES (?, ?);", [target, tick]);

  /// When the position of [history] was read, or 0. Opening the page of a comic
  /// creates an entry, but nothing was read then.
  static int _readTime(History? history) {
    if (history == null || history.ep == 0 && history.readEpisode.isEmpty) {
      return 0;
    }
    final time = history.time.millisecondsSinceEpoch;
    return Webdav.isTick(time) ? time : 0;
  }

  /// The latest time this device knows of [target], and of the other comics in
  /// its [series]. Positions of older versions only have [_readTime].
  int _lastTick(String target, HistoryType type,
      [Iterable<(String, HistoryType)> series = const []]) {
    var last = 0;
    void take(Object? value) {
      if (value is int && Webdav.isTick(value) && value > last) last = value;
    }

    take(_tickOf(target));
    for (final row in _db.select(
        "SELECT type, tick FROM read_removed WHERE target = ?;", [target])) {
      if (row["type"] case final int other
          when HistoryType(other).conflictsWith(type)) {
        continue;
      }
      take(row["tick"]);
    }
    for (final (id, otherType) in series) {
      if (id == target) continue;
      final row = _db
          .select("SELECT type, time FROM history WHERE target = ?;", [id])
          .firstOrNull;
      if (row == null) continue;
      if (row["type"] case final int stored
          when HistoryType(stored).conflictsWith(otherType)) {
        continue;
      }
      take(row["time"]);
    }
    return last;
  }

  /// [tick] is null if [row] is of a version without the clock. Nobody knows
  /// whether its position is newer, so it never replaces one that was read.
  void _mergeRow(List<Object?> row, int? tick, bool reading) {
    final target = row[0] as String;
    final existing = _db.select("SELECT * FROM history WHERE target = ?;", [target]);
    if (existing.isEmpty) {
      _insert(row);
      if (tick != null) _stamp(target, tick);
      return;
    }
    final local = _readRows(existing).firstOrNull;
    if (local == null || local.type.value != row[5]) return;
    // Read to the end on any device. Without it the other one does not tell
    // anything, older versions do not store it.
    if (row[10] == 1 && local.finished != true) {
      _db.execute("UPDATE history SET finished = 1 WHERE target = ?;", [target]);
    }
    final stamp = _tickOf(target);
    final read = local.ep > 0 || local.readEpisode.isNotEmpty;
    final mine = max(stamp ?? 0, _readTime(local));
    final remoteEpisodes = History._parseEpisodes(row[8])!;
    final readEpisode = {...local.readEpisode, ...remoteEpisodes}.join(',');
    final ep = row[6] as int, page = row[7] as int;
    final moved = ep != local.ep || page != local.page;
    final clearUnfinished = row[10] == 0 ? 0 : null;
    final keepUnfinished = local.finished == null &&
            row[10] != 1 &&
            (local.readEpisode.isEmpty
                ? remoteEpisodes.isNotEmpty
                : local.ep == 0 &&
                    remoteEpisodes
                        .any((e) => e > local.readEpisode.reduce(max)))
        ? 0
        : null;
    if (tick == null && stamp == null && !read) {
      // There is nothing to compare, any position is better than none.
      if (ep == 0 && readEpisode.isEmpty) return;
      _db.execute("""
        UPDATE history
        SET time = ?, ep = ?, page = ?, readEpisode = ?, max_page = ?,
            finished = COALESCE(finished, ?)
        WHERE target = ?;
      """, [row[4], ep, page, readEpisode, row[9], clearUnfinished, target]);
      return;
    }
    // Both devices have to choose the same one if the ticks are equal.
    final newer = tick != null &&
        (tick > mine ||
            tick == mine &&
                (ep > local.ep || ep == local.ep && page > local.page));
    if (!newer) {
      _db.execute("""
        UPDATE history
        SET readEpisode = ?, finished = COALESCE(finished, ?)
        WHERE target = ?;
      """, [readEpisode, keepUnfinished, target]);
    } else if (reading && read && moved) {
      // It is on the screen right now, which is later than what was merged.
      final now = max(Webdav.now(), tick + 1);
      _db.execute("""
        UPDATE history
        SET time = ?, readEpisode = ?, finished = COALESCE(finished, ?)
        WHERE target = ?;
      """, [now, readEpisode, keepUnfinished, target]);
      _stamp(target, now);
    } else {
      _db.execute("""
        UPDATE history
        SET time = ?, ep = ?, page = ?, readEpisode = ?, max_page = ?,
            finished = COALESCE(finished, ?)
        WHERE target = ?;
      """, [tick, ep, page, readEpisode, row[9], clearUnfinished, target]);
      _stamp(target, tick);
    }
  }

  /// Merge a backup, either everything or nothing.
  ///
  /// [clock] has the ticks of [history], see [_ensureClock]. The comics in
  /// [reading] are on the screen and keep their position. [mergeFavorites]
  /// takes part in the transaction, its database is attached as `favorites`.
  void mergeBackup(List<List<Object?>> history, List<ImageFavorite> images,
      {Map<String, int> clock = const {},
      Set<String> reading = const {},
      void Function(Database db)? mergeFavorites}) {
    ImageFavoriteManager.init();
    if (mergeFavorites != null) {
      _db.execute("ATTACH DATABASE ? AS favorites;",
          ["${App.dataPath}/local_favorite.db"]);
    }
    try {
      _db.execute("BEGIN IMMEDIATE;");
      try {
        _ensureClock(inTransaction: true);
        for (final item in history) {
          final tick = clock[item[0]];
          // A version without the clock changes the time and not the tick.
          _mergeRow(item, tick == item[4] ? tick : null,
              reading.contains(item[0]));
        }
        for (var image in images) {
          if (!ImageFavoriteManager.exist(image.id, image.ep, image.page)) {
            ImageFavoriteManager._insert(image);
          }
        }
        mergeFavorites?.call(_db);
        _db.execute("COMMIT;");
      } catch (_) {
        _db.execute("ROLLBACK;");
        rethrow;
      }
    } finally {
      _cachedHistory = null;
      if (mergeFavorites != null) _db.execute("DETACH DATABASE favorites;");
    }
  }

  Future<void> init() async {
    _db = sqlite3.open("${App.dataPath}/history.db");
    // Something else may read or copy it for a moment. The interface waits too.
    _db.execute("PRAGMA busy_timeout = 2000;");

    _db.execute("""
        create table if not exists history  (
          target text primary key,
          title text,
          subtitle text,
          cover text,
          time int,
          type int,
          ep int,
          page int,
          readEpisode text,
          max_page int,
          finished int
        );
      """);

    // 检查是否有后来增加的字段, 如果没有则添加
    var res = _db.select("""
      PRAGMA table_info(history);
    """);
    for (final column in const ["max_page", "finished"]) {
      if (res.any((row) => row["name"] == column)) continue;
      _db.execute("""
        alter table history
        add column $column int;
      """);
    }

    _ensureClock();

    // 迁移早期版本的数据
    var file = File("${App.dataPath}/history.json");
    if (file.existsSync()) {
      readDataFromJson(jsonDecode(file.readAsStringSync()));
      file.deleteSync();
    }

    ImageFavoriteManager.init();
  }

  void readDataFromJson(List<dynamic> json) {
    var history = LinkedList<History>();
    for (var h in json) {
      history.add(History.fromMap((h as Map<String, dynamic>)));
    }
    // do not clear previous history
    for (var element in history) {
      if (findSync(element.target) == null) addHistory(element);
    }
    vacuum();
  }

  void saveData() async {
    Webdav.uploadData();
  }

  static List<Object?> toRow(History item) => [
        item.target,
        item.title,
        item.subtitle,
        item.cover,
        item.time.millisecondsSinceEpoch,
        item.type.value,
        item.ep,
        item.page,
        item.readEpisode.join(','),
        item.maxPage,
        _finishedValue(item)
      ];

  static int? _finishedValue(History item) => switch (item.finished) {
        null => null,
        true => 1,
        false => 0,
      };

  /// Use what is left of an entry that can not be read for [item], which
  /// replaces it. Otherwise no progress could ever be saved for that comic.
  static void _recover(Row row, History item) {
    item.readEpisode = {
      ...?History._parseEpisodes(row["readEpisode"]),
      ...item.readEpisode
    };
    if (row["max_page"] case final int maxPage) item.maxPage ??= maxPage;
    final ep = row["ep"], page = row["page"];
    if (ep is int && page is int) {
      item.ep = ep;
      item.page = page;
    } else if (ep is int && item.ep == 0 && item.page == 0) {
      // The start of the chapter, 0 would mean that there is no position.
      item.ep = ep;
      item.page = ep == 0 ? 0 : 1;
    }
  }

  void _insert(List<Object?> row) {
    _db.execute("""
      insert or ignore into history (${_columns.join(', ')})
      values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    """, row);
  }

  /// The comic of another source that uses the only entry [target] can have.
  /// That entry is kept, nothing is saved for the comic of [type].
  ({String title, HistoryType type})? findOther(
      String target, HistoryType type) {
    final row = _db.select(
        "select title, type from history where target == ?;",
        [target]).firstOrNull;
    if (row?["type"] case final int value
        when HistoryType(value).conflictsWith(type)) {
      return (title: "${row!["title"] ?? ""}", type: HistoryType(value));
    }
    return null;
  }

  /// add history. if exists, update time. An entry that is not readable is
  /// replaced, [newItem] then gets what is left of its progress.
  ///
  /// This function would be called when user start reading.
  Future<void> addHistory(History newItem) async {
    if (findOther(newItem.target, newItem.type) != null) return;
    var res = _db.select("""
      select * from history
      where target == ?;
    """, [newItem.target]);
    if (res.isEmpty) {
      _insert(toRow(newItem));
    } else if (_readRows(res).isEmpty) {
      _recover(res.first, newItem);
      _db.execute("""
        insert or replace into history (${_columns.join(', ')})
        values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
      """, toRow(newItem));
    } else {
      _ensureClock();
      // The time of a position that was read belongs to its tick. Without one
      // it never goes back, whoever continues has to be later.
      _db.execute("""
        update history
        set time = ?
        where target == ?
          and time is not (select tick from read_clock where target == ?);
      """, [
        max(Webdav.now(), _readTime(_readRows(res).first)),
        newItem.target,
        newItem.target
      ]);
    }
    saveData();
    _cachedHistory?[newItem.target] = true;
  }

  ///退出阅读器时调用此函数, 修改阅读位置
  ///
  /// [series]: 合并阅读时同系列的所有漫画, 继续阅读时从最后看的那本开始
  Future<void> saveReadHistory(History history,
      [bool updateMePage = true,
      DateTime? time,
      Iterable<(String, HistoryType)> series = const []]) async {
    if (findOther(history.target, history.type) != null) return;
    _db.execute("BEGIN IMMEDIATE;");
    try {
      final latest = findSync(history.target);
      _ensureClock(inTransaction: true);
      final last = max(
          _lastTick(history.target, history.type, series), _readTime(latest));
      final tick = max(Webdav.now(time), last + 1);
      history.time = DateTime.fromMillisecondsSinceEpoch(tick);
      if (latest != null) {
        history.readEpisode = {...latest.readEpisode, ...history.readEpisode};
        // A sync can know it from another device since [history] was loaded.
        if (latest.finished == true) history.finished = true;
        _db.execute("""
          update history
          set time = ?, ep = ?, page = ?, readEpisode = ?, max_page = ?, finished = ?
          where target == ?;
        """, [
          tick,
          history.ep,
          history.page,
          history.readEpisode.join(','),
          history.maxPage,
          _finishedValue(history),
          history.target
        ]);
      } else {
        _db.execute("""
          insert or replace into history (${_columns.join(', ')})
          values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """, toRow(history));
      }
      // Nothing was shown without a chapter.
      if (history.readEpisode.isNotEmpty) _stamp(history.target, tick);
      _db.execute("COMMIT;");
      _cachedHistory?[history.target] = true;
    } catch (_) {
      _db.execute("ROLLBACK;");
      rethrow;
    }
    if (updateMePage) {
      scheduleMicrotask(() {
        StateController.findOrNull(tag: "me_page")?.update();
      });
    }
  }

  void clearHistory() {
    _db.execute("delete from history;");
    updateCache();
  }

  void remove(String id) async {
    _db.execute("""
      delete from history
      where target == ?;
    """, [id]);
    updateCache();
  }

  Future<History?> find(String target, [HistoryType? type]) async {
    return findSync(target, type);
  }

  void updateCache() {
    _cachedHistory = {};
    var res = _db.select("""
        select target from history;
      """);
    for (var element in res) {
      _cachedHistory![element["target"] as String] = true;
    }
  }

  /// With [type], the entry of a comic of another source is not returned.
  History? findSync(String target, [HistoryType? type]) {
    if(_cachedHistory == null) {
      updateCache();
    }
    if (!_cachedHistory!.containsKey(target)) {
      return null;
    }

    var res = _db.select("""
      select * from history
      where target == ?;
    """, [target]);
    final history = _readRows(res).firstOrNull;
    return type != null && history != null && history.type.conflictsWith(type)
        ? null
        : history;
  }

  List<History> getAll() {
    var res = _db.select("""
      select * from history
      order by time DESC;
    """);
    var history = _readRows(res);
    unreadable = res.length - history.length;
    return history;
  }

  void vacuum() {
    _db.execute("""
      vacuum;
    """);
  }

  /// 获取最近一周的阅读数据, 用于生成图表, List中的元素是当天阅读的漫画数量
  List<int> getWeekData(int days) {
    var res = _db.select("""
      select * from history
      where time > ${DateTime.now().add(Duration(days: 1 - days)).millisecondsSinceEpoch}
      order by time ASC;
    """);
    var data = List<int>.filled(days, 0);
    for (var element in res) {
      if (element["time"] is! int) continue;
      var age = DateTime.now().millisecondsSinceEpoch - (element["time"] as int);
      var day = age ~/ Duration.millisecondsPerDay;
      // The clock of another device can be ahead.
      if (day >= 0 && day < days) data[day]++;
    }
    return data.reversed.toList();
  }

  /// 获取最近阅读的漫画
  List<History> getRecent() {
    var res = _db.select("""
      select * from history
      order by time DESC
      limit 20;
    """);
    return _readRows(res);
  }

  /// 获取历史记录的数量
  int count() {
    var res = _db.select("""
      select count(*) from history;
    """);
    return res.first[0] as int;
  }
}
