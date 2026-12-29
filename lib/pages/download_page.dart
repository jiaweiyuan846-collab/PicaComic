import 'dart:async';

import '../library/series.dart';
import 'library_check.dart';
import '../hd/panel.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/pair.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';

import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/picacg/comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/ios_files_backup.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/tools/pdf.dart';
import 'package:pica_comic/tools/tags_translation.dart';
import 'package:pica_comic/pages/downloading_page.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/pages/jm/jm_comic_page.dart';
import 'package:pica_comic/pages/nhentai/comic_page.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'dart:io';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/components/components.dart';

import 'htmanga/ht_comic_page.dart';

extension ReadComic on DownloadedItem {
  ReadingData get readingData {
    final comic = this;
    return switch (comic) {
      DownloadedComic() =>
        PicacgReadingData(comic.name, comic.id, comic.eps)
          ..historyModel = comic.comicItem,
      DownloadedGallery() =>
        EhReadingData(comic.gallery)..historyModel = comic.gallery,
      DownloadedJmComic() => JmReadingData(
          comic.comic.name,
          comic.comic.id,
          comic.comic.series.values.toList(),
          comic.comic.epNames,
        )..historyModel = comic.comic,
      DownloadedHitomiComic() => HitomiReadingData(
          comic.comic.title,
          comic.comic.target,
          comic.comic.files,
          comic.link,
        )..historyModel = comic.comic,
      DownloadedHtComic() => HtReadingData(comic.comic.title, comic.comic.id)
        ..historyModel = comic.comic,
      NhentaiDownloadedComic() =>
        NhentaiReadingData(comic.title, comic.id.replaceFirst("nhentai", ""))
          ..historyModel = NhentaiComic(comic.id.replaceFirst("nhentai", ""),
              comic.name, comic.subTitle, comic.cover, {}, false, [], [], ""),
      CustomDownloadedItem() => () {
          final id = comic.id.replaceFirst("${comic.sourceKey}-", "");
          return CustomReadingData(id, comic.name,
              ComicSource.find(comic.sourceKey), comic.chapters, comic.sourceKey)
            ..historyModel = ComicInfoData(comic.name, comic.subTitle,
                comic.cover, null, {}, null, null, null, 0, null,
                comic.sourceKey, id);
        }(),
      _ => throw UnimplementedError(),
    };
  }

  void read({int? ep}) {
    final data = readingData;
    final history = data.ensureHistory();
    App.globalTo(
      () => ComicReadingPage(
        data,
        ep == null ? history?.page ?? 0 : 0,
        data.hasEp ? ep ?? history?.ep ?? 0 : 1,
      ),
    );
  }

  String get sourceTitle {
    final comic = this;
    return comic is CustomDownloadedItem ? comic.sourceName : type.name;
  }
}

extension ReadSeries on Series<DownloadedItem> {
  /// Every downloaded chapter in reading order, with the comic it belongs to.
  List<(DownloadedItem, SeriesChapter)> get chapters {
    final core = SeriesTitle.parse(items.first.name).core;
    return [
      for (final item in items) ..._chaptersOf(item, core),
    ];
  }

  static Iterable<(DownloadedItem, SeriesChapter)> _chaptersOf(
      DownloadedItem item, String core) sync* {
    final data = item.readingData;
    final label = volumeLabel(item.name, core);
    final eps = item.eps;
    for (final i in item.downloadedEps.toList()..sort()) {
      final name = eps.elementAtOrNull(i) ?? "${i + 1}";
      yield (
        item,
        SeriesChapter(data, i + 1, eps.length < 2 ? label : "$label · $name")
      );
    }
  }

  double? get size {
    double total = 0;
    for (final item in items) {
      if (item.comicSize == null) return null;
      total += item.comicSize!;
    }
    return total;
  }

  /// [order] starts from 1, null to continue reading.
  void read([int? order]) {
    if (!merged) {
      items.first.read();
      return;
    }
    final all = [for (final (_, chapter) in chapters) chapter];
    if (all.isEmpty) return;
    final data = SeriesReadingData(title, all);
    final (ep, page) = order == null ? data.resume : (order, 0);
    App.globalTo(() => ComicReadingPage(data, page, ep));
  }
}

class DownloadPageLogic extends StateController {
  ///是否正在加载
  bool loading = true;

  ///是否处于选择状态
  bool selecting = false;

  ///已选择的数量
  int selectedNum = 0;

  ///已选择的漫画, 与[comics]对应
  var selected = <bool>[];

  ///显示的漫画, 同一系列合并为一项
  var comics = <Series<DownloadedItem>>[];

  var baseComics = <Series<DownloadedItem>>[];

  bool searchMode = false;

