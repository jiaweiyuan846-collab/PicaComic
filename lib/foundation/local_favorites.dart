import 'dart:convert';
import 'dart:math' show max;
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/jm_network/jm_image.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/models.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/sqlite3.dart';
import 'dart:io';
import '../network/base_comic.dart';
import '../network/res.dart';
import '../network/webdav.dart';

String getCurTime() {
  return DateTime.now()
      .toIso8601String()
      .replaceFirst("T", " ")
      .substring(0, 19);
}

final class FavoriteType {
  final int key;

  const FavoriteType(this.key);

  static FavoriteType get picacg => const FavoriteType(0);

  static FavoriteType get ehentai => const FavoriteType(1);

  static FavoriteType get jm => const FavoriteType(2);

  static FavoriteType get hitomi => const FavoriteType(3);

  static FavoriteType get htManga => const FavoriteType(4);

  static FavoriteType get nhentai => const FavoriteType(6);

  ComicType get comicType {
    if (key >= 0 && key <= 6) {
      return ComicType.values[key];
    }
    return ComicType.other;
  }

  /// 历史记录中的编号与收藏不同
  HistoryType get historyType => switch (comicType) {
        ComicType.nhentai => HistoryType.nhentai,
        ComicType.htFavorite => HistoryType.htmanga,
        _ => HistoryType(key),
      };

  ComicSource get comicSource {
    if (key <= 6) {
      var key = comicType.name.toLowerCase();
      return ComicSource.find(key)!;
    }
    return ComicSource.sources
            .firstWhereOrNull((element) => element.intKey == key) ??
        (throw "Comic Source Not Found");
  }

  String get name {
    if (comicType != ComicType.other) {
      return comicType.name;
    } else {
      try {
        return comicSource.name;
      } catch (e) {
        return "**Unknown**";
      }
    }
  }

  @override
  bool operator ==(Object other) {
    return other is FavoriteType && other.key == key;
  }

  @override
  int get hashCode => key.hashCode;
}

class FavoriteItem {
  String name;
  String author;
  FavoriteType type;
  List<String> tags;
  String target;
  String coverPath;
  String time = getCurTime();

  bool get available {
    if (type.key <= 6 && type.key >= 0) {
      return true;
    }
    return ComicSource.sources
            .firstWhereOrNull((element) => element.intKey == type.key) !=
        null;
  }

  String toDownloadId() {
    try {
      return switch (type.comicType) {
        ComicType.picacg => target,
        ComicType.ehentai => getGalleryId(target),
        ComicType.jm => "jm$target",
        ComicType.hitomi => RegExp(r"\d+(?=\.html)").hasMatch(target)
            ? "hitomi${RegExp(r"\d+(?=\.html)").firstMatch(target)?[0]}"
            : target,
        ComicType.htManga => "Ht$target",
        ComicType.nhentai => "nhentai$target",
        _ => DownloadManager().generateId(type.comicSource.key, target)
      };
    } catch (e) {
      return "**Invalid ID**";
    }
  }

  FavoriteItem({
    required this.target,
    required this.name,
    required this.coverPath,
    required this.author,
    required this.type,
    required this.tags,
  });

  FavoriteItem.fromPicacg(ComicItemBrief comic)
      : name = comic.title,
        author = comic.author,
        type = FavoriteType.picacg,
        tags = comic.tags,
        target = comic.id,
        coverPath = comic.path;

  FavoriteItem.fromEhentai(EhGalleryBrief comic)
      : name = comic.title,
        author = comic.uploader,
        type = FavoriteType.ehentai,
        tags = comic.tags,
        target = comic.link,
        coverPath = comic.coverPath;

  FavoriteItem.fromJmComic(JmComicBrief comic)
      : name = comic.name,
        author = comic.author,
        type = FavoriteType.jm,
        tags = [],
        target = comic.id,
        coverPath = getJmCoverUrl(comic.id);

  FavoriteItem.fromHitomi(HitomiComicBrief comic)
      : name = comic.name,
        author = comic.artist,
        type = FavoriteType.hitomi,
        tags = List.generate(
            comic.tagList.length, (index) => comic.tagList[index].name),
        target = comic.link,
        coverPath = comic.cover;

  FavoriteItem.fromHtcomic(HtComicBrief comic)
      : name = comic.name,
        author = "${comic.pages}Pages",
        type = FavoriteType.htManga,
        tags = [],
        target = comic.id,
        coverPath = comic.image;

  FavoriteItem.fromNhentai(NhentaiComicBrief comic)
      : name = comic.title,
        author = "",
        type = FavoriteType.nhentai,
        tags = comic.tags,
        target = comic.id,
        coverPath = comic.cover;

  FavoriteItem.custom(CustomComic comic)
      : name = comic.title,
        author = comic.subTitle,
        type = FavoriteType(comic.sourceKey.hashCode),
        tags = comic.tags,
        target = comic.id,
        coverPath = comic.cover;

  Map<String, dynamic> toJson() => {
        "name": name,
        "author": author,
        "type": type.key,
        "tags": tags,
        "target": target,
        "coverPath": coverPath,
        "time": time
      };

  FavoriteItem.fromJson(Map<String, dynamic> json)
      : name = json["name"],
        author = json["author"],
        type = FavoriteType(json["type"]),
        tags = List<String>.from(json["tags"]),
        target = json["target"],
        coverPath = json["coverPath"],
        time = json["time"];

  FavoriteItem.fromRow(Row row)
      : name = row["name"],
        author = row["author"],
        type = FavoriteType(row["type"]),
        tags = (row["tags"] as String).split(","),
        target = row["target"],
        coverPath = row["cover_path"],
        time = row["time"] {
    tags.remove("");
  }

