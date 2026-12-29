library pica_reader;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import '../../hd/client.dart';
import '../../hd/library.dart';
import '../../hd/panel.dart';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/components/custom_slider.dart';
import 'package:pica_comic/components/scrollable_list/src/item_positions_listener.dart';
import 'package:pica_comic/components/scrollable_list/src/scrollable_positioned_list.dart';
import 'package:pica_comic/components/window_frame.dart';
import 'package:pica_comic/foundation/image_loader/base_image_provider.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/foundation/image_loader/file_image_loader.dart';
import 'package:pica_comic/foundation/image_loader/stream_image_provider.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/library/search.dart' show normalize;
import 'package:pica_comic/library/series.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/download_page.dart'
    show DownloadPageLogic, ReadComic;
import 'package:pica_comic/tools/keep_screen_on.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/tools/save_image.dart';
import 'package:pica_comic/tools/time.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import '../../foundation/app.dart';
import '../../foundation/ui_mode.dart';
import '../../network/hitomi_network/hitomi_main_network.dart';
import '../../network/hitomi_network/hitomi_models.dart';
import '../../tools/key_down_event.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/tools/translations.dart';

import '../jm/jm_comments_page.dart';

part 'eps_view.dart';

part 'image_view.dart';

part 'image.dart';

part 'touch_control.dart';

part 'reading_logic.dart';

part 'reading_chapters.dart';

part 'tool_bar.dart';

part 'auto_scroll.dart';

part 'next_book.dart';

part 'next_book_page.dart';

part 'reading_type.dart';

part 'reading_settings.dart';

part 'reading_data.dart';

///阅读器
class ComicReadingPage extends StatelessWidget {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  final ReadingData readingData;

  History? get history =>
      readingData is SeriesReadingData ? null : readingData.history;

  final int initialPage;

  final int initialEp;

  ReadingType get type => readingData.type;

