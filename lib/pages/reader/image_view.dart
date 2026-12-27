part of pica_reader;

extension ScrollExtension on ScrollController {
  static double? futurePosition;

  void smoothTo(double value) {
    futurePosition ??= position.pixels;
    final target = (futurePosition! + value * 1.2)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    futurePosition = target;
    animateTo(target,
            duration: const Duration(milliseconds: 200), curve: Curves.linear)
        .whenComplete(() {
      // The position may be corrected before the next scroll.
      if (futurePosition == target) futurePosition = null;
    });
  }
}

const Set<PointerDeviceKind> _kTouchLikeDeviceTypes = <PointerDeviceKind>{
  PointerDeviceKind.touch,
  PointerDeviceKind.mouse,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown
};

extension ImageExt on ComicReadingPage {
  /// build comic image
  Widget buildComicView(ComicReadingPageLogic logic, BuildContext context) {
    ScrollExtension.futurePosition = null;
    final chapters = logic.chapters;
    final current = chapters[logic.order]!;
    final autoNext = logic.autoNextChapter;

    Widget buildType4() {
      // With [autoNext] the list goes on with the other chapters, and there is
      // a gap in front of each of them and after the last one.
      final firstIndex = !autoNext
          ? current.start
          : chapters.first.start - (chapters.first.order > 1 ? 1 : 0);
      final view = logic.viewId;
      return ScrollablePositionedList.builder(
        itemScrollController: logic.itemScrollController,
        itemPositionsListener: logic.itemScrollListener,
        firstIndex: firstIndex,
        itemCount:
            autoNext ? chapters.last.end - firstIndex + 1 : logic.urls.length,
        initialScrollIndex:
            current.start + (logic.index - 1).clamp(0, logic.urls.length - 1),
        addSemanticIndexes: false,
        scrollController: logic.scrollController,
        scrollBehavior: const MaterialScrollBehavior()
            .copyWith(scrollbars: false, dragDevices: _kTouchLikeDeviceTypes),
        physics: (logic.noScroll || logic.isCtrlPressed || logic.mouseScroll)
            ? const NeverScrollableScrollPhysics()
            : showNextBookPage
                // 不足一屏的漫画也能继续向后滑动
                ? const AlwaysScrollableScrollPhysics(
                    parent: ClampingScrollPhysics())
                : const ClampingScrollPhysics(),
        itemBuilder: (context, index) {
          final target = chapters.pageAt(index);
          if (target == null) {
            final next = chapters.chapterAfterGap(index);
            final backwards = next == chapters.first.order;
            return ChapterGap(
              data: readingData,
              window: chapters,
              order: backwards ? next - 1 : next,
              backwards: backwards,
            );
          }
          final (chapter, page) = target;

          double width = MediaQuery.of(context).size.width;
          double height = MediaQuery.of(context).size.height;

          double imageWidth = width;

          if (height / width < 1.2 && appdata.settings[43] == "1") {
            imageWidth = height / 1.2;
          }

          precacheComicImage(logic, context, chapter, page + 1);

          ImageProvider image = createImageProvider(logic, chapter, page);
          return ComicImage(
            filterQuality: FilterQuality.medium,
            image: image,
            width: imageWidth,
            height: imageWidth * 1.2,
            fit: BoxFit.cover,
            onStatusChanged: (owner, status) =>
                logic.setImageStatus(view, index, owner, status),
          );
        },
      );
    }

    final decoration = BoxDecoration(
      color: useDarkBackground
          ? Colors.black
          : Theme.of(context).colorScheme.surface,
    );

    /// The first and the last page of the gallery lead to other chapters. They
    /// already show the image which is there after [logic.onPageSettled].
    PhotoViewGalleryPageOptions buildTransition(bool backwards,
        PhotoViewGalleryPageOptions Function(ReaderChapter chapter) builder) {
      if (!backwards && logic._endsWithNextBook) {
        return PhotoViewGalleryPageOptions.customChild(
          disableGestures: true,
          child: NextBookView(this, logic),
        );
      }
      if (!autoNext || (backwards && logic.order == 1)) {
        return PhotoViewGalleryPageOptions.customChild(child: const SizedBox());
      }
      final order = logic.order + (backwards ? -1 : 1);
      final chapter = chapters[order];
      if (chapter != null) return builder(chapter);
      return PhotoViewGalleryPageOptions.customChild(
        disableGestures: true,
        child: Center(
          child: ChapterGap(
            data: readingData,
            window: chapters,
            order: order,
            backwards: backwards,
          ),
        ),
      );
    }

    /// Returns true if the page is not a page of this chapter.
    bool onTransitionPage(int page) {
      final last = logic.galleryLength(logic.urls.length) - 1;
      if (page != 0 && page != last) return false;
      if (page == last && logic._endsWithNextBook) {
        logic.update(["ToolBar"]);
        return true;
      }
      // Wait for the end of the animation, see [logic.onPageSettled]
      if (autoNext) return true;
      final noChapter =
          page == 0 ? logic.order == 1 : logic.order >= logic.chapterCount;
      if (noChapter) {
        logic.jumpByDeviceType(page == 0 ? 1 : last - 1);
      } else if (page == 0) {
        logic.jumpToLastChapter();
      } else {
        logic.jumpToNextChapter();
      }
      return true;
    }

    Widget buildType123() {
      final view = logic.viewId;
      PhotoViewGalleryPageOptions buildPage(
          BuildContext context, ReaderChapter chapter, int index) {
        final isCurrent = chapter == current;
        final imageProvider = createImageProvider(logic, chapter, index - 1);

        precacheComicImage(logic, context, chapter, index);

        BoxFit getFit() {
          switch (appdata.settings[41]) {
            case "1":
              return BoxFit.fitWidth;
            case "2":
              return BoxFit.fitHeight;
            default:
              return BoxFit.contain;
          }
        }

        if (isCurrent) {
          logic.photoViewControllers[index] ??= PhotoViewController();
        }

        return PhotoViewGalleryPageOptions(
          filterQuality: FilterQuality.medium,
          imageProvider: imageProvider,
          fit: getFit(),
          controller: isCurrent ? logic.photoViewControllers[index] : null,
          errorBuilder: (_, error, s, retry) {
            return ImageStatusReporter(
              status: ComicImageStatus.failed,
              onStatusChanged: (owner, status) => logic.setImageStatus(
                  view, chapter.start + index - 1, owner, status),
              child: Center(
                child: SizedBox(
                  height: 300,
                  width: 400,
                  child: Column(
                    children: [
                      Expanded(
                        child: Center(
                          child: Text(
                            error.toString(),
                            style: TextStyle(
                                color: appdata.appSettings.useDarkBackground
                                    ? Colors.white
                                    : null),
                            maxLines: 3,
                          ),
                        ),
                      ),
                      const SizedBox(
                        height: 4,
                      ),
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: Listener(
                          onPointerDown: (details) {
                            TapController.ignoreNextTap = true;
                            retry();
                          },
                          child: const SizedBox(
                            width: 84,
                            height: 36,
                            child: Center(
                              child: Text(
                                "Retry",
                                style: TextStyle(color: Colors.blue),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(
                        height: 16,
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
          heroAttributes: isCurrent
              ? PhotoViewHeroAttributes(tag: "$index/${logic.urls.length}")
              : null,
        );
      }

      return PhotoViewGallery.builder(
        backgroundDecoration: decoration,
        key: Key("${logic.readingMethod.index} ${logic.viewId}"),
        reverse: appdata.settings[9] == "2",
        scrollDirection:
            appdata.settings[9] != "3" ? Axis.horizontal : Axis.vertical,
        itemCount: logic.galleryLength(logic.urls.length),
        builder: (BuildContext context, int index) {
          if (index == 0) {
            return buildTransition(true,
                (chapter) => buildPage(context, chapter, chapter.urls.length));
          } else if (index == logic.urls.length + 1) {
            return buildTransition(
                false, (chapter) => buildPage(context, chapter, 1));
          }
          return buildPage(context, current, index);
        },
        pageController: logic.pageController,
        loadingBuilder: (context, event) {
          // The gallery uses the index of the page as its key.
          final key = context.findAncestorWidgetOfExactType<PhotoView>()!.key;
          final page = (key as ObjectKey).value as int;
          return ImageStatusReporter(
            status: ComicImageStatus.loading,
            onStatusChanged: (owner, status) => logic.setImageStatus(
                view, current.start + page - 1, owner, status),
            child: Center(
              child: SizedBox(
                width: 20.0,
                height: 20.0,
                child: CircularProgressIndicator(
                  backgroundColor: context.colorScheme.surfaceContainerHigh,
                  value: event == null || event.expectedTotalBytes == null
                      ? null
                      : event.cumulativeBytesLoaded / event.expectedTotalBytes!,
                ),
              ),
            ),
          );
        },
        onPageChanged: (i) {
          if (!onTransitionPage(i)) {
            logic.index = i;
            logic.update();
          }
        },
      );
    }

    Widget buildComicImageOrEmpty(
        {required int view,
        required ReaderChapter chapter,
        required int imageIndex,
        required BoxFit fit,
        required Alignment alignment}) {
      if (imageIndex < 0 || imageIndex >= chapter.urls.length) {
        return const SizedBox();
      }

      return ComicImage(
        key: ValueKey(imageIndex),
        image: createImageProvider(logic, chapter, imageIndex),
        fit: fit,
        alignment: alignment,
        onStatusChanged: (owner, status) => logic.setImageStatus(
            view, chapter.start + imageIndex, owner, status),
      );
    }

    Widget buildType56() {
      final view = logic.viewId;
      PhotoViewGalleryPageOptions buildPage(
          BuildContext context, ReaderChapter chapter, int index) {
        final isCurrent = chapter == current;
        precacheComicImage(logic, context, chapter, index * 2 + 1);

        if (isCurrent) {
          logic.photoViewControllers[index] ??= PhotoViewController();
        }

        int firstImage = index * 2 - 2;
        if (firstImage % 2 != 0) {
          firstImage++;
        }
        if (logic.singlePageForFirstScreen) {
          firstImage--;
        }
        var images = <int>[firstImage, firstImage + 1];
        if (logic.readingMethod == ReadingMethod.twoPageReversed) {
          images = images.reversed.toList();
        }

        return PhotoViewGalleryPageOptions.customChild(
            controller: isCurrent ? logic.photoViewControllers[index] : null,
            child: Row(
              children: [
                Expanded(
                  child: buildComicImageOrEmpty(
                    view: view,
                    chapter: chapter,
                    imageIndex: images[0],
                    fit: BoxFit.contain,
                    alignment: Alignment.centerRight,
                  ),
                ),
                Expanded(
                  child: buildComicImageOrEmpty(
                    view: view,
                    chapter: chapter,
                    imageIndex: images[1],
                    fit: BoxFit.contain,
                    alignment: Alignment.centerLeft,
                  ),
                ),
              ],
            ));
      }

      return PhotoViewGallery.builder(
        key: Key("${logic.readingMethod.index} ${logic.viewId}"),
        backgroundDecoration: decoration,
        itemCount: logic.galleryLength(logic.urls.length),
        reverse: logic.readingMethod == ReadingMethod.twoPageReversed,
        builder: (BuildContext context, int index) {
          if (index == 0) {
            return buildTransition(
                true,
                (chapter) => buildPage(context, chapter,
                    logic.galleryLength(chapter.urls.length) - 2));
          } else if (index == logic.galleryLength(logic.urls.length) - 1) {
            return buildTransition(
                false, (chapter) => buildPage(context, chapter, 1));
          }
          return buildPage(context, current, index);
        },
        pageController: logic.pageController,
        onPageChanged: (i) {
          if (!onTransitionPage(i)) {
            logic.index = logic.firstImageOf(i, logic.urls.length);
            logic.update();
          }
        },
      );
    }

    Widget body;

    if (["1", "2", "3"].contains(appdata.settings[9])) {
      body = buildType123();
    } else if (appdata.settings[9] == "4") {
      logic.photoViewControllers[0] ??= PhotoViewController();
      final controller = logic.photoViewControllers[0]!;
      body = PhotoView.customChild(
          backgroundDecoration: decoration,
          key: Key(logic.viewId.toString()),
          minScale: 1.0,
          maxScale: 2.5,
          strictScale: true,
          controller: controller,
          onScaleEnd: (context, detail, value) {
            var prev = logic.currentScale;
            logic.currentScale = value.scale ?? 1.0;
            if ((prev <= 1.05 && logic.currentScale > 1.05) ||
                (prev > 1.05 && logic.currentScale <= 1.05)) {
              logic.update();
            }
            if (appdata.settings[43] != "1") {
              return false;
            }
            return updateLocation(context, controller);
          },
          child: SizedBox(
              width: MediaQuery.of(context).size.width,
              height: MediaQuery.of(context).size.height,
              child: buildType4()));
    } else {
      body = buildType56();
    }

    void onPointerSignal(PointerSignalEvent pointerSignal) {
      logic.mouseScroll = pointerSignal.kind == PointerDeviceKind.mouse;
      if (pointerSignal is PointerScrollEvent && !logic.isCtrlPressed) {
        if (logic.readingMethod != ReadingMethod.topToBottomContinuously) {
          pointerSignal.scrollDelta.dy > 0
              ? logic.jumpToNextPage()
              : logic.jumpToLastPage();
        } else if (pointerSignal.scrollDelta.dy > 0 && logic._canOpenNextBook) {
          logic.onScrollPastEnd();
          logic._openNextBook();
        } else {
          if ((logic.scrollController.position.pixels ==
                      logic.scrollController.position.minScrollExtent &&
                  pointerSignal.scrollDelta.dy < 0) ||
              (logic.scrollController.position.pixels ==
                      logic.scrollController.position.maxScrollExtent &&
                  pointerSignal.scrollDelta.dy > 0)) {
            final controller = logic.photoViewController;
            controller?.updateMultiple(
                position: controller.position -
                    Offset(0, pointerSignal.scrollDelta.dy));
          } else if (!App.isMacOS) {
            logic._onUserScroll(pointerSignal.scrollDelta.dy);
            logic.scrollController.smoothTo(pointerSignal.scrollDelta.dy);
          }
        }
      }
    }

    return Positioned.fill(
      top: App.isDesktop ? MediaQuery.of(context).padding.top : 0,
      child: Listener(
        onPointerSignal: onPointerSignal,
        onPointerPanZoomUpdate: (event) {
          if (event.kind == PointerDeviceKind.trackpad &&
              logic.readingMethod == ReadingMethod.topToBottomContinuously) {
            if (event.scale == 1.0) {
              if (event.panDelta.dy < 0) logic._openNextBook();
              logic._onUserScroll(-event.panDelta.dy);
              logic.scrollController.smoothTo(0 - event.panDelta.dy * 1.2);
            }
          }
        },
        onPointerDown: (details) => logic.mouseScroll = false,
        child: NotificationListener<ScrollNotification>(
          child: body,
          onNotification: (notification) {
            logic._onNextBookScroll?.call(notification);
            if (notification is ScrollEndNotification) {
              Future.microtask(logic.onPageSettled);
            }
            if (notification is OverscrollNotification &&
                notification.overscroll > 0) {
              logic.onScrollPastEnd();
            }
            if (notification is! ScrollUpdateNotification) return false;
            if (!logic._isJumping) {
              TapController.lastScrollTime = DateTime.now();
            }
            logic.onScroll(
                byUser: notification.dragDetails != null,
                delta: notification.scrollDelta ?? 0);
            // update floating button
            var length = logic.data.eps?.length ?? 1;
            if (!logic.scrollController.hasClients) return false;
            // There is nothing to press at the end of a chapter.
            if (autoNext) return true;
            if (logic.scrollController.position.pixels -
                        logic.scrollController.position.minScrollExtent <=
                    0 &&
                logic.order != 0) {
              logic.showFloatingButton(-1);
            } else if (logic.scrollController.position.pixels -
                        logic.scrollController.position.maxScrollExtent >=
                    0 &&
                logic.order < length) {
              logic.showFloatingButton(1);
            } else {
              logic.showFloatingButton(0);
            }

            return true;
          },
        ),
      ),
    );
  }

  /// create a image provider, [page] starts from 0
  ImageProvider createImageProvider(
      ComicReadingPageLogic logic, ReaderChapter chapter, int page) {
    final index = chapter.start + page;
    if (logic.hdEnabled && logic.hd.chapter == logic.chapters.epoch) {
      final enhanced = logic.hd.ready[index];
      if (enhanced != null) return MemoryImage(enhanced);
    }
    final image =
        logic.data.createImageProvider(chapter.order, page, chapter.urls[page]);
    logic.chapters.trackImage(index, image);
    return image;
  }

  /// check current location of [PageView], update location when it is out of range.
  bool updateLocation(BuildContext context, PhotoViewController controller) {
    final width = MediaQuery.of(context).size.width;
    final height = MediaQuery.of(context).size.height;
    if (width / height < 1.2) {
      return false;
    }
    final currentLocation = controller.position;
    final scale = controller.scale ?? 1;
    final imageWidth = height / 1.2;
    final showWidth = width / scale;
    if (showWidth >= imageWidth && currentLocation.dx != 0) {
      controller.updateMultiple(
          position: Offset(controller.initial.position.dx, currentLocation.dy));
      return true;
    }
    if (showWidth < imageWidth) {
      final lEdge = (width - imageWidth) / 2;
      final rEdge = width - lEdge;
      final showLEdge =
          (0 - currentLocation.dx) / scale - showWidth / 2 + width / 2;
      final showREdge =
          (0 - currentLocation.dx) / scale + showWidth / 2 + width / 2;
      final updateValue = (width / 2 - (rEdge - showWidth / 2)) * scale;
      if (lEdge > showLEdge) {
        controller.updateMultiple(
            position: Offset(0 - updateValue, currentLocation.dy));
        return true;
      } else if (rEdge < showREdge) {
        controller.updateMultiple(
            position: Offset(updateValue, currentLocation.dy));
        return true;
      }
    }
    return false;
  }

  /// preload the images from [page] on, they may belong to the next chapter
  void precacheComicImage(ComicReadingPageLogic logic, BuildContext context,
      ReaderChapter chapter, int page) {
    int count = int.parse(appdata.settings[28]);
    if (!ImageManager.haveTask) {
      count += 3;
    }
    for (int i = 0; i < count; i++, page++) {
      if (page >= chapter.urls.length) {
        final next = logic.chapters[chapter.order + 1];
        if (next == null || !logic.autoNextChapter) return;
        chapter = next;
        page = 0;
      }
      precacheImage(createImageProvider(logic, chapter, page), context);
    }
  }
}