  factory FavoriteItem.fromBaseComic(BaseComic comic) {
    if (comic is ComicItemBrief) {
      return FavoriteItem.fromPicacg(comic);
    } else if (comic is EhGalleryBrief) {
      return FavoriteItem.fromEhentai(comic);
    } else if (comic is JmComicBrief) {
      return FavoriteItem.fromJmComic(comic);
    } else if (comic is HtComicBrief) {
      return FavoriteItem.fromHtcomic(comic);
    } else if (comic is NhentaiComicBrief) {
      return FavoriteItem.fromNhentai(comic);
    } else if (comic is HitomiComicBrief) {
      return FavoriteItem.fromHitomi(comic);
    } else if (comic is CustomComic) {
      return FavoriteItem.custom(comic);
    }
    throw UnimplementedError();
  }

  @override
  bool operator ==(Object other) {
    return other is FavoriteItem && other.target == target && other.type == type;
  }

  @override
  int get hashCode => target.hashCode ^ type.hashCode;

  @override
  String toString() {
    var s = "FavoriteItem: $name $author $coverPath $hashCode $tags";
    if(s.length > 100) {
      return s.substring(0, 100);
    }
    return s;
  }
}

class FavoriteItemWithFolderInfo {
  FavoriteItem comic;
  String folder;

  FavoriteItemWithFolderInfo(this.comic, this.folder);

  @override
  bool operator ==(Object other) {
    return other is FavoriteItemWithFolderInfo &&
        other.comic == comic &&
        other.folder == folder;
  }

  @override
  int get hashCode => comic.hashCode ^ folder.hashCode;
}

class FolderSync {
  String folderName;
  String time = getCurTime();
  String key;
  String syncData; // 内容是 json, 存一下选中的文件夹 folderId
  FolderSync(this.folderName, this.key, this.syncData);

  Map<String, dynamic> get syncDataObj => jsonDecode(syncData);
}

/// Favorites are the same if they are in the same folder, see
/// [LocalFavoritesManager._foldName].
typedef FavoriteKey = (String folder, String target, int type);

/// When favorites were added or deleted, the latest wins. A tick is the time,
/// but later than what this device knows of the same favorite, like for the
/// reading history.
///
/// Stored in history.db, because older versions show every table of
/// local_favorite.db as a folder. Without an entry it is not known when a
/// favorite was added, that is older than any deletion.
class FavoriteClock {
  /// The oldest deletions are forgotten when there are more. That is much more
  /// than what is deleted while a device is offline.
  @visibleForTesting
  static int maxDeleted = 20000;

  final Database db;
  final String schema;

  FavoriteClock(this.db, this.schema) {
    db.execute("""
      CREATE TABLE IF NOT EXISTS $schema.favorite_clock (
        folder TEXT NOT NULL,
        target TEXT NOT NULL,
        type INTEGER NOT NULL,
        tick INTEGER NOT NULL,
        deleted INTEGER NOT NULL,
        PRIMARY KEY (folder, target, type)
      );
      CREATE INDEX IF NOT EXISTS $schema.favorite_clock_tick
        ON favorite_clock (tick);
    """);
  }

  /// Later than what is [known] of the same favorite.
  static int after(int known) => max(Webdav.now(), known + 1);

  int _next(FavoriteKey key) {
    final known = db.select(
        "SELECT tick FROM $schema.favorite_clock "
        "WHERE folder = ? AND target = ? AND type = ?;",
        [key.$1, key.$2, key.$3]).firstOrNull?.columnAt(0);
    return after(known is int ? known : 0);
  }

  void set(FavoriteKey key, int tick, bool deleted) => db.execute(
      "INSERT OR REPLACE INTO $schema.favorite_clock VALUES (?, ?, ?, ?, ?);",
      [key.$1, key.$2, key.$3, tick, deleted ? 1 : 0]);

  void add(FavoriteKey key) => set(key, _next(key), false);

  /// The user deleted a favorite. When there is no sync that only cleans up
  /// this device, a backup can still bring it back.
  void delete(FavoriteKey key) {
    if (Webdav.enabled) return set(key, _next(key), true);
    db.execute(
        "DELETE FROM $schema.favorite_clock "
        "WHERE folder = ? AND target = ? AND type = ?;",
        [key.$1, key.$2, key.$3]);
  }

  void prune() => db.execute("""
      DELETE FROM $schema.favorite_clock WHERE rowid IN (
        SELECT rowid FROM $schema.favorite_clock WHERE deleted = 1
        ORDER BY tick DESC, folder, target, type LIMIT -1 OFFSET ?
      );
    """, [maxDeleted]);

  /// Entries that are not valid are left out.
  static Map<FavoriteKey, (int tick, bool deleted)> read(Database db) {
    if (db
        .select("SELECT 1 FROM main.sqlite_master WHERE name = 'favorite_clock';")
        .isEmpty) {
      return {};
    }
    return {
      for (final row in db.select("SELECT * FROM main.favorite_clock;"))
        if ((row['folder'], row['target'], row['type'], row['tick'], row['deleted'])
            case (final String folder, final String target, final int type,
                final int tick, final int deleted)
            when Webdav.isTick(tick) && (deleted == 0 || deleted == 1))
          (folder, target, type): (tick, deleted == 1)
    };
  }

  /// Read the history database of a backup.
  static Map<FavoriteKey, (int tick, bool deleted)> readBackup(File file) {
    if (!file.existsSync() || file.lengthSync() == 0) return {};
    final db = sqlite3.open(file.path);
    try {
      return read(db);
    } finally {
      db.dispose();
    }
  }
}

class LocalFavoritesManager {
  factory LocalFavoritesManager() =>
      cache ?? (cache = LocalFavoritesManager._create());