  bool searchInit = false;

  String keyword = "";
  String keyword_ = "";

  /// 是否自动合并同系列漫画
  static bool get mergeSeries =>
      appdata.settings[26].length < 3 || appdata.settings[26][2] != "0";

  static set mergeSeries(bool value) {
    appdata.settings[26] =
        appdata.settings[26].substring(0, 2) + (value ? "1" : "0");
    appdata.updateSettings();
  }

  /// 已选择的漫画, 系列展开为其中的所有漫画
  List<DownloadedItem> get selectedComics => [
        for (int i = 0; i < selected.length; i++)
          if (selected[i]) ...comics[i].items
      ];

  int _request = 0;

  bool _started = false;

  /// 首次加载, 等待页面切换动画结束后再构建列表
  void start() async {
    if (_started) return;
    _started = true;
    await Future.wait(
        [load(), Future.delayed(const Duration(milliseconds: 300))]);
    loading = false;
    update();
  }

  /// 重新读取已下载的漫画, 保留搜索和选择状态
  Future<void> load() async {
    final request = ++_request;
    final order = switch (appdata.settings[26][0]) {
      "0" => 'time',
      "1" => 'title',
      "2" => 'subtitle',
      "3" => 'size',
      _ => throw UnimplementedError(),
    };
    final manager = DownloadManager();
    final items = await manager.loadAll(
        order, appdata.settings[26][1] == "1" ? 'asc' : 'desc');
    if (request != _request) return;
    final names = manager.seriesNames;
    final merge = mergeSeries;
    baseComics = groupSeries(
      items,
      title: (e) => e.name,
      source: (e) => e is CustomDownloadedItem ? e.sourceKey : e.type.name,
      // 其它漫画源的副标题是上传者, 不能用于区分作者
      author: (e) => e.type == DownloadType.picacg || e.type == DownloadType.jm
          ? e.subTitle
          : '',
      override: (e) => names[e.id] ?? (merge ? null : ''),
    );
    final ids = {for (final comic in selectedComics) comic.id};
    _filter();
    // 新加入系列的漫画未被用户选择过, 不能让它随系列一起被删除
    selected = [
      for (final series in comics) series.items.every((e) => ids.contains(e.id))
    ];
    selectedNum = selected.where((e) => e).length;
    if (selectedNum == 0 && ids.isNotEmpty) selecting = false;
  }

  void _filter() {
    keyword_ = keyword;
    comics = [
      for (final series in baseComics)
        if (keyword == "" ||
            series.title.toLowerCase().contains(keyword) ||
            series.items.any((e) =>
                e.name.toLowerCase().contains(keyword) ||
                e.subTitle.toLowerCase().contains(keyword)))
          series
    ];
  }

  void find() {
    if (keyword == keyword_) {
      return;
    }
    _filter();
    resetSelected();
  }

  @override
  void refresh() {
    searchMode = false;
    selecting = false;
    keyword = "";
    _filter();
    resetSelected();
    reload();
  }

  Future<void> reload() async {
    await load();
    update();
  }

  void onDownloadFinished() => unawaited(reload());

  void resetSelected() {
    selected = List.filled(comics.length, false);
    selectedNum = 0;
  }

  void toggle(int index) {
    selected[index] = !selected[index];
    selected[index] ? selectedNum++ : selectedNum--;
    selecting = selectedNum != 0;
    update();
  }
}

