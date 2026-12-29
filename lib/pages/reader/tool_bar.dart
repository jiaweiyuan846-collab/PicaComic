part of pica_reader;

extension ToolBar on ComicReadingPage {
  bool get isReversed => appdata.settings[9] == "2" || appdata.settings[9] == "6";

  ///构建底部工具栏
  Widget buildBottomToolBar(
      ComicReadingPageLogic logic, BuildContext context, bool showEps) {
    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: StateBuilder<ComicReadingPageLogic>(
        id: "ToolBar",
        builder: (logic) {
          var text = "E${logic.order} : P${logic.index}";
          if (logic.order == 0) {
            text = "P${logic.index}";
          }

          final isContinuous = logic.readingMethod ==
              ReadingMethod.topToBottomContinuously;

          Widget child = SizedBox(
            height: 105 + MediaQuery.of(context).padding.bottom,
            child: Column(
              children: [
                const SizedBox(
                  height: 8,
                ),
                Row(
                  children: [
                    const SizedBox(
                      width: 8,
                    ),
                    IconButton.filledTonal(
                        onPressed: () => !isReversed
                            ? logic.jumpToLastChapter()
                            : logic.jumpToNextChapter(),
                        icon: const Icon(Icons.first_page)),
                    Expanded(
                      child: buildSlider(logic),
                    ),
                    IconButton.filledTonal(
                        onPressed: () => !isReversed
                            ? logic.jumpToNextChapter()
                            : logic.jumpToLastChapter(),
                        icon: const Icon(Icons.last_page)),
                    const SizedBox(
                      width: 8,
                    ),
                  ],
                ),
                // 连续模式多一个按钮, 略微收窄后在手机上仍能放下
                IconButtonTheme(
                  data: IconButtonThemeData(
                    style: ButtonStyle(
                      visualDensity:
                          VisualDensity(horizontal: isContinuous ? -1 : 0),
                    ),
                  ),
                  child: Row(
                  children: [
                    const SizedBox(
                      width: 16,
                    ),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Container(
                          height: 24,
                          padding: const EdgeInsets.fromLTRB(6, 2, 6, 0),
                          decoration: BoxDecoration(
                            color:
                                Theme.of(context).colorScheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(text),
                        ),
                      ),
                    ),
                    if (App.isWindows)
                      Tooltip(
                        message: "${"全屏".tl}(F12)",
                        child: IconButton(
                          icon: const Icon(Icons.fullscreen),
                          onPressed: () {
                            logic.fullscreen();
                          },
                        ),
                      ),
                    if (App.isAndroid && appdata.settings[76] == "0")
                      Tooltip(
                        message: "屏幕方向".tl,
                        child: IconButton(
                          icon: () {
                            if (logic.rotation == null) {
                              return const Icon(Icons.screen_rotation_alt);
                            } else if (logic.rotation == false) {
                              return const Icon(Icons.screen_lock_portrait);
                            } else {
                              return const Icon(Icons.screen_lock_landscape);
                            }
                          }.call(),
                          onPressed: () {
                            if (logic.rotation == null) {
                              logic.rotation = false;
                              logic.update();
                              SystemChrome.setPreferredOrientations([
                                DeviceOrientation.portraitUp,
                                DeviceOrientation.portraitDown,
                              ]);
                            } else if (logic.rotation == false) {
                              logic.rotation = true;
                              logic.update();
                              SystemChrome.setPreferredOrientations([
                                DeviceOrientation.landscapeLeft,
                                DeviceOrientation.landscapeRight
                              ]);
                            } else {
                              logic.rotation = null;
                              logic.update();
                              SystemChrome.setPreferredOrientations(
                                  DeviceOrientation.values);
                            }
                          },
                        ),
                      ),
                    Tooltip(
                      message: "收藏图片".tl,
                      child: IconButton(
                        icon: const Icon(Icons.favorite_outline),
                        onPressed: () async {
                          try {
                            final selected = await selectImage();
                            if (selected == null) return;
                            final (chapter, page) = selected;
                            // 系列阅读时, 收藏属于图片所在的漫画
                            final (data, ep) =
                                readingData.resolve(chapter.order);
                            final id =
                                "${data.sourceKey}-${data.id}";
                            final owner = jsonEncode(
                                [data.sourceKey, data.id, ep, page]);
                            var image = await persistentCurrentImage(
                                await _getImageFile(selected), owner);
                            image = image.split(RegExp(r'[/\\]')).last;
                            var otherInfo = <String, dynamic>{};
                            if (data.type == ReadingType.ehentai) {
                              otherInfo["gallery"] =
                                  (data as EhReadingData)
                                      .gallery
                                      .toJson();
                            } else if (data.type ==
                                ReadingType.hitomi) {
                              otherInfo["hitomi"] =
                                  (data as HitomiReadingData)
                                      .images
                                      .map((e) => e.toMap())
                                      .toList();
                              otherInfo["galleryId"] = data.id;
                            } else if (data.type == ReadingType.jm) {
                              otherInfo["jmEpNames"] =
                                  data.eps!.values.toList();
                              otherInfo["epsId"] = data.eps!.keys
                                  .elementAt(ep - 1);
                              otherInfo["bookId"] = data.id;
                            }
                            if (data is PicacgReadingData) {
                              otherInfo["eps"] = data.eps.values.toList();
                            } else if (data.type != ComicType.other) {
                              otherInfo["eps"] =
                                  data.eps?.keys.toList() ?? [];
                            } else {
                              otherInfo["eps"] = data.eps;
                            }
                            otherInfo["url"] = chapter.urls[page];
                            var favorite = ImageFavorite(
                                id,
                                image,
                                data.title,
                                ep,
                                page + 1,
                                otherInfo);
                            if (!ImageFavoriteManager.exist(id, ep, page + 1)) {
                              ImageFavoriteManager.add(favorite);
                              showToast(message: "已添加至图片收藏".tl);
                            } else {
                              ImageFavoriteManager.delete(favorite);
                              showToast(message: "已取消图片收藏".tl);
                            }
                          } catch (e) {
                            showToast(message: e.toString());
                          }
                        },
                      ),
                    ),
                    Tooltip(
                      message: "自动翻页".tl,
                      child: IconButton(
                        icon: logic.runningAutoPageTurning
                            ? const Icon(Icons.timer)
                            : const Icon(Icons.timer_sharp),
                        onPressed: () {
                          logic.runningAutoPageTurning =
                              !logic.runningAutoPageTurning;
                          logic.update();
                          logic.autoPageTurning();
                        },
                      ),
                    ),
                    if (isContinuous)
                      Tooltip(
                        message: "自动滚动".tl,
                        child: IconButton(
                          icon: Icon(
                            Icons.keyboard_double_arrow_down,
                            color: logic.autoScrolling
                                ? Theme.of(context).colorScheme.primary
                                : null,
                          ),
                          onPressed: logic.toggleAutoScroll,
                        ),
                      ),
                    if (showEps)
                      Tooltip(
                        message: "章节".tl,
                        child: IconButton(
                          icon: const Icon(Icons.format_list_numbered),
                          onPressed: openEpsDrawer,
                        ),
                      ),
                    Tooltip(
                      message: "保存图片".tl,
                      child: IconButton(
                        icon: const Icon(Icons.save_alt),
                        onPressed: saveCurrentImage,
                      ),
                    ),
                    Tooltip(
                      message: "分享".tl,
                      child: IconButton(
                        icon: const Icon(Icons.share),
                        onPressed: share,
                      ),
                    ),
                    const SizedBox(
                      width: 5,
                    )
                  ],
                ),
                ),
              ],
            ),
          );

          child = Material(
            borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(16), topRight: Radius.circular(16)),
            surfaceTintColor: Theme.of(context).colorScheme.surfaceTint,
            elevation: 3,
            child: child,
          );

          return AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            reverseDuration: const Duration(milliseconds: 150),
            switchInCurve: Curves.fastOutSlowIn,
            transitionBuilder: (Widget child, Animation<double> animation) {
              var tween = Tween<Offset>(
                  begin: const Offset(0, 1), end: const Offset(0, 0));
              return SlideTransition(
                position: tween.animate(animation),
                child: child,
              );
            },
            child: logic.tools
                ? child
                : const SizedBox(
                    width: 0,
                    height: 0,
                  ),
          );
        },
      ),
    );
  }

  Widget buildSlider(ComicReadingPageLogic logic) {
    // 只有一页时没有可以拖动的范围
    if (logic.tools &&
        logic.urls.length > 1 &&
        logic.index != 0 &&
        logic.index != logic.urls.length + 1) {
      return CustomSlider(
        value: logic.index.toDouble(),
        min: 1,
        reversed: isReversed,
        max: logic.urls.length.toDouble(),
        divisions: logic.urls.length - 1,
        onChanged: (i) {
          logic.jumpToPage(i.toInt());
          logic.update();
        },
      );
    } else {
      return const SizedBox(
        height: 0,
      );
    }
  }

  Iterable<Widget> buildButtons(
      ComicReadingPageLogic logic, BuildContext context) sync* {
    if (context.width > context.height &&
        appdata.appSettings.showButtonsInReader) {
      if (appdata.settings[9] != "4" &&
          logic.readingMethod != ReadingMethod.topToBottom) {
        yield Positioned(
          left: 12,
          top: MediaQuery.of(context).size.height / 2 - 25,
          child: Button.icon(
            icon: const Icon(Icons.keyboard_arrow_left),
            onPressed: () {
              if (appdata.appSettings.flipPageWithClick) {
                return;
              }
              switch (logic.readingMethod) {
                case ReadingMethod.rightToLeft:
                case ReadingMethod.twoPageReversed:
                  logic.jumpToNextPage();
                default:
                  logic.jumpToLastPage();
              }
            },
            size: 24,
          ),
        );
      }
      if (appdata.settings[9] != "4" &&
          logic.readingMethod != ReadingMethod.topToBottom) {
        yield Positioned(
          right: 12,
          top: MediaQuery.of(context).size.height / 2 - 25,
          child: Button.icon(
            icon: const Icon(Icons.keyboard_arrow_right),
            onPressed: () {
              if (appdata.settings[0] == "1") {
                return;
              }
              switch (logic.readingMethod) {
                case ReadingMethod.rightToLeft:
                case ReadingMethod.twoPageReversed:
                  logic.jumpToLastPage();
                default:
                  logic.jumpToNextPage();
              }
            },
            size: 24,
          ),
        );
      }
      yield Positioned(
        left: 4,
        top: 4 + MediaQuery.of(context).padding.top,
        child: IconButton(
          iconSize: 24,
          icon: const Icon(Icons.close),
          onPressed: () => App.globalBack(),
        ),
      );
    }
  }

  ///构建顶部工具栏
  Widget buildTopToolBar(
      ComicReadingPageLogic comicReadingPageLogic, BuildContext context) {
    return Positioned(
      top: 0,
      child: StateBuilder<ComicReadingPageLogic>(
        id: "ToolBar",
        builder: (logic) => AnimatedSwitcher(
          duration: const Duration(milliseconds: 150),
          reverseDuration: const Duration(milliseconds: 150),
          switchInCurve: Curves.fastOutSlowIn,
          child: comicReadingPageLogic.tools
              ? Material(
                  surfaceTintColor: Theme.of(context).colorScheme.surfaceTint,
                  elevation: 3,
                  shadowColor:
                      Theme.of(context).colorScheme.shadow.withOpacity(0.3),
                  child: SizedBox(
                    width: MediaQuery.of(context).size.width,
                    child: Row(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
                          child: Tooltip(
                            message: "返回".tl,
                            child: IconButton(
                              iconSize: 25,
                              icon: const Icon(Icons.arrow_back_outlined),
                              onPressed: () => App.globalBack(),
                            ),
                          ),
                        ),
                        Expanded(
                          child: Container(
                            height: 50,
                            constraints: BoxConstraints(
                                maxWidth:
                                    MediaQuery.of(context).size.width - 75),
                            child: Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: Text(
                                readingData.title,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 20),
                              ),
                            ),
                          ),
                        ),
                        if (App.isIOS)
                          GestureDetector(
                            onLongPress: () async {
                              logic.hd.reset();
                              await Navigator.of(context).push(MaterialPageRoute(
                                  builder: (_) => const HdPanel()));
                              logic.refreshHd();
                            },
                            child: IconButton(
                              icon: Icon(logic.hdEnabled ? Icons.hd : Icons.hd_outlined,
                                  semanticLabel: '切换 HD，长按配对与管理缓存',
                                  color: logic.hdEnabled ? Theme.of(context).colorScheme.primary : null),
                              onPressed: () {
                                logic.toggleHd();
                                showToast(message: !logic.hdEnabled ? '已切回原图' :
                                  HdSession.paired == null ? '使用已有高清副本，长按 HD 配对电脑' : '已开启 HD，等待时显示原图');
                              },
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
                          child: Tooltip(
                            message: "阅读设置".tl,
                            child: IconButton(
                              iconSize: 25,
                              icon: const Icon(Icons.settings),
                              onPressed: () => showSettings(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ).paddingTop(MediaQuery.of(context).padding.top),
                )
              : const SizedBox(
                  width: 0,
                  height: 0,
                ),
          transitionBuilder: (Widget child, Animation<double> animation) {
            var tween = Tween<Offset>(
                begin: const Offset(0, -1), end: const Offset(0, 0));
            return SlideTransition(
              position: tween.animate(animation),
              child: child,
            );
          },
        ),
      ),
    );
  }

  ///显示当前的章节和页面位置
  Widget buildPageInfoText(
      ComicReadingPageLogic comicReadingPageLogic, BuildContext context) {
    return Positioned(
      bottom: 13,
      left: 25,
      child: StateBuilder<ComicReadingPageLogic>(
        id: "ToolBar",
        builder: (logic) {
          if (logic.isAtNextBook) return const SizedBox();
          var epName = readingData.eps?.values
                  .elementAtOrNull(comicReadingPageLogic.order - 1) ??
              "E1";
          if (epName.length > 8) {
            epName = "${epName.substring(0, 8)}...";
          }
          var text = readingData.hasEp
              ? "$epName : ${comicReadingPageLogic.index}/${comicReadingPageLogic.urls.length}"
              : "${comicReadingPageLogic.index}/${comicReadingPageLogic.urls.length}";
          return Stack(
            children: [
              Text(
                text,
                style: TextStyle(
                  fontSize: 14,
                  foreground: Paint()
                    ..style = PaintingStyle.stroke
                    ..strokeWidth = 1.4
                    ..color = (useDarkBackground ||
                            Theme.of(context).brightness == Brightness.dark)
                        ? Colors.black
                        : Colors.white,
                ),
              ),
              Text(
                text,
                style: TextStyle(
                  fontSize: 14,
                  color: useDarkBackground ? Colors.white : null,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