  ComicReadingPage(this.readingData, this.initialPage, this.initialEp,
      {super.key}) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.picacg(
      String target, this.initialEp, List<String> eps, String title,
      {super.key, this.initialPage = 1})
      : readingData = PicacgReadingData(title, target, eps) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.ehentai(Gallery gallery, {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = EhReadingData(gallery) {
    StateController.put(ComicReadingPageLogic(
        1,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.jmComic(JmComicInfo comic, this.initialEp,
      {super.key, this.initialPage = 1})
      : readingData = JmReadingData(
          comic.name,
          comic.id,
          comic.series.values.toList(),
          comic.epNames,
        ) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.hitomi(HitomiComic comic, String link,
      {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = HitomiReadingData(
          comic.title,
          comic.target,
          comic.files,
          link,
        ) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.htmanga(String target, String title,
      {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = HtReadingData(title, target) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.nhentai(String target, String title,
      {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = NhentaiReadingData(title, target) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  /// Each comic of a series keeps its own history.
  void _updateSeriesHistory(SeenPosition seen, bool updateMePage) {
    final (data, ep) = readingData.resolve(seen.order);
    final history = data.ensureHistory();
    if (history == null) return;
    history.ep = ep;
    history.page = seen.page;
    history.maxPage = seen.length;
    history.readEpisode.add(ep);
    final isEnd = data.isLastChapter(ep) && readingData.isChapterEnd(seen);
    if (isEnd) history.finished = true;
    if (isEnd && seen.order == readingData.eps!.length) {
      history.ep = 0;
      history.page = 0;
    }
    HistoryManager()
        .saveReadHistory(history, updateMePage, null, readingData.comicIds);
  }

  _updateHistory(ComicReadingPageLogic? logic, bool updateMePage) {
    // No image was shown yet. Keep the position of the last time.
    final seen = logic!.seen;
    if (seen == null) {
      if (updateMePage) {
        scheduleMicrotask(
            () => StateController.findOrNull(tag: "me_page")?.update());
      }
      return;
    }
    if (readingData is SeriesReadingData) {
      _updateSeriesHistory(seen, updateMePage);
      return;
    }
    if (history == null) return;
    final isEnd = readingData.isLastChapter(seen.order) &&
        readingData.isChapterEnd(seen);
    if (readingData.hasEp) {
      if (seen.order == 1 && seen.page == 1) {
        history?.ep = 0;
        history?.page = 0;
      } else {
        if (isEnd) {
          history?.ep = 0;
          history?.page = 0;
        } else {
          history?.ep = seen.order;
          history?.page = seen.page;
        }
      }
    } else {
      if (seen.page == 1) {
        history?.ep = 0;
        history?.page = 0;
      } else {
        history?.ep = 1;
        history?.page = seen.page;
      }
    }
    history!.maxPage = seen.length;
    history!.readEpisode.add(seen.order);
    if (isEnd) history!.finished = true;
    HistoryManager().saveReadHistory(history!, updateMePage);
  }

  /// 编号与其它漫画源的漫画相同时不保存进度, 打开时说明原因
  void _tellHistoryConflict() {
    String short(String title) => title.characters.length > 20
        ? "${title.characters.take(20)}…"
        : title;
    final data = readingData;
    final series = data is SeriesReadingData;
    final conflicts = [
      for (final book
          in series ? {for (final c in data.chapters) c.data} : {data})
        if (HistoryManager().findOther(book.id, book.historyType)
            case final other?)
          (book, other)
    ];
    if (conflicts.isEmpty) return;
    final (book, other) = conflicts.first;
    final name = !series
        ? "这本".tl
        : (conflicts.length > 1 ? "《@name》等@count本" : "《@name》").tlParams({
            "count": conflicts.length.toString(),
            "name": short(book.title),
          });
    showToast(
      message: "@book和《@title》（@source）编号相同，只能记住一本的进度，这次不记。想改记这一本，先在历史记录里删掉那本。"
          .tlParams({
        "book": name,
        "source": other.type.sourceName.tl,
        "title": short(other.title),
      }),
      maxLines: 10,
      duration: const Duration(seconds: 4),
    );
  }

  bool get useDarkBackground => appdata.appSettings.useDarkBackground;

  @override
  Widget build(BuildContext context) {
    return StateBuilder<ComicReadingPageLogic>(initState: (logic) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersive);
      if (appdata.settings[14] == "1") {
        setKeepScreenOn();
      }
      if (appdata.settings[76] == "1") {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight
        ]);
      } else if (appdata.settings[76] == "2") {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown
        ]);
      }
      //进入阅读器时清除内存中的缓存, 并且增大限制
      BaseImageProvider.clearCache();
      BaseImageProvider.setCacheSizeLimit(100 * 1024 * 1024);
      logic.openEpsView = openEpsDrawer;
      Future.microtask(_tellHistoryConflict);
      if (useDarkBackground) {
        Future.microtask(() =>
            StateController.findOrNull<WindowFrameController>()
                ?.setDarkTheme());
      }
    }, dispose: (logic) {
      logic.close();
      logic.clearPhotoViewControllers();
      if (logic.listenVolume != null) {
        logic.listenVolume!.stop();
      }
      // 接着看下一本时, 新的阅读器已经打开, 只移除自己
      logic.dispose();
      // 更新本地收藏
      if (logic.seen case final seen?) {
        final (current, _) = readingData.resolve(seen.order);
        try {
          LocalFavoritesManager()
              .onReadEnd(current.favoriteId, current.favoriteType);
        } catch (e, s) {
          // 只影响收藏夹里的顺序, 历史记录仍要保存
          LogManager.addLog(LogLevel.error, "Favorites", "$e\n$s");
          Future.microtask(() => showToast(message: "收藏夹未更新".tl));
        }
      }
      // 保存历史记录, 打开下一本之前已经保存过
      if (logic.replaced) {
        scheduleMicrotask(
            () => StateController.findOrNull(tag: "me_page")?.update());
      } else {
        _updateHistory(logic, true);
      }
      // 更新漫画详情页面, 它显示的可能是之前看完的那本
      if (!logic.replacing) {
        Future.microtask(() {
          if (history != null && BaseComicPage.tagsStack.isNotEmpty) {
            BaseComicPage.tagsStack.last.updateHistory(history);
          }
        });
      }
      // 以下由新的阅读器继续使用
      if (logic.replaced) return;
      //清除缓存并减小最大缓存
      BaseImageProvider.clearCache();
      BaseImageProvider.setCacheSizeLimit(50 * 1024 * 1024);
      ComicImage.clear();
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      if (appdata.settings[14] == "1") {
        cancelKeepScreenOn();
      }
      // 退出全屏
      if (logic.isFullScreen) {
        logic.fullscreen();
      }
      if (!DownloadManager().isDownloading) {
        ImageManager.clearTasks();
      }
      if (appdata.settings[76] != "0") {
        SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      }
      if (useDarkBackground) {
        Future.microtask(() =>
            StateController.findOrNull<WindowFrameController>()?.resetTheme());
      }
    }, builder: (logic) {
      return DefaultTextStyle.merge(
        style: TextStyle(
          color: useDarkBackground ? Colors.white : null,
          fontSize: 16,
        ),
        child: Scaffold(
          backgroundColor: useDarkBackground ? Colors.black : null,
          endDrawerEnableOpenDragGesture: false,
          key: _scaffoldKey,
          endDrawer: Drawer(
            child: buildEpsView(),
          ),
          floatingActionButton: buildEpChangeButton(logic),
          body: StateBuilder<ComicReadingPageLogic>(builder: (logic) {
            if (logic.isLoading) {
              loadInfo(logic);
              return const Center(
                child: CircularProgressIndicator(),
              );
            } else if (logic.urls.isNotEmpty) {
              //监听音量键
              if (appdata.settings[7] == "1" && !logic.replaced) {
                if (logic.listenVolume == null) {
                  logic.listenVolume = ListenVolumeController(
                      () {
                        if (logic._canRead) logic.jumpToLastPage();
                      },
                      () {
                        if (logic._canRead) logic.jumpToNextPage();
                      });
                  logic.listenVolume!.listenVolumeChange();
                }
              } else if (logic.listenVolume != null) {
                logic.listenVolume!.stop();
                logic.listenVolume = null;
              }

              if (appdata.settings[9] == "4") {
                logic.scrollManager ??= ScrollManager(logic);
              }

              var body = Listener(
                onPointerMove: TapController.onPointerMove,
                onPointerUp: TapController.onTapUp,
                onPointerDown: TapController.onTapDown,
                // 移动鼠标时展开自动滚动的小条
                onPointerHover: (_) => logic._barIdleTime = Duration.zero,
                behavior: HitTestBehavior.translucent,
                onPointerCancel: TapController.onTapCancel,
                child: Stack(
                  children: [
                    buildComicView(logic, context),
                    if (MediaQuery.of(context).platformBrightness ==
                            Brightness.dark &&
                        appdata.appSettings.reduceBrightnessInDarkMode)
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          child: ColoredBox(
                            color: Colors.black.withOpacity(0.2),
                          ),
                        ),
                      ),

                    if (showNextBookPage &&
                        logic.readingMethod ==
                            ReadingMethod.topToBottomContinuously)
                      NextBookSheet(this, logic),

                    if (appdata.appSettings.showPageInfoInReader)
                      buildPageInfoText(logic, context),

                    //底部工具栏
                    buildBottomToolBar(logic, context, readingData.hasEp),

                    ...buildButtons(logic, context),

                    //顶部工具栏
                    buildTopToolBar(logic, context),

                    if (logic.autoScrolling &&
                        logic.readingMethod ==
                            ReadingMethod.topToBottomContinuously)
                      const AutoScrollBar(),
                  ],
                ),
              );

              return Builder(builder: (context) {
                logic._route = ModalRoute.of(context);
                logic._checkVisibility();
                return KeyboardListener(
                  focusNode: logic.focusNode,
                  autofocus: true,
                  onKeyEvent: logic.handleKeyboard,
                  child: body,
                );
              });
            } else {
              return buildErrorView(logic, context);
            }
          }),
        ),
      );
    });
  }

  Widget buildErrorView(ComicReadingPageLogic logic, BuildContext context) {
    return SafeArea(
        child: Stack(
      children: [
        Positioned(
          left: 8,
          top: 12,
          child: IconButton(
            icon: const Icon(
              Icons.arrow_back,
            ),
            onPressed: () => App.globalBack(),
          ),
        ),
        Positioned(
          top: MediaQuery.of(App.globalContext!).size.height / 2 - 80,
          left: 0,
          right: 0,
          child: const Align(
            alignment: Alignment.topCenter,
            child: Icon(
              Icons.error_outline,
              size: 60,
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: MediaQuery.of(App.globalContext!).size.height / 2 - 10,
          child: Align(
            alignment: Alignment.topCenter,
            child: Text(
              logic.errorMessage ?? "未知错误".tl,
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: MediaQuery.of(App.globalContext!).size.height / 2 + 30,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 250,
              height: 40,
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: () {
                        logic.change();
                      },
                      child: Text("重试".tl),
                    ),
                  ),
                  const SizedBox(
                    width: 8,
                  ),
                  Expanded(
                      child: FilledButton(
                    onPressed: () {
                      if (!readingData.hasEp) {
                        showToast(message: "没有其它章节".tl);
                        return;
                      }
                      if (MediaQuery.of(context).size.width > 600) {
                        showSideBar(
                          context,
                          buildEpsView(),
                          title: null,
                          useSurfaceTintColor: true,
                          addTopPadding: true,
                          width: 400,
                        );
                      } else {
                        showModalBottomSheet(
                          context: context,
                          useSafeArea: false,
                          builder: (context) {
                            return buildEpsView();
                          },
                        );
                      }
                    },
                    child: Text("切换章节".tl),
                  )),
                ],
              ),
            ),
          ),
        ),
      ],
    ));
  }

  void loadInfo(ComicReadingPageLogic logic) async {
    logic.urls = [];
    final view = logic.viewId;
    final res = await logic.chapters.load(logic.order);
    // Another chapter was opened, or the reader was closed.
    if (view != logic.viewId || !logic.isLoading) return;
    if (res.error) {
      logic.errorMessage = res.errorMessage;
      logic.isLoading = false;
      logic.refreshHd();
      logic.update();
    } else {
      logic.onChapterLoaded(res.data);
    }
  }

  Widget buildEpsView() {
    return EpsView(readingData);
  }

  void openEpsDrawer() {
    var context = App.globalContext!;
    if (MediaQuery.of(context).size.width > 600) {
      showSideBar(
        context,
        buildEpsView(),
        title: null,
        useSurfaceTintColor: true,
        width: 400,
        addTopPadding: true,
      );
    } else {
      showModalBottomSheet(
        context: context,
        useSafeArea: false,
        builder: (context) {
          return buildEpsView();
        },
      );
    }
  }

  /// The image to share, save or collect.
  ///
  /// Asks when there are several images on the screen, they may belong to
  /// different chapters. Only images which are shown count. Null if there is
  /// none, e.g. at a chapter which could not be loaded or while the images are
  /// still loading.
  Future<(ReaderChapter, int)?> selectImage() async {
    var logic = StateController.find<ComicReadingPageLogic>();
    final items = logic.shownImages;
    if (items.isEmpty) {
      showToast(
          message: (logic.visibleImages.isEmpty
                  ? "屏幕上没有图片"
                  : "图片还没有显示出来")
              .tl);
      return null;
    }
    if (items.length == 1) return items.first;
    final severalChapters = items.first.$1 != items.last.$1;
    (ReaderChapter, int)? res;
    await showDialog(
        context: App.globalContext!,
        builder: (context) {
          return SimpleDialog(
            title: Text("选择屏幕上的图片".tl),
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 400,
                ),
                child: Column(
                  children: [
                    for (var item in items)
                      ListTile(
                        title: Text((item.$2 + 1).toString()),
                        subtitle: severalChapters
                            ? Text(readingData.eps?.values
                                    .elementAtOrNull(item.$1.order - 1) ??
                                "")
                            : null,
                        onTap: () {
                          res = item;
                          App.globalBack();
                        },
                        trailing: const Icon(Icons.arrow_right),
                      )
                  ],
                ),
              )
            ],
          );
        });
    return res;
  }

  Future<File> _getFileFromStream(Stream<DownloadProgress> stream) async {
    await for (var event in stream) {
      if (event.finished) {
        return event.getFile();
      }
    }
    throw "failed";
  }

  Future<File> _getImageFile((ReaderChapter, int) image) {
    final (chapter, page) = image;
    return _getFileFromStream(
        readingData.loadImage(chapter.order, page, chapter.urls[page]));
  }

  void share() async {
    final image = await selectImage();
    if (image == null) return;
    shareImage(await _getImageFile(image));
  }

  void saveCurrentImage() async {
    final image = await selectImage();
    if (image == null) return;
    saveImage(await _getImageFile(image));
  }

  /// 换成[next], 从[ReadingData.start]打开, 从没看过时可以指定[ep]. 当前漫画的进度先保存, 返回时
  /// 直接退出阅读器
  void openNext(ComicReadingPageLogic logic, ReadingData next, [int? ep]) {
    _updateHistory(logic, false);
    logic.replaced = true;
    logic.listenVolume?.stop();
    logic.close();
    final (startEp, startPage) = next.start;
    App.globalOff(() {
      final page = ComicReadingPage(next, startPage, ep ?? startEp);
      StateController.find<ComicReadingPageLogic>()
        ..replacing = true
        ..isFullScreen = logic.isFullScreen;
      return page;
    });
  }

  Widget? buildEpChangeButton(ComicReadingPageLogic logic) {
    if (!readingData.hasEp) return null;
    // 位置留给[AutoScrollBar], 停下后再出现. 返回null时, 旧按钮在消失的动画中仍会挡住点按
    if (logic.autoScrolling) return const SizedBox();
    // 连点停止时, 多余的点按也不能翻页
    if (logic._justStopped) {
      return const AbsorbPointer(child: SizedBox.square(dimension: 56));
    }
    switch (logic.showFloatingButtonValue) {
      case -1:
        return FloatingActionButton(
          onPressed: () => logic.jumpToLastChapter(),
          child: const Icon(Icons.arrow_back_ios_outlined),
        );
      case 0:
        return null;
      case 1:
        return Hero(
            tag: "FAB",
            child: StateBuilder<ComicReadingPageLogic>(
              id: "FAB",
              builder: (logic) {
                return Container(
                  width: 58,
                  height: 58,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                      color: Theme.of(App.globalContext!)
                          .colorScheme
                          .primaryContainer,
                      borderRadius: BorderRadius.circular(16)),
                  child: Stack(
                    children: [
                      Positioned.fill(
                          child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => logic.jumpToNextChapter(),
                          borderRadius: BorderRadius.circular(16),
                          child: Center(
                              child: Icon(
                            Icons.arrow_forward_ios,
                            size: 24,
                            color: Theme.of(App.globalContext!)
                                .colorScheme
                                .onPrimaryContainer,
                          )),
                        ),
                      )),
                      Positioned(
                        bottom: 0,
                        left: 0,
                        right: 0,
                        height: logic.fABValue,
                        child: ColoredBox(
                          color: Theme.of(App.globalContext!)
                              .colorScheme
                              .surfaceTint
                              .withOpacity(0.2),
                          child: const SizedBox.expand(),
                        ),
                      )
                    ],
                  ),
                );
              },
            ));
    }
    return null;
  }
}