class DownloadPage extends StatelessWidget {
  const DownloadPage({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return StateBuilder<DownloadPageLogic>(
        init: DownloadPageLogic(),
        builder: (logic) {
          if (logic.loading) {
            logic.start();
            return const Scaffold(
              body: Center(
                child: CircularProgressIndicator(),
              ),
            );
          } else {
            return Scaffold(
              floatingActionButton: buildFAB(context, logic),
              body: SmoothCustomScrollView(
                slivers: [
                  buildAppbar(context, logic),
                  buildComics(context, logic)
                ],
              ),
            );
          }
        });
  }

  Widget buildComics(BuildContext context, DownloadPageLogic logic) {
    logic.find();
    final comics = logic.comics;
    return SliverGrid(
      delegate: SliverChildBuilderDelegate(childCount: comics.length,
          (context, index) {
        return buildItem(context, logic, index);
      }),
      gridDelegate: SliverGridDelegateWithComics(),
    );
  }

  void deleteComics(BuildContext context, DownloadPageLogic logic,
      List<DownloadedItem> comics) {
    showConfirmDialog(
        App.globalContext!,
        "确认删除".tl,
        "将删除 @count 本漫画, 此操作无法撤销, 是否继续?"
            .tlParams({"count": comics.length.toString()}), () async {
      try {
        await downloadManager.delete([for (final comic in comics) comic.id]);
      } catch (e) {
        showToast(message: e.toString());
      }
      logic.selecting = false;
      logic.resetSelected();
      logic.reload();
    });
  }

  static void setSeries(DownloadPageLogic logic,
      Iterable<DownloadedItem> comics, String? name) {
    downloadManager.setSeries([for (final comic in comics) comic.id], name);
    logic.selecting = false;
    logic.resetSelected();
    logic.reload();
  }

  void mergeSelected(DownloadPageLogic logic) {
    final comics = logic.selectedComics;
    final controller =
        TextEditingController(text: displayTitle(comics.first.name));
    showDialog(
      context: App.globalContext!,
      builder: (context) => AlertDialog(
        title: Text("合并为系列".tl),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(labelText: "系列名称".tl),
        ),
        actions: [
          TextButton(
              onPressed: () => App.globalBack(), child: Text("取消".tl)),
          TextButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isEmpty) return;
              App.globalBack();
              setSeries(logic, comics, name);
            },
            child: Text("确认".tl),
          ),
        ],
      ),
    );
  }

  void downloadFont() async {
    bool canceled = false;
    var cancelToken = CancelToken();
    var controller = showLoadingDialog(
      App.globalContext!,
      onCancel: () {
        canceled = true;
        cancelToken.cancel();
      },
      barrierDismissible: false,
      allowCancel: true,
      message: "Downloading",
    );
    var dio = logDio();
    try {
      await dio.download(
        "https://raw.githubusercontent.com/Pacalini/PicaComic/master/fonts/NotoSansSC-Regular.ttf",
        "${App.dataPath}/font.ttf",
        cancelToken: cancelToken,
      );
    } catch (e) {
      showToast(message: "下载失败".tl);
      controller.close();
      return;
    }
    if (!canceled) {
      controller.close();
      showToast(message: "下载完成".tl);
    }
  }

  void exportAsPdf(DownloadedItem? comic, DownloadPageLogic logic) async {
    if (comic == null) {
      final comics = logic.selectedComics;
      if (comics.length == 1) comic = comics.first;
    }
    if (comic == null) {
      showToast(message: "请选择一个漫画".tl);
      return;
    }
    var file = File("${App.dataPath}/font.ttf");
    if (!App.isWindows && !await file.exists()) {
      showConfirmDialog(App.globalContext!, "缺少字体".tl,
          "需要下载字体文件(10.1MB), 是否继续?".tl, downloadFont);
    } else {
      bool canceled = false;
      var controller = showLoadingDialog(
        App.globalContext!,
        onCancel: () => canceled = true,
        allowCancel: false,
      );
      var fileName = "${comic.name}.pdf";
      fileName = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '');
      try {
        await createPdfFromComicWithIsolate(
            title: comic.name,
            comicPath: "${downloadManager.path}/${downloadManager.getDirectory(comic.id)}",
            savePath: "${App.cachePath}/$fileName",
            chapters: comic.eps,
            chapterIndexes: comic.downloadedEps);
        if (!canceled) {
          controller.close();
          await exportPdf("${App.cachePath}/$fileName");
        }
      } catch (_) {
        showToast(message: "导出失败".tl);
      } finally {
        controller.close();
      }
    }
  }

  void showExporting(Future<bool?> Function() task) async {
    // 等待菜单关闭
    await Future.delayed(const Duration(milliseconds: 200));
    final controller = showLoadingDialog(App.globalContext!,
        barrierDismissible: false, allowCancel: false, message: "打包中".tl);
    try {
      final res = await task();
      if (res == false) {
        showToast(message: ["导出失败".tl, exportMessage].nonNulls.join("\n"));
      }
    } catch (_) {
      showToast(message: "导出失败".tl);
    } finally {
      controller.close();
    }
  }

  Widget buildItem(BuildContext context, DownloadPageLogic logic, int index) {
    final selected = logic.selected[index];
    final series = logic.comics[index];
    final first = series.items.first;
    final size = series.size;
    return Padding(
      padding: const EdgeInsets.all(2),
      child: Container(
        decoration: BoxDecoration(
            color: selected
                ? Theme.of(context).colorScheme.surfaceContainerHighest
                : Colors.transparent,
            borderRadius: const BorderRadius.all(Radius.circular(16))),
        child: DownloadedComicTile(
          name: series.title,
          author: first.subTitle,
          imagePath: downloadManager.getCover(first.id),
          type: series.merged
              ? "${first.sourceTitle} · ${"共 @count 本".tlParams({
                      "count": series.items.length.toString()
                    })}"
              : first.sourceTitle,
          count: series.items.length,
          tag: first.tags,
          onTap: () {
            if (logic.selecting) {
              logic.toggle(index);
            } else {
              showInfo(series, logic, context);
            }
          },
          size: size?.toStringAsFixed(2) ?? "未知大小".tl,
          onLongTap: () {
            if (logic.selecting) return;
            logic.toggle(index);
          },
          onSecondaryTap: (details) {
            showDesktopMenu(App.globalContext!,
                Offset(details.globalPosition.dx, details.globalPosition.dy), [
              DesktopMenuEntry(
                text: "阅读".tl,
                onClick: () => series.read(),
              ),
              DesktopMenuEntry(
                text: "删除".tl,
                onClick: () => deleteComics(context, logic, series.items),
              ),
              DesktopMenuEntry(
                text: "导出".tl,
                onClick: () => showExporting(() => series.merged
                    ? exportComics(series.items)
                    : exportComic(first.id, first.name, first.eps)),
              ),
              if (!series.merged)
                DesktopMenuEntry(
                  text: "导出为pdf".tl,
                  onClick: () => exportAsPdf(first, logic),
                ),
              DesktopMenuEntry(
                text: "查看漫画详情".tl,
                onClick: () {
                  Future.delayed(const Duration(milliseconds: 300), () {
                    if (series.merged) {
                      showInfo(series, logic, App.globalContext!);
                    } else {
                      toComicInfoPage(first);
                    }
                  });
                },
              ),
              DesktopMenuEntry(
                text: "复制路径".tl,
                onClick: () {
                  Future.delayed(const Duration(milliseconds: 300), () {
                    final paths = series.items.map((e) =>
                        "${downloadManager.path}/${downloadManager.getDirectory(e.id)}");
                    Clipboard.setData(ClipboardData(text: paths.join("\n")));
                  });
                },
              ),
            ]);
          },
        ),
      ),
    );
  }

  void toComicInfoPage(DownloadedItem comic) => _toComicInfoPage(comic);

  void showInfo(Series<DownloadedItem> series, DownloadPageLogic logic,
      BuildContext context) {
    final view = _DownloadedInfoView(series, logic);
    if (UiMode.m1(context)) {
      showModalBottomSheet(context: context, builder: (context) => view);
    } else {
      showSideBar(App.globalContext!, view, useSurfaceTintColor: true);
    }
  }

  Widget buildFAB(BuildContext context, DownloadPageLogic logic) =>
      FloatingActionButton(
        enableFeedback: true,
        onPressed: () {
          if (!logic.selecting) {
            logic.selecting = true;
            logic.update();
          } else {
            if (logic.selectedNum == 0) return;
            deleteComics(context, logic, logic.selectedComics);
          }
        },
        child: logic.selecting
            ? const Icon(Icons.delete_forever_outlined)
            : const Icon(Icons.checklist_outlined),
      );

  Widget buildTitle(BuildContext context, DownloadPageLogic logic) {
    if (logic.searchMode && !logic.selecting) {
      final FocusNode focusNode = FocusNode();
      focusNode.requestFocus();
      bool focus = logic.searchInit;
      logic.searchInit = false;
      return TextField(
        focusNode: focus ? focusNode : null,
        decoration:
        InputDecoration(border: InputBorder.none, hintText: "搜索".tl),
        onChanged: (s) {
          logic.keyword = s.toLowerCase();
          logic.update();
        },
      );
    } else {
      return logic.selecting
          ? Text("已选择 @num 个项目".tlParams({"num": logic.selectedNum.toString()}))
          : Text("已下载".tl);
    }
  }

  Widget buildAppbar(BuildContext context, DownloadPageLogic logic) {
    return SliverAppbar(
      radius: UiMode.m1(context) ? 0 : 16,
      color: logic.selecting
        ? Theme.of(context).colorScheme.primaryContainer
        : null,
      leading: logic.selecting
          ? IconButton(
          onPressed: () {
            logic.selecting = false;
            logic.resetSelected();
            logic.update();
          },
          icon: const Icon(Icons.close))
          : IconButton(
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.arrow_back)),
      title: buildTitle(context, logic),
      actions: buildActions(context, logic),
    );
  }

  List<Widget> buildActions(BuildContext context, DownloadPageLogic logic) {
    return [
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: "排序".tl,
          child: IconButton(
            icon: const Icon(Icons.sort),
            onPressed: () async {
              bool changed = false;
              await showDialog(
                  context: context,
                  builder: (context) => SimpleDialog(
                    title: Text("漫画排序模式".tl),
                    children: [
                      SizedBox(
                        width: 400,
                        child: Column(
                          children: [
                            ListTile(
                              title: Text("漫画排序模式".tl),
                              trailing: Select(
                                initialValue:
                                int.parse(appdata.settings[26][0]),
                                onChange: (i) {
                                  appdata.settings[26] = appdata
                                      .settings[26]
                                      .setValueAt(i.toString(), 0);
                                  appdata.updateSettings();
                                  changed = true;
                                },
                                values: ["时间", "漫画名", "作者名", "大小"].tl,
                              ),
                            ),
                            ListTile(
                              title: Text("自动合并同系列漫画".tl),
                              trailing: StatefulSwitch(
                                initialValue: DownloadPageLogic.mergeSeries,
                                onChanged: (b) {
                                  DownloadPageLogic.mergeSeries = b;
                                  changed = true;
                                },
                              ),
                            ),
                            ListTile(
                              title: Text("倒序".tl),
                              trailing: StatefulSwitch(
                                initialValue:
                                appdata.settings[26][1] == "1",
                                onChanged: (b) {
                                  if (b) {
                                    appdata.settings[26] = appdata
                                        .settings[26]
                                        .setValueAt("1", 1);
                                  } else {
                                    appdata.settings[26] = appdata
                                        .settings[26]
                                        .setValueAt("0", 1);
                                  }
                                  appdata.updateSettings();
                                  changed = true;
                                },
                              ),
                            ),
                          ],
                        ),
                      )
                    ],
                  ));
              if (changed) {
                logic.refresh();
              }
            },
          ),
        ),
      if (!logic.selecting && !logic.searchMode)
        IconButton(
          tooltip: '本地查重与回收站',
          icon: const Icon(Icons.find_in_page_outlined),
          onPressed: () async {
            await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const LibraryCheck()));
            if (context.mounted) logic.refresh();
          },
        ),
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: "下载管理器".tl,
          child: IconButton(
            icon: const Icon(Icons.download_for_offline),
            onPressed: () {
              showPopUpWidget(
                App.globalContext!,
                const DownloadingPage(),
              );
            },
          ),
        )
      else if (logic.selecting)
        Tooltip(
          message: "更多".tl,
          child: IconButton(
            icon: const Icon(Icons.more_horiz),
            onPressed: () {
              showMenu(
                  context: context,
                  position: RelativeRect.fromLTRB(
                      MediaQuery.of(context).size.width - 60,
                      50,
                      MediaQuery.of(context).size.width - 60,
                      50),
                  items: [
                    if (App.isIOS)
                      PopupMenuItem(
                        child: const Text('电脑超分 · HD'),
                        onTap: () {
                          final ids = [
                            for (final comic in logic.selectedComics) comic.id
                          ];
                          Future.microtask(() {
                            if (context.mounted) {
                              Navigator.of(context).push(MaterialPageRoute(
                                  builder: (_) => HdPanel(books: ids)));
                            }
                          });
                        },
                      ),
                    PopupMenuItem(
                      child: Text("全选".tl),
                      onTap: () {
                        logic.selected =
                            List.filled(logic.comics.length, true);
                        logic.selectedNum = logic.comics.length;
                        logic.update();
                      },
                    ),
                    if (logic.selectedComics.length > 1)
                      PopupMenuItem(
                        child: Text("合并为系列".tl),
                        onTap: () => Future.delayed(
                          const Duration(milliseconds: 200),
                          () => mergeSelected(logic),
                        ),
                      ),
                    if (logic.selectedNum > 0)
                      PopupMenuItem(
                        child: Text("拆开系列".tl),
                        onTap: () => setSeries(logic, logic.selectedComics, ""),
                      ),
                    if (logic.selectedNum > 0)
                      PopupMenuItem(
                        child: Text("恢复自动识别系列".tl),
                        onTap: () =>
                            setSeries(logic, logic.selectedComics, null),
                      ),
                    PopupMenuItem(
                      child: Text("导出".tl),
                      onTap: () => exportSelectedComic(context, logic),
                    ),
                    if (App.isIOS)
                      PopupMenuItem(
                        child: Text("复制到「文件」App".tl),
                        onTap: () => Future.delayed(
                          const Duration(milliseconds: 200),
                          () => backupSelectedToIosFiles(
                            App.globalContext!,
                            logic,
                          ),
                        ),
                      ),
                    PopupMenuItem(
                      child: Text("导出为pdf".tl),
                      onTap: () => exportAsPdf(null, logic),
                    ),
                    PopupMenuItem(
                      child: Text("查看漫画详情".tl),
                      onTap: () => Future.delayed(
                          const Duration(milliseconds: 200), () {
                        final comics = logic.selectedComics;
                        if (comics.length != 1) {
                          showToast(message: "请选择一个漫画".tl);
                        } else {
                          toComicInfoPage(comics.first);
                        }
                      }),
                    ),
                    PopupMenuItem(
                      child: Text("添加至本地收藏".tl),
                      onTap: () => Future.delayed(
                        const Duration(milliseconds: 200),
                            () => addToLocalFavoriteFolder(
                            App.globalContext!, logic),
                      ),
                    ),
                  ]);
            },
          ),
        ),
      if (!logic.selecting)
        Tooltip(
          message: "搜索".tl,
          child: IconButton(
            icon: const Icon(Icons.search),
            onPressed: () {
              logic.searchMode = !logic.searchMode;
              logic.searchInit = true;
              if (!logic.searchMode) {
                logic.keyword = "";
              }
              logic.update();
            },
          ),
        ),
      if (App.isIOS && !logic.selecting && !logic.searchMode)
        PopupMenuButton<String>(
          tooltip: "更多".tl,
          icon: const Icon(Icons.more_vert),
          onSelected: (value) {
            if (value == 'hd') {
              Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HdPanel()));
            } else if (value == 'backup_all') {
              backupAllComicsToIosFiles(App.globalContext!);
            } else if (value == 'clear_backup') {
              showClearIosFilesBackupDialog(App.globalContext!);
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem<String>(
              value: 'hd',
              child: Text('电脑超分 · HD'),
            ),
            PopupMenuItem<String>(
              value: 'backup_all',
              child: Text("备份全部到「文件」App".tl),
            ),
            PopupMenuItem<String>(
              value: 'clear_backup',
              child: Text("清空「文件」App 备份目录".tl),
            ),
          ],
        ),
    ];
  }

  void backupSelectedToIosFiles(BuildContext context, DownloadPageLogic logic) {
    final selectedComics = logic.selectedComics;
    if (selectedComics.isEmpty) {
      showToast(message: "请选择漫画".tl);
      return;
    }
    showIosFilesBackupDialog(context, selectedComics);
  }

  void exportSelectedComic(BuildContext context, DownloadPageLogic logic) {
    if (logic.selectedNum == 0) {
      showToast(message: "请选择漫画".tl);
    } else {
      final comics = logic.selectedComics;
      showExporting(() => comics.length > 1
          ? exportComics(comics)
          : exportComic(comics.first.id, comics.first.name, comics.first.eps));
    }
  }

  void addToLocalFavoriteFolder(BuildContext context, DownloadPageLogic logic) {
    String? folder;
    showDialog(
        context: App.globalContext!,
        builder: (context) => SimpleDialog(
              title: const Text("复制到..."),
              children: [
                SizedBox(
                  width: 400,
                  height: 132,
                  child: Column(
                    children: [
                      ListTile(
                        title: Text("收藏夹".tl),
                        trailing: Select(
                          width: 156,
                          values: LocalFavoritesManager().folderNames,
                          initialValue: null,
                          onChange: (i) =>
                              folder = LocalFavoritesManager().folderNames[i],
                        ),
                      ),
                      const Spacer(),
                      Center(
                        child: FilledButton(
                          child: Text("确认".tl),
                          onPressed: () {
                            if (folder == null) {
                              return;
                            }
                            final comics = [
                              for (var comic in logic.selectedComics)
                                    switch (comic.type) {
                                      DownloadType.picacg =>
                                        FavoriteItem.fromPicacg(
                                            (comic as DownloadedComic)
                                                .comicItem
                                                .toBrief()),
                                      DownloadType.ehentai =>
                                        FavoriteItem.fromEhentai(
                                            (comic as DownloadedGallery)
                                                .gallery
                                                .toBrief()),
                                      DownloadType.jm =>
                                        FavoriteItem.fromJmComic(
                                            (comic as DownloadedJmComic)
                                                .comic
                                                .toBrief()),
                                      DownloadType.nhentai => FavoriteItem
                                          .fromNhentai(NhentaiComicBrief(
                                              comic.name,
                                              (comic as NhentaiDownloadedComic)
                                                  .cover,
                                              comic.id,
                                              "",
                                              const [])),
                                      DownloadType.hitomi =>
                                        FavoriteItem.fromHitomi((comic
                                                as DownloadedHitomiComic)
                                            .comic
                                            .toBrief(comic.link, comic.cover)),
                                      DownloadType.htmanga =>
                                        FavoriteItem.fromHtcomic(
                                            (comic as DownloadedHtComic)
                                                .comic
                                                .toBrief()),
                                      DownloadType.other => () {
                                          var c =
                                              (comic as CustomDownloadedItem);
                                          return FavoriteItem.custom(
                                              CustomComic(
                                                  c.name,
                                                  c.subTitle,
                                                  c.cover,
                                                  c.comicId,
                                                  c.tags,
                                                  "",
                                                  c.sourceKey));
                                        }(),
                                      DownloadType.favorite =>
                                        throw UnimplementedError(),
                                    }
                            ];
                            final res = LocalFavoritesManager()
                                .tryAddComics(folder!, comics);
                            if (res.error) {
                              showToast(message: res.errorMessage!);
                              return;
                            }
                            App.globalBack();
                          },
                        ),
                      ),
                      const SizedBox(
                        height: 16,
                      ),
                    ],
                  ),
                )
              ],
            ));
  }
}