  LocalFavoritesManager._create();

  static LocalFavoritesManager? cache;

  late Database _db;

  Future<void> init() async {
    _db = sqlite3.open("${App.dataPath}/local_favorite.db");
    // Something else may read or copy it for a moment. The interface waits too.
    _db.execute("PRAGMA busy_timeout = 2000;");
    _checkAndCreate();
    await readData();
  }

  void _checkAndCreate() {
    final tables = _getTablesWithDB();
    if (!tables.contains('folder_sync')) {
      _db.execute("""
      create table folder_sync (
        folder_name text primary key,
        time TEXT,
        key TEXT,
        sync_data TEXT
      );
    """);
    }
    if (!tables.contains('folder_order')) {
      _db.execute("""
      create table folder_order (
        folder_name text primary key,
        order_value int
      );
    """);
    }
    tables.remove('folder_sync');
    tables.remove('folder_order');
    if(tables.isEmpty)  return;
    var testTable = tables.first;
    // 检查type是否是主键
    var res = _db.select("""
      PRAGMA table_info("$testTable");
    """);
    bool shouldUpdate = false;
    for (var row in res) {
      if (row["name"] == "type" && row["pk"] == 0) {
        shouldUpdate = true;
        break;
      }
    }
    if (shouldUpdate) {
      _transaction(() {
        for (var table in tables) {
          var tempName = "${table}_dw5d8g2_temp";
          _db.execute("""
          CREATE TABLE "$tempName" AS SELECT * FROM "$table";
          DROP TABLE "$table";
          CREATE TABLE "$table" (
            target text,
            name TEXT,
            author TEXT,
            type int,
            tags TEXT,
            cover_path TEXT,
            time TEXT,
            display_order int,
            primary key (target, type)
          );
          INSERT INTO "$table" SELECT * FROM "$tempName";
          DROP TABLE "$tempName";
        """);
        }
      });
    }
  }

  /// Either everything in [action] is stored, or nothing and this throws.
  void _transaction(void Function() action) {
    _db.execute("BEGIN IMMEDIATE;");
    try {
      action();
      _db.execute("COMMIT;");
    } catch (_) {
      _db.execute("ROLLBACK;");
      rethrow;
    }
  }

  bool _willUpdateUI = false;

  /// 批量操作时每本都会调用, 只刷新一次
  void updateUI() {
    if (_willUpdateUI) return;
    _willUpdateUI = true;
    Future.microtask(() {
      _willUpdateUI = false;
      StateController.findOrNull(tag: "me page")?.update();
      final page = StateController.findOrNull<FavoritesPageController>();
      if (page == null) return;
      final folder = page.current;
      if (page.isNetwork == false && folderNames.contains(folder)) {
        // 数量不变时列表不会重建
        StateController.findOrNull(tag: "ComicsPageView $folder")?.refresh();
      }
      page.update();
    });
  }

  Future<List<String>> find(String target, FavoriteType type) async {
    var res = <String>[];
    for (var folder in folderNames) {
      var rows = _db.select("""
        select * from "$folder"
        where target == ? and type == ?;
      """, [target, type.key]);
      if (rows.isNotEmpty) {
        res.add(folder);
      }
    }
    return res;
  }

  Future<List<String>> findWithModel(FavoriteItem item) async {
    var res = <String>[];
    for (var folder in folderNames) {
      var rows = _db.select("""
        select * from "$folder"
        where target == ? and type == ?;
      """, [item.target, item.type.key]);
      if (rows.isNotEmpty) {
        res.add(folder);
      }
    }
    return res;
  }

  Future<void> saveData() async {
    Webdav.uploadData();
  }

