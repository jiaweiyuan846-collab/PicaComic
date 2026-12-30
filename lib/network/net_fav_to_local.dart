import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/pages/favorites/network_to_local.dart';

typedef GetFavoriteFunc<T extends Object> = Future<Res<List<T>>> Function(
    int page);

typedef ComicToLocalFavoriteFunc<T extends Object> = FavoriteItem Function(T);

Future<List<T>?> getFavorites<T extends Object>(BuildContext context,
    GetFavoriteFunc<T> getFavoriteFunc, Duration? interval, int? total,
    {SourceSession? session}) async {
  var comics = <T>[];

  Stream<(int, int?)> load() async* {
    yield (0, null);
    int current = 0;
    int? announced;
    int? limit = total;
    while (limit == null || current < limit) {
      if (session?.sameAccount == false) throw SourceSession.retry;
      var res = await getFavoriteFunc(current + 1);
      if (session?.sameAccount == false) throw SourceSession.retry;
      if (res.error) {
        throw res.errorMessageWithoutNull;
      }
      // Only page one sets the target. Later paginators may omit the
      // current page, and cursor sources end with an empty result.
      if (current == 0 && res.subData != null) {
        final pages = res.subData;
        if (pages is! int || pages < 0 || (pages == 0 && res.data.isNotEmpty)) {
          throw const FormatException('Invalid favorite page count');
        }
        announced = pages;
        limit = total == null ? pages : min(total, pages);
      }
      if (res.data.isEmpty) {
        if (announced != null && (current > 0 || announced > 1)) {
          throw const FormatException('Incomplete favorites');
        }
        return;
      }
      comics.addAll(res.data);
      if (interval != null) {
        await Future.delayed(interval);
      }
      current++;
      yield (current, limit);
      if (current > 5) {
        var random = Random().nextInt(500) + 500;
        await Future.delayed(Duration(milliseconds: random));
      }
    }
  }

  final pages = load();
  bool closing = false;
  final completed = await showDialog<bool>(
      barrierDismissible: false,
      context: context,
      builder: (context) => SimpleDialog(
            title: const Text("Loading..."),
            children: [
              const SizedBox(
                width: 400,
              ),
              const Center(
                child: CircularProgressIndicator(),
              ),
              StreamBuilder<(int, int?)>(
                  stream: pages,
                  builder: (context, snapshot) {
                    if (!closing && snapshot.connectionState == ConnectionState.done) {
                      closing = true;
                      final navigator = Navigator.of(context);
                      final route = ModalRoute.of<bool>(context)!;
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!route.isActive) return;
                        if (route.isCurrent) {
                          navigator.pop(!snapshot.hasError);
                        } else {
                          // An app lock or another route may now be above us.
                          navigator.removeRoute(route, !snapshot.hasError);
                        }
                        if (snapshot.hasError) {
                          showToast(message: snapshot.error.toString());
                        }
                      });
                    }
                    return Center(
                      child: Text(
                          "${snapshot.data?.$1}/${snapshot.data?.$2 ?? "?"}"),
                    );
                  }),
              Center(
                child: TextButton(
                  child: Text("取消".tl),
                  onPressed: () {
                    App.back(context);
                  },
                ),
              )
            ],
          ));
  return completed == true ? comics : null;
}

void startConvert<T extends Object>(
    GetFavoriteFunc<T> getFavoriteFunc,
    Duration? interval,
    BuildContext context,
    String folderName,
    ComicToLocalFavoriteFunc<T> toLocalFavoriteFunc,
    String key,
    bool agreeSync,
    Object syncData) async {
  final session = SourceSession(key);
  final comics = await getFavorites(context, getFavoriteFunc, interval, null,
      session: session);
  if (comics == null || !session.check()) return;
  try {
    LocalFavoritesManager().createFolderWith(
        folderName, comics.map(toLocalFavoriteFunc).toList(),
        order: 0,
        // 是否同步网络收藏
        sync: agreeSync
            ? (name) => FolderSync(name, key, jsonEncode(syncData))
            : null);
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "Favorites", "$e\n$s");
    showToast(message: "添加收藏失败".tl);
  }
}

void startFolderSync<T extends Object>(
    BuildContext context, FolderSync folderSync) async {
  final key = folderSync.key;
  final folderName = folderSync.folderName;
  final syncDataObj = folderSync.syncDataObj;

  final loadComicObj = LoadComicClass();
  final session = SourceSession(key);
  final fData = session.source?.favoriteData;
  if (fData == null) {
    showToast(message: SourceSession.retry);
    return;
  }
  final total = int.parse(appdata.settings[71]);
  final comics = await getFavorites<BaseComic>(
      context,
      (page) => loadComicObj.loadComic(fData, page, syncDataObj["folderId"]),
      null,
      total, session: session);
  if (comics == null || !session.check()) return;
  final range = comics.length;
  String direction =
      '1'; // 顺序是放到最前还是最后, 为了保证顺序和网络收藏一致, 默认最前从新到旧, 不过有些网络收藏(绅士漫画)是从旧到新
  final comicsWithRange = comics
      .getRange(0, range)
      .toList()
      .reversed
      .toList(); // 翻转一下, 保证插入顺序最终和网络收藏一致
  final lastTime = folderSync.time;
  try {
    final manager = LocalFavoritesManager();
    final current = {
      for (final comic in manager.getAllComics(folderName)) comic.target
    };
    final added = manager.addComics(
        folderName,
        [
          for (final comic in comicsWithRange.map(FavoriteItem.fromBaseComic))
            if (!current.contains(comic.target)) comic
        ],
        order: direction == "0"
            ? manager.maxValue(folderName) + 1
            : manager.minValue(folderName) - 1,
        step: direction == "0" ? 1 : -1);
    folderSync.time = getCurTime();
    manager.updateFolderSyncTime(folderSync);
    showToast(
        message: "本次更新数: ".tl +
            added.toString() +
            ", 上次更新时间: ".tl +
            lastTime);
  } catch (e, s) {
    folderSync.time = lastTime;
    LogManager.addLog(LogLevel.error, "Favorites", "$e\n$s");
    showToast(message: "添加收藏失败".tl);
  }
}