/// 信息面板. 漫画在阅读器中被删除后, 更新内容或关闭面板
class _DownloadedInfoView extends StatefulWidget {
  const _DownloadedInfoView(this.series, this.logic);

  final Series<DownloadedItem> series;

  final DownloadPageLogic logic;

  @override
  State<_DownloadedInfoView> createState() => _DownloadedInfoViewState();
}

class _DownloadedInfoViewState extends State<_DownloadedInfoView> {
  late var series = widget.series;

  late final _updater = Pair<Object?, void Function()>(null, _onUpdate);

  @override
  void initState() {
    super.initState();
    widget.logic.stateUpdaters.add(_updater);
  }

  @override
  void dispose() {
    widget.logic.stateUpdaters.remove(_updater);
    super.dispose();
  }

  void _onUpdate() {
    if (!mounted) return;
    final ids = {for (final comic in series.items) comic.id};
    final current = widget.logic.baseComics
        .where((e) => e.items.any((comic) => ids.contains(comic.id)))
        .firstOrNull;
    if (current == null) {
      // 上面可能还有阅读器, 只关闭这一层
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    } else if (series.merged) {
      setState(() => series = current);
    }
  }

  @override
  Widget build(BuildContext context) => series.merged
      ? DownloadedSeriesInfoView(series, widget.logic)
      : DownloadedComicInfoView(series.items.first, widget.logic);
}