  /// Read the favorites of a backup, a database or the older json format.
  /// Throws if it is not usable.
  static List<FavoriteItemWithFolderInfo> readBackup(File file) {
    if (file.uri.pathSegments.last == "localFavorite") {
      final json =
          jsonDecode(utf8.decode(file.readAsBytesSync())) as Map<String, dynamic>;
      return [
        for (final folder in json.keys)
          for (final comic in json[folder])
            FavoriteItemWithFolderInfo(FavoriteItem.fromJson(comic), folder)
      ];
    }
    if (!file.existsSync()) {
      throw const FormatException("No favorites in the backup");
    }
    // An empty file is exported when there was no database.
    if (file.lengthSync() == 0) return [];
    final db = sqlite3.open(file.path);
    try {
      if (db.select("PRAGMA quick_check(1);").first.columnAt(0) != "ok") {
        throw const FormatException("Damaged favorites database");
      }
      final folders = db
          .select("SELECT name FROM sqlite_master WHERE type='table';")
          .map((element) => element["name"] as String)
          .toList();
      final order = <String, int>{
        if (folders.contains('folder_order'))
          for (final row in db.select("select * from folder_order;"))
            row["folder_name"]: row["order_value"] ?? 0
      };
      folders.remove('folder_sync');
      folders.remove('folder_order');
      folders.sort((a, b) => (order[a] ?? 0) - (order[b] ?? 0));
      return [
        for (final folder in folders)
          for (final row
              in db.select('select * from "${folder.replaceAll('"', '""')}";'))
            FavoriteItemWithFolderInfo(FavoriteItem.fromRow(row), folder)
      ];
    } finally {
      db.dispose();
    }
  }

  /// SQLite ignores the case of ASCII letters in table names, and only of them.
  static String _foldName(String name) => name.replaceAllMapped(
      RegExp('[A-Z]+'), (match) => match[0]!.toLowerCase());

  static bool _isReservedTableName(String name) {
    final folded = _foldName(name);
    return folded == 'folder_sync' || folded == 'folder_order';
  }

  /// Whether a folder can not be created because of an existing one.
  bool _isNameUsed(String name) =>
      _isReservedTableName(name) ||
      folderNames.any((folder) => _foldName(folder) == _foldName(name));

  static FavoriteKey _key(String folder, String target, int type) =>
      (_foldName(folder), target, type);

  /// Merge the favorites of a backup and the [clock] in it, as a part of
  /// [HistoryManager.mergeBackup].
  ///
  /// With [manual], the user picked the backup to get its favorites back. Then
  /// all of them are added and nothing is deleted. With [restore] they are
  /// added as well, but what the backup itself has as deleted stays deleted.
  void mergeBackup(Database db, List<FavoriteItemWithFolderInfo> comics,
      Map<FavoriteKey, (int tick, bool deleted)> clock,
      {bool manual = false, bool restore = false}) {
    _modifiedAfterLastCache = true;
    // "Art" and "art" are the same folder, the name on this device is kept.
    final existing = {
      for (final folder in folderNames) _foldName(folder): folder
    };
    final favorites = FavoriteClock(db, 'main');
    final local = FavoriteClock.read(db);
    // The same place as in [addComic]
    final order = appdata.settings[53] == "0"
        ? 'ifnull(max(display_order), 0) + 1'
        : 'ifnull(min(display_order), 0) - 1';
    if (!manual) {
      clock.forEach((key, value) {
        final (tick, deleted) = value;
        final mine = local[key];
        if (!deleted || mine != null && mine.$1 >= tick) return;
        favorites.set(key, tick, true);
        local[key] = value;
        if (existing[key.$1] case final folder?) {
          db.execute(
              'delete from favorites."${folder.replaceAll('"', '""')}" '
              'where target == ? and type == ?;',
              [key.$2, key.$3]);
        }
      });
    }
    for (final FavoriteItemWithFolderInfo(:comic, :folder) in comics) {
      final key = _key(folder, comic.target, comic.type.key);
      var (tick, deleted) = clock[key] ?? (0, false);
      // It was deleted while the backup was exported.
      if (deleted && !manual) continue;
      if (manual) {
        // It is added now, later than any deletion so far.
        tick = FavoriteClock.after(max(tick, local[key]?.$1 ?? 0));
      } else if (local[key] case (final deletedAt, true)) {
        // Only what comes back here gets a new time. Another device may have
        // deleted the others and not uploaded that yet.
        if (restore) {
          tick = FavoriteClock.after(max(tick, deletedAt));
        } else if (tick < deletedAt) {
          continue;
        }
      }
      final table = existing.putIfAbsent(key.$1, () {
        _createTable(folder.replaceAll('"', '""'), db, 'favorites');
        return folder;
      }).replaceAll('"', '""');
      if (tick > (local[key]?.$1 ?? 0) || local[key]?.$2 == true) {
        favorites.set(key, tick, false);
        local[key] = (tick, false);
      }
      if (db.select(
          'select 1 from favorites."$table" where target == ? and type == ?;',
          [comic.target, comic.type.key]).isNotEmpty) {
        continue;
      }
      db.execute("""
          insert into favorites."$table" (target, name, author, type, tags, cover_path, time, display_order)
          values (?, ?, ?, ?, ?, ?, ?,
            (select $order from favorites."$table"));
        """, [
          comic.target,
          comic.name,
          comic.author,
          comic.type.key,
          comic.tags.join(','),
          comic.coverPath,
          comic.time,
        ]);
    }
    favorites.prune();
  }

  /// Change favorites and their clock, either both or none.
  void _change(void Function(FavoriteClock clock) action) {
    _db.execute("ATTACH DATABASE ? AS history;", ["${App.dataPath}/history.db"]);
    try {
      _transaction(() => action(FavoriteClock(_db, 'history')));
    } finally {
      _db.execute("DETACH DATABASE history;");
    }
    _modifiedAfterLastCache = true;
  }

  List<FavoriteKey> _keysIn(String folder) => [
        for (final row in _db.select(
            'select target, type from main."${folder.replaceAll('"', '""')}";'))
          if ((row['target'], row['type'])
              case (final String target, final int type))
            _key(folder, target, type)
      ];

  /// read data from json file or temp db.
  ///
  /// The file is only deleted after everything in it was stored. Otherwise it
  /// is read again after the next start.
  Future<void> readData() async {
    var file = File("${App.dataPath}/localFavorite");
    if (file.existsSync()) {
      Map<String, List<FavoriteItem>> allComics = {};
      try {
        var data = (const JsonDecoder().convert(file.readAsStringSync()))
            as Map<String, dynamic>;

        for (var key in data.keys.toList()) {
          Set<FavoriteItem> comics = {};
          for (var comic in data[key]!) {
            comics.add(FavoriteItem.fromJson(comic));
          }
          if (allComics.containsKey(key)) {
            comics.addAll(allComics[key]!);
          }
          allComics[key] = comics.toList();
        }

        _addFolders(allComics);
        file.deleteSync();
      } catch (e, s) {
        LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
      }
    } else if ((file = File("${App.dataPath}/local_favorite_temp.db"))
        .existsSync()) {
      var tmp_db = sqlite3.open(file.path);

      final folders = tmp_db
          .select("SELECT name FROM sqlite_master WHERE type='table';")
          .map((element) => element["name"] as String)
          .toList();
      folders.remove('folder_sync');
      folders.remove('folder_order');
      LogManager.addLog(LogLevel.info, "LocalFavoritesManager.readData",
          "read folders from local database $folders");
      var folderToOrder = <String, int>{};
      for (var folder in folders) {
        var res = tmp_db.select("""
        select * from folder_order
        where folder_name == ?;
      """, [folder]);
        if (res.isNotEmpty) {
          folderToOrder[folder] = res.first["order_value"];
        } else {
          folderToOrder[folder] = 0;
        }
      }
      folders.sort((a, b) {
        return folderToOrder[a]! - folderToOrder[b]!;
      });
      var res = <String, List<FavoriteItem>>{};
      for (final folder in folders) {
        var comics = tmp_db.select("""
        select * from "$folder";
      """);
        LogManager.addLog(LogLevel.info, "LocalFavoritesManager.readData",
            "read $folder gets ${comics.length} comics");
        if (comics.isEmpty) continue;
        res[folder] = comics.map(FavoriteItem.fromRow).toList();
      }
      tmp_db.dispose();
      try {
        _addFolders(res);
        file.deleteSync();
      } catch (e, s) {
        LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
      }
    } else {
      LogManager.addLog(LogLevel.info, "LocalFavoritesManager",
          "no local favorites db file found");
    }
  }

  /// Folders that exist already get what they do not contain yet.
  void _addFolders(Map<String, List<FavoriteItem>> folders) {
    folders.forEach((folder, comics) {
      if (folderNames.contains(folder)) {
        addComics(folder, comics);
      } else {
        createFolderWith(folder, comics);
      }
    });
  }

  List<String> _getTablesWithDB() {
    final tables = _db
        .select("SELECT name FROM sqlite_master WHERE type='table';")
        .map((element) => element["name"] as String)
        .toList();
    return tables;
  }

  List<String> _getFolderNamesWithDB() {
    final folders = _getTablesWithDB();
    folders.remove('folder_sync');
    folders.remove('folder_order');
    var folderToOrder = <String, int>{};
    for (var folder in folders) {
      var res = _db.select("""
        select * from folder_order
        where folder_name == ?;
      """, [folder]);
      if (res.isNotEmpty) {
        folderToOrder[folder] = res.first["order_value"];
      } else {
        folderToOrder[folder] = 0;
      }
    }
    folders.sort((a, b) {
      return folderToOrder[a]! - folderToOrder[b]!;
    });
    return folders;
  }

  void updateOrder(Map<String, int> order) {
    _transaction(() {
      for (var folder in order.keys) {
        _db.execute("""
          insert or replace into folder_order (folder_name, order_value)
          values (?, ?);
        """, [folder, order[folder]]);
      }
    });
  }

  List<FolderSync> _getFolderSyncWithDB() {
    return _db
        .select("SELECT * FROM folder_sync")
        .map((element) => FolderSync(
            element['folder_name'], element['key'], element['sync_data']))
        .toList();
  }

  void updateFolderSyncTime(FolderSync folderSync) {
    _db.execute("""
      update folder_sync
      set time = ?
      where folder_name == ?
    """, [folderSync.time, folderSync.folderName]);
  }

  void insertFolderSync(FolderSync folderSync) {
    _db.execute("""
      insert into folder_sync (folder_name, time, key, sync_data)
      values (?, ?, ?, ?)
    """, [
      folderSync.folderName,
      folderSync.time,
      folderSync.key,
      folderSync.syncData
    ]);
  }

  int count(String folderName) {
    return _db.select("""
      select count(*) as c
      from "$folderName"
    """).first["c"];
  }

  List<String> get folderNames => _getFolderNamesWithDB();

  List<FolderSync> get folderSync => _getFolderSyncWithDB();

  int maxValue(String folder) {
    return _db.select("""
        SELECT MAX(display_order) AS max_value
        FROM "$folder";
      """).firstOrNull?["max_value"] ?? 0;
  }

  int minValue(String folder) {
    return _db.select("""
        SELECT MIN(display_order) AS min_value
        FROM "$folder";
      """).firstOrNull?["min_value"] ?? 0;
  }

  List<FavoriteItem> getAllComics(String folder) {
    var rows = _db.select("""
        select * from "$folder"
        ORDER BY display_order;
      """);
    return rows.map((element) => FavoriteItem.fromRow(element)).toList();
  }

  // Legacy callers have no source. A target alone is safe only when unique.
  int? _tagType(String folder, String target, FavoriteType? type) {
    if (type != null) return type.key;
    final rows = _db.select(
        'SELECT type FROM "${folder.replaceAll('"', '""')}" WHERE target = ? LIMIT 2',
        [target]);
    if (rows.length > 1) throw StateError('Ambiguous favorite target');
    return rows.firstOrNull?['type'];
  }

  void addTagTo(String folder, String target, String tag, {FavoriteType? type}) {
    _db.execute("""
      update "${folder.replaceAll('"', '""')}"
      set tags = ? || tags
      where target = ? and type = ?
    """, ['$tag,', target, _tagType(folder, target, type)]);
    saveData();
  }

  List<FavoriteItemWithFolderInfo> allComics() {
    var res = <FavoriteItemWithFolderInfo>[];
    for (final folder in folderNames) {
      var comics = _db.select("""
        select * from "$folder";
      """);
      res.addAll(comics.map((element) =>
          FavoriteItemWithFolderInfo(FavoriteItem.fromRow(element), folder)));
    }
    return res;
  }

  /// The name for a new folder. Throws if [name] can not be used and is not to
  /// be changed.
  String _newFolderName(String name, bool renameWhenInvalidName) {
    if (name.isEmpty) {
      if (renameWhenInvalidName) {
        int i = 0;
        while (folderNames.contains(i.toString())) {
          i++;
        }
        name = i.toString();
      } else {
        throw "name is empty!";
      }
    }
    if (name.contains('"')) {
      if (renameWhenInvalidName) {
        name = name.replaceAll('"', '_');
      } else {
        throw "Invalid name";
      }
    }
    if (_isNameUsed(name)) {
      if (renameWhenInvalidName) {
        var prevName = name;
        int i = 0;
        while (_isNameUsed(prevName + i.toString())) {
          i++;
        }
        name = prevName + i.toString();
      } else {
        throw Exception("Folder is existing");
      }
    }
    return name;
  }

  /// create a folder
  String createFolder(String name, [bool renameWhenInvalidName = false]) {
    name = _newFolderName(name, renameWhenInvalidName);
    _createTable(name);
    saveData();
    return name;
  }

  /// Create a folder that has [comics] from the start, see [addComics]. When
  /// this throws there is no new folder.
  ///
  /// [sync] is stored with it, for the name that the folder gets.
  String createFolderWith(String name, List<FavoriteItem> comics,
      {bool renameWhenInvalidName = true,
      int? order,
      FolderSync Function(String name)? sync}) {
    name = _newFolderName(name, renameWhenInvalidName);
    var added = const <FavoriteItem>[];
    _change((clock) {
      _createTable(name);
      if (sync != null) insertFolderSync(sync(name));
      added = _insertAll(clock, name, comics, order, 1);
    });
    _onAdded(added);
    return name;
  }

  void _createTable(String name, [Database? db, String schema = 'main']) {
    (db ?? _db).execute("""
      create table $schema."$name"(
        target text,
        name TEXT,
        author TEXT,
        type int,
        tags TEXT,
        cover_path TEXT,
        time TEXT,
        display_order int,
        primary key (target, type)
      );
    """);
  }

  bool comicExists(String folder, String target, int type) {
    var res = _db.select("""
      select * from "$folder"
      where target == ? and type == ?;
    """, [target, type]);
    return res.isNotEmpty;
  }

  FavoriteItem getComic(String folder, String target, FavoriteType type) {
    var res = _db.select("""
      select * from "$folder"
      where target == ? and type == ?;
    """, [target, type.key]);
    if (res.isEmpty) {
      throw Exception("Comic not found");
    }
    return FavoriteItem.fromRow(res.first);
  }

  /// add comic to a folder
  ///
  /// Throws if it could not be stored, then nothing changed.
  ///
  /// This method will download cover to local, to avoid problems like changing url
  void addComic(String folder, FavoriteItem comic, [int? order]) =>
      addComics(folder, [comic], order: order);

  /// Add all [comics] that are not in [folder] yet, either all or none. Returns
  /// how many there were, or throws if they could not be stored.
  ///
  /// The first one gets [order], the others follow in [step]s. Without it they
  /// get the place that the user has set.
  int addComics(String folder, List<FavoriteItem> comics,
      {int? order, int step = 1}) {
    if (!folderNames.contains(folder)) {
      throw Exception("Folder does not exists");
    }
    var added = const <FavoriteItem>[];
    _change((clock) => added = _insertAll(clock, folder, comics, order, step));
    _onAdded(added);
    return added.length;
  }

  /// [addComics] for a button: an error is logged and is the result.
  Res<bool> tryAddComics(String folder, List<FavoriteItem> comics) {
    try {
      addComics(folder, comics);
      return const Res(true);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Favorites", "$e\n$s");
      return Res.error("添加收藏失败".tl);
    }
  }

  List<FavoriteItem> _insertAll(FavoriteClock clock, String folder,
      List<FavoriteItem> comics, int? order, int step) {
    if (order == null) {
      step = appdata.settings[53] == "0" ? 1 : -1;
      order = (step > 0 ? maxValue(folder) : minValue(folder)) + step;
    }
    final added = <FavoriteItem>[];
    final insert = _db.prepare("""
      insert or ignore into main."${folder.replaceAll('"', '""')}"
        (target, name, author, type, tags, cover_path, time, display_order)
      values (?, ?, ?, ?, ?, ?, ?, ?);
    """);
    try {
      for (final comic in comics) {
        insert.execute([
          comic.target,
          comic.name,
          comic.author,
          comic.type.key,
          comic.tags.join(','),
          comic.coverPath,
          comic.time,
          order,
        ]);
        if (_db.getUpdatedRows() == 0) continue;
        clock.add(_key(folder, comic.target, comic.type.key));
        added.add(comic);
        order = order! + step;
      }
    } finally {
      insert.dispose();
    }
    return added;
  }

  void _onAdded(List<FavoriteItem> comics) {
    updateUI();
    if (comics.isEmpty) return;
    saveData();
    comics.forEach(_saveCover);
  }

  /// Runs in the background. A favorite does not depend on it, [getCover] loads
  /// a missing one.
  Future<void> _saveCover(FavoriteItem comic) async {
    try {
      var file =
          (await (ImageManager().getImage(comic.coverPath)).last).getFile();
      var path =
          "${(await getApplicationSupportDirectory()).path}${pathSep}favoritesCover";
      var directory = Directory(path);
      if (!directory.existsSync()) {
        directory.createSync();
      }
      var hash =
          md5.convert(const Utf8Encoder().convert(comic.coverPath)).toString();
      file.copySync("$path$pathSep$hash.jpg");
    } catch (e) {
      //忽略
    }
  }

  File _cachedCover(FavoriteItem item) {
    final hash = md5.convert(utf8.encode(item.coverPath));
    return File("${App.dataPath}/favoritesCover/$hash.jpg");
  }

  /// get comic cover
  Future<File> getCover(FavoriteItem item) async {
    final file = _cachedCover(item);
    if (file.existsSync()) {
      return file;
    }
    if (item.coverPath.startsWith("file://")) {
      var data = DownloadManager()
          .getCover(item.coverPath.replaceFirst("file://", ""));
      file.createSync(recursive: true);
      file.writeAsBytesSync(data.readAsBytesSync());
      return file;
    }
    try {
      if (EhNetwork().cookiesStr == "") {
        await EhNetwork().getCookies(false);
      }
      var res = await (ImageManager().getImage(item.coverPath, {
        if (item.type == FavoriteType.ehentai) "cookie": EhNetwork().cookiesStr,
        if (item.type == FavoriteType.hitomi) "Referer": "https://hitomi.la/"
      }).last);
      file.createSync(recursive: true);
      file.writeAsBytesSync(res.getFile().readAsBytesSync());
      return file;
    } catch (e) {
      await Future.delayed(const Duration(seconds: 5));
      rethrow;
    }
  }

  /// delete a folder
  void deleteFolder(String name) {
    final table = name.replaceAll('"', '""');
    final keys = _keysIn(name);
    _change((clock) {
      for (final key in keys) {
        clock.delete(key);
      }
      clock.prune();
      _db.execute('drop table main."$table";');
      _db.execute("delete from folder_sync where folder_name = ?;", [name]);
      _db.execute("delete from folder_order where folder_name = ?;", [name]);
    });
    // Other devices do not get to know empty folders.
    if (keys.isNotEmpty) saveData();
  }

  // The deletion has committed. Never fetch a missing cover for cleanup.
  void checkAndDeleteCover(FavoriteItem item) {
    try {
      final file = _cachedCover(item);
      if (!file.existsSync()) return;
      for (final folder in folderNames) {
        final table = folder.replaceAll('"', '""');
        if (_db.select('SELECT 1 FROM main."$table" WHERE cover_path = ? LIMIT 1',
            [item.coverPath]).isNotEmpty) {
          return;
        }
      }
      file.deleteSync();
    } catch (e) {
      LogManager.addLog(LogLevel.warning, "Favorites",
          "Could not remove cached cover (${e.runtimeType})");
    }
  }

  void deleteComic(String folder, FavoriteItem comic) {
    _modifiedAfterLastCache = true;
    deleteComicWithTarget(folder, comic.target, comic.type);
    checkAndDeleteCover(comic);
  }

  void deleteComicWithTarget(String folder, String target, FavoriteType type) {
    final table = folder.replaceAll('"', '""');
    _change((clock) {
      _db.execute("""
        delete from main."$table"
        where target == ? and type == ?;
      """, [target, type.key]);
      if (_db.select("select changes();").first[0] == 0) return;
      clock.delete(_key(folder, target, type.key));
      clock.prune();
    });
    saveData();
  }

  /// Folders which contain this comic.
  List<String> foldersOf(String target, FavoriteType type) => [
        for (final folder in folderNames)
          if (comicExists(folder, target, type.key)) folder
      ];

  /// Moves a comic to another folder, or only removes it from [from] when [to]
  /// already contains it. Nothing changes when this throws.
  void moveComic(String from, String to, String target, FavoriteType type) {
    // SQLite ignores the case, it would be the same table
    if (_foldName(from) == _foldName(to)) return;
    final source = from.replaceAll('"', '""');
    final destination = to.replaceAll('"', '""');
    // The same place as in [addComic]
    final order = appdata.settings[53] == "0"
        ? 'ifnull(max(display_order), 0) + 1'
        : 'ifnull(min(display_order), 0) - 1';
    _change((clock) {
      _db.execute("""
        insert into main."$destination" (target, name, author, type, tags, cover_path, time, display_order)
        select target, name, author, type, tags, cover_path, time,
          (select $order from main."$destination")
        from main."$source" as moved
        where target == ? and type == ? and not exists (
          select 1 from main."$destination" as other
          where other.target == moved.target and other.type == moved.type);
      """, [target, type.key]);
      if (!comicExists(to, target, type.key)) {
        throw Exception("Comic not found");
      }
      _db.execute("""
        delete from main."$source"
        where target == ? and type == ?;
      """, [target, type.key]);
      if (_db.select("select changes();").first[0] != 0) {
        clock.delete(_key(from, target, type.key));
      }
      clock.add(_key(to, target, type.key));
      clock.prune();
    });
    updateUI();
    saveData();
  }

  Future<void> clearAll() async {
    // The favorites were not deleted one by one, a backup can restore them.
    _change((_) => _db.execute("delete from history.favorite_clock;"));
    _db.dispose();
    File("${App.dataPath}/local_favorite.db").deleteSync();
    await init();
    saveData();
  }

  void reorder(List<FavoriteItem> newFolder, String folder) {
    if (!folderNames.contains(folder)) {
      throw Exception("Failed to reorder: folder not found");
    }
    final table = folder.replaceAll('"', '""');
    _db.execute("BEGIN IMMEDIATE;");
    try {
      final stmt = _db.prepare(
        'UPDATE "$table" SET display_order = ? WHERE target = ? AND type = ?;',
      );
      try {
        for (int i = 0; i < newFolder.length; i++) {
          final comic = newFolder[i];
          stmt.execute([i, comic.target, comic.type.key]);
        }
      } finally {
        stmt.dispose();
      }
      _db.execute("COMMIT;");
    } catch (_) {
      _db.execute("ROLLBACK;");
      rethrow;
    }
    _modifiedAfterLastCache = true;
    updateUI();
    saveData();
  }

  void rename(String before, String after) {
    final existingFolders = folderNames;
    if (!existingFolders.contains(before)) {
      throw Exception("Folder not found: $before");
    }
    if (after.isEmpty || after.contains('"') || _isReservedTableName(after)) {
      throw "Invalid name";
    }
    if (before == after) {
      throw "Name already exists!";
    }
    final conflict = existingFolders.firstWhereOrNull(
      (f) => f != before && _foldName(f) == _foldName(after),
    );
    if (conflict != null) {
      if (conflict == after) {
        throw "Name already exists!";
      }
      throw 'Name conflicts with existing folder "$conflict" (case-insensitive)!';
    }
    final beforeEsc = before.replaceAll('"', '""');
    final afterEsc = after.replaceAll('"', '""');
    _change((clock) {
      if (_foldName(before) == _foldName(after)) {
        // SQLite treats ASCII table names case-insensitively, so rename via a
        // unique temporary name inside the same transaction.
        var temp = "__pica_rename_${DateTime.now().microsecondsSinceEpoch}";
        while (existingFolders.any((f) => _foldName(f) == _foldName(temp))) {
          temp = "${temp}_";
        }
        _db.execute('ALTER TABLE "$beforeEsc" RENAME TO "$temp";');
        _db.execute('ALTER TABLE "$temp" RENAME TO "$afterEsc";');
      } else {
        for (final key in _keysIn(before)) {
          clock.delete(key);
          clock.add(_key(after, key.$2, key.$3));
        }
        clock.prune();
        _db.execute('ALTER TABLE "$beforeEsc" RENAME TO "$afterEsc";');
      }
      _db.execute(
        "UPDATE folder_sync SET folder_name = ? WHERE folder_name = ?;",
        [after, before],
      );
      _db.execute(
        "UPDATE folder_order SET folder_name = ? WHERE folder_name = ?;",
        [after, before],
      );
    });
    saveData();
  }

  /// Throws if it could not be stored, then nothing changed.
  void onReadEnd(String target, FavoriteType type) {
    final folders = foldersOf(target, type);
    if (folders.isNotEmpty) {
      var newTime = DateTime.now()
          .toIso8601String()
          .replaceFirst("T", " ")
          .substring(0, 19);
      _transaction(() {
        for (final folder in folders) {
          String updateLocationSql = "";
          if (appdata.settings[54] == "1") {
            updateLocationSql = "display_order = ${maxValue(folder) + 1},";
          } else if (appdata.settings[54] == "2") {
            updateLocationSql = "display_order = ${minValue(folder) - 1},";
          }
          _db.execute("""
            UPDATE "${folder.replaceAll('"', '""')}"
            SET $updateLocationSql time = ?
            WHERE target = ? AND type = ?;
          """, [newTime, target, type.key]);
        }
      });
      _modifiedAfterLastCache = true;
      updateUI();
    }
    saveData();
  }

  String folderToJsonString(String folderName) {
    var data = <String, dynamic>{};
    data["info"] = "Generated by PicaComic.";
    data["website"] = "https://github.com/Pacalini/PicaComic";
    data["name"] = folderName;
    var comics = _db
        .select("select * from \"$folderName\";")
        .map((element) => FavoriteItem.fromRow(element).toJson())
        .toList();
    data["comics"] = comics;
    return const JsonEncoder().convert(data);
  }

  (bool, String) loadFolderData(String dataString) {
    try {
      var data =
          const JsonDecoder().convert(dataString) as Map<String, dynamic>;
      final name_ = data["name"] as String;
      var name = name_;
      int i = 0;
      while (_isNameUsed(name)) {
        name = name_ + i.toString();
        i++;
      }
      createFolderWith(
          name,
          [for (var json in data["comics"]) FavoriteItem.fromJson(json)],
          renameWhenInvalidName: false);
      return (false, "");
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "IO", "Failed to load data.\n$e\n$s");
      return (true, e.toString());
    }
  }

  List<FavoriteItemWithFolderInfo> search(String keyword) {
    var keywordList = keyword.split(" ");
    keyword = keywordList.first;
    var comics = <FavoriteItemWithFolderInfo>[];
    for (var table in folderNames) {
      keyword = "%$keyword%";
      var res = _db.select("""
        SELECT * FROM "$table" 
        WHERE name LIKE ? OR author LIKE ? OR tags LIKE ?;
      """, [keyword, keyword, keyword]);
      for (var comic in res) {
        comics.add(
            FavoriteItemWithFolderInfo(FavoriteItem.fromRow(comic), table));
      }
      if (comics.length > 200) {
        break;
      }
    }

    bool test(FavoriteItemWithFolderInfo comic, String keyword) {
      if (comic.comic.name.contains(keyword)) {
        return true;
      } else if (comic.comic.author.contains(keyword)) {
        return true;
      } else if (comic.comic.tags.any((element) => element.contains(keyword))) {
        return true;
      }
      return false;
    }

    for (var i = 1; i < keywordList.length; i++) {
      comics =
          comics.where((element) => test(element, keywordList[i])).toList();
    }

    return comics;
  }

  void editTags(String target, String folder, List<String> tags,
      {FavoriteType? type}) {
    _db.execute("""
        update "${folder.replaceAll('"', '""')}"
        set tags = ?
        where target = ? and type = ?;
      """, [tags.join(","), target, _tagType(folder, target, type)]);
    saveData();
  }

  final _cachedFavoritedTargets = <String, bool>{};

  bool isExist(String target) {
    if (_modifiedAfterLastCache) {
      _cacheFavoritedTargets();
    }
    return _cachedFavoritedTargets.containsKey(target);
  }

  bool _modifiedAfterLastCache = true;

  void _cacheFavoritedTargets() {
    _modifiedAfterLastCache = false;
    _cachedFavoritedTargets.clear();
    for (var folder in folderNames) {
      var res = _db.select("""
        select target from "$folder";
      """);
      for (var row in res) {
        _cachedFavoritedTargets[row["target"]] = true;
      }
    }
  }

  void updateInfo(String folder, FavoriteItem comic) {
    _db.execute("""
      update "${folder.replaceAll('"', '""')}"
      set name = ?, author = ?, cover_path = ?, tags = ?
      where target == ? and type == ?;
    """, [comic.name, comic.author, comic.coverPath, comic.tags.join(","), comic.target, comic.type.key]);
  }
}