class DownloadedComicInfoView extends StatefulWidget {
  const DownloadedComicInfoView(this.item, this.logic, {Key? key})
      : super(key: key);
  final DownloadedItem item;
  final DownloadPageLogic logic;

  @override
  State<DownloadedComicInfoView> createState() =>
      _DownloadedComicInfoViewState();
}

class _DownloadedComicInfoViewState extends State<DownloadedComicInfoView> {
  String name = "";
  List<String> eps = [];
  List<int> downloadedEps = [];
  late final comic = widget.item;

  deleteEpisode(int i) {
    showConfirmDialog(context, "确认删除".tl, "要删除这个章节吗".tl, () async {
      var message = await DownloadManager().deleteEpisode(comic, i);
      if (message == null) {
        setState(() {});
      } else {
        showToast(message: message);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    getInfo();
    return Padding(
      padding: const EdgeInsets.only(left: 16, right: 16),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(0, 16, 0, 16),
            child: Text(
              name,
              style: const TextStyle(fontSize: 22),
            ),
          ),
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 300,
                childAspectRatio: 4,
              ),
              itemBuilder: (BuildContext context, int i) {
                return Padding(
                  padding: const EdgeInsets.all(4),
                  child: InkWell(
                    borderRadius: const BorderRadius.all(Radius.circular(16)),
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius:
                            const BorderRadius.all(Radius.circular(16)),
                        color: downloadedEps.contains(i)
                            ? Theme.of(context).colorScheme.primaryContainer
                            : Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                      ),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 16,
                          ),
                          Expanded(
                            child: Text(
                              eps[i],
                            ),
                          ),
                          const SizedBox(
                            width: 4,
                          ),
                          if (downloadedEps.contains(i))
                            const Icon(Icons.download_done),
                          const SizedBox(
                            width: 16,
                          ),
                        ],
                      ),
                    ),
                    onTap: () => readSpecifiedEps(i),
                    onLongPress: () {
                      deleteEpisode(i);
                    },
                    onSecondaryTapDown: (details) {
                      deleteEpisode(i);
                    },
                  ),
                );
              },
              itemCount: eps.length,
            ),
          ),
          SizedBox(
              height: 50,
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                        onPressed: () {
                          App.globalBack();
                          _toComicInfoPage(widget.item);
                        },
                        child: Text("查看详情".tl)),
                  ),
                  const SizedBox(
                    width: 16,
                  ),
                  Expanded(
                    child: FilledButton(
                        onPressed: () => read(), child: Text("阅读".tl)),
                  ),
                ],
              )),
          SizedBox(
            height: MediaQuery.of(context).padding.bottom,
          )
        ],
      ),
    );
  }

  void getInfo() {
    name = comic.name;
    eps = comic.eps;
    downloadedEps = comic.downloadedEps;
  }

  void read() {
    comic.read();
  }

  void readSpecifiedEps(int i) {
    comic.read(ep: i + 1);
  }
}

/// Chapters of comics which were downloaded separately but belong together.
class DownloadedSeriesInfoView extends StatelessWidget {
  const DownloadedSeriesInfoView(this.series, this.logic, {super.key});

  final Series<DownloadedItem> series;

  final DownloadPageLogic logic;

  void showComic(BuildContext context, DownloadedItem comic) {
    App.globalBack();
    const DownloadPage().showInfo(
        Series(comic.name, [comic], false), logic, App.globalContext!);
  }

  @override
  Widget build(BuildContext context) {
    final chapters = series.chapters;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Text(
              series.title,
              style: const TextStyle(fontSize: 22),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: chapters.length,
              itemBuilder: (context, i) {
                final (comic, chapter) = chapters[i];
                return ListTile(
                  contentPadding: const EdgeInsets.only(left: 8),
                  title: Text(chapter.name,
                      maxLines: 2, overflow: TextOverflow.ellipsis),
                  onTap: () => series.read(i + 1),
                  trailing: PopupMenuButton<void Function()>(
                    onSelected: (action) => action(),
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: () => showComic(context, comic),
                        child: Text("管理章节".tl),
                      ),
                      PopupMenuItem(
                        value: () {
                          App.globalBack();
                          DownloadPage.setSeries(logic, [comic], "");
                        },
                        child: Text("移出系列".tl),
                      ),
                      PopupMenuItem(
                        value: () {
                          App.globalBack();
                          const DownloadPage()
                              .deleteComics(App.globalContext!, logic, [comic]);
                        },
                        child: Text("删除".tl),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          SizedBox(
            height: 50,
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.tonal(
                    onPressed: () {
                      App.globalBack();
                      DownloadPage.setSeries(logic, series.items, "");
                    },
                    child: Text("拆开系列".tl),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: FilledButton(
                    onPressed: () => series.read(),
                    child: Text("继续阅读".tl),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: MediaQuery.of(context).padding.bottom),
        ],
      ),
    ));
  }
}

class DownloadedComicTile extends ComicTile {
  final String size;
  final File imagePath;
  final String author;
  final String name;
  final String type;
  final List<String> tag;
  final void Function() onTap;
  final void Function() onLongTap;
  final void Function(TapDownDetails details) onSecondaryTap;

  @override
  List<String>? get tags => tag.map((e) =>
    App.locale.languageCode == "zh"
        ? e.translateTagsToCN
        : e
  ).toList();

  @override
  String get description => "${size}MB";

  @override
  Widget get image {
    final cover = Image.file(
      imagePath,
      cacheWidth: coverCacheWidth,
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      errorBuilder: (_, __, ___) => const Icon(Icons.error_outline),
    );
    if (count < 2) return cover;
    return Stack(
      children: [
        Positioned.fill(child: cover),
        Positioned(
          right: 4,
          top: 4,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.6),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              "×$count",
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }

  /// Comics in this series, the brief layout has no room for the badge.
  final int count;

  @override
  void onTap_() => onTap();

  @override
  String get subTitle => author;

  @override
  String get title => name;

  @override
  void onLongTap_() => onLongTap();

  @override
  void onSecondaryTap_(details) => onSecondaryTap(details);

  @override
  String? get badge => type;

  const DownloadedComicTile(
      {required this.size,
      required this.imagePath,
      required this.author,
      required this.name,
      required this.onTap,
      required this.onLongTap,
      required this.onSecondaryTap,
      required this.type,
      required this.tag,
      this.count = 1,
      super.key});
}

void _toComicInfoPage(DownloadedItem comic) {
  var context = App.mainNavigatorKey!.currentContext!;
  if (comic is DownloadedComic) {
    context.to(() => PicacgComicPage((comic).comicItem.id, null));
  } else if (comic is DownloadedGallery) {
    context.to(() => EhGalleryPage((comic).gallery.toBrief()));
  } else if (comic is DownloadedJmComic) {
    context.to(() => JmComicPage((comic).comic.id));
  } else if (comic is DownloadedHitomiComic) {
    context.to(() => HitomiComicPage(comic.toBrief()));
  } else if (comic is DownloadedHtComic) {
    context.to(() => HtComicPage(comic.id.replaceFirst('Ht', '')));
  } else if (comic is NhentaiDownloadedComic) {
    context.to(() => NhentaiComicPage(comic.id.replaceFirst("nhentai", "")));
  } else if (comic is CustomDownloadedItem) {
    context.to(() => ComicPage(sourceKey: comic.sourceKey, id: comic.comicId));
  }
}
