part of pica_reader;

extension PageControllerExtension on PageController{
  void animatedJumpToPage(int page){
    final current = this.page?.round() ?? 0;
    if((current - page).abs() > 1){
      jumpToPage(page > current ? page - 1 : page + 1);
    }
    animateToPage(page, duration: const Duration(milliseconds: 300), curve: Curves.ease);
  }

  void jumpByDeviceType(int page) {
    if(StateController.find<ComicReadingPageLogic>().mouseScroll) {
      jumpToPage(page);
    } else {
      animatedJumpToPage(page);
    }
  }
}

class ComicReadingPageLogic extends StateController {
  final hd = HdWindow();
  bool hdEnabled = false;
  bool hdClosed = false;
  AppLifecycleListener? hdLifecycle;
  bool hdPaused = false;
  void closeHd() {
    hdClosed = true;
    hdLifecycle?.dispose();
    hd.reset();
  }

  void toggleHd() {
    hdLifecycle ??= AppLifecycleListener(
      onPause: () {
        hdPaused = true;
        hd.reset();
      },
      onResume: () {
        hdPaused = false;
        refreshHd();
      },
    );
    hdEnabled = !hdEnabled;
    refreshHd();
    update();
  }

  void refreshHd() {
    if (hdClosed || hdPaused || !hdEnabled || isLoading || urls.isEmpty) {
      hd.reset();
      return;
    }
    final current = chapters[order];
    if (current == null) {
      hd.reset();
      return;
    }
    unawaited(hd.focus(
        chapters.epoch,
        current.start + (index - 1).clamp(0, urls.length - 1),
        autoNextChapter ? chapters.last.end : current.end, (i, job) async {
      final target = chapters.pageAt(i);
      if (target == null) throw const HdError('章节分隔');
      final (chapter, page) = target;
      final (data, ep) = this.data.resolve(chapter.order);
      final book = data.downloadId;
      final lib = await HdLibrary.local;
      job.check();
      Uint8List? bytes;
      if (data.downloaded && data.checkEpDownloaded(ep)) {
        final file = await DownloadManager().getImageAsync(book, data.hasEp ? ep : 0, page);
        if (await file.length() > 24 * mib) throw const HdError('图片过大');
        bytes = await file.readAsBytes();
      } else {
        await for (final result in data.loadImage(ep, page, chapter.urls[page]).timeout(const Duration(seconds: 15))) {
          job.check();
          if (result.finished) bytes = result.data ?? await result.getFile().readAsBytes();
        }
      }
      job.check();
      if (bytes == null) throw const HdError('页面未就绪');
      return (await lib.page(book, bytes, HdSession.paired?.enhance, job, persist: false)).bytes;
    }, () {
      if (!hdClosed && hdEnabled && !isLoading) update();
    }));
  }

  ///控制页面, 用于非从上至下(连续)阅读方式
  late PageController pageController;

  ///用于从上至下(连续)阅读方式, 跳转至指定项目
  var itemScrollController = ItemScrollController();

  ///用于从上至下(连续)阅读方式, 获取当前滚动到的元素的序号
  var itemScrollListener = ItemPositionsListener.create();

  ///用于从上至下(连续)阅读方式, 控制滚动
  var scrollController = ScrollController(keepScrollOffset: true);

  ///用于从上至下(连续)阅读方式, 获取放缩大小
  PhotoViewController get photoViewController => photoViewControllers[index]
      ?? photoViewControllers[0]!;

  var photoViewControllers = <int, PhotoViewController>{};

  ListenVolumeController? listenVolume;

  ScrollManager? scrollManager;

  String? errorMessage;

  void clearPhotoViewControllers(){
    photoViewControllers.forEach((key, value) => value.dispose());
    photoViewControllers.clear();
  }

  bool noScroll = false;

  bool mouseScroll = false;

  double currentScale = 1.0;

  bool get isCtrlPressed => HardwareKeyboard.instance.isControlPressed;

  /// 双页模式下是否在第一页时显示单页
  bool get singlePageForFirstScreen => appdata.implicitData[1] == '1';

  var focusNode = FocusNode();

  static int _getIndex(int initPage) {
    if (appdata.settings[9] == "5" || appdata.settings[9] == "6") {
      return initPage % 2 == 1 ? initPage : initPage - 1;
    } else {
      return initPage;
    }
  }

  static int _getPage(int initPage) {
    if (appdata.settings[9] == "5" || appdata.settings[9] == "6") {
      return (initPage + 2) ~/ 2;
    } else {
      return initPage;
    }
  }

  ComicReadingPageLogic(this.order, this.data, int initialPage, this.updateHistory){
    if(initialPage <= 0){
      initialPage = 1;
    }
    pageController =
        PageController(initialPage: _getPage(initialPage));
    _index = _getIndex(initialPage);
    order <= 0 ? order = 1 : order;
    itemScrollListener.itemPositions.addListener(_onPositionsChanged);
  }

  /// 读到章末时自动接上下一章
  bool get autoNextChapter => appdata.settings[90] == "1";

  int get chapterCount => data.hasEp ? max(1, data.eps!.length) : 1;

  late final chapters = ChapterWindow(
    count: chapterCount,
    fetch: data.loadEp,
    onChange: _onChaptersChanged,
  );

  /// 每次重新打开章节时改变, 用于区分新旧页面
  int viewId = 0;

  /// 上次跳转后用户是否滚动过
  bool _scrolled = false;

  void _onChaptersChanged() {
    if (hdClosed || isLoading) return;
    refreshHd();
    update();
    // 正停在章节之间等待加载
    if (readingMethod != ReadingMethod.topToBottomContinuously) {
      SchedulerBinding.instance.addPostFrameCallback((_) => onPageSettled());
    }
  }

  /// 接近章末时提前加载下一章
  void preloadNextChapter({bool retry = false}) {
    if (!autoNextChapter || isLoading || urls.isEmpty) return;
    if (length - index <= max(8, int.parse(appdata.settings[28]) + 3)) {
      chapters.extend(order + 1, retry: retry);
    }
  }

  /// 已看过的图片只保留附近的几页
  void _releaseImages() {
    final chapter = chapters[order];
    if (chapter == null) return;
    chapters.releaseImages(chapter.start + index - 1,
        before: 10, after: 30);
  }

  void markRead() {
    final (data, ep) = this.data.resolve(order);
    data.ensureHistory()?.readEpisode.add(ep);
  }

  /// 不重新加载, 直接切换到已加载的章节
  void _enterChapter(ReaderChapter chapter, int page) {
    order = chapter.order;
    urls = chapter.urls;
    markRead();
    index = page;
  }

  /// 从上至下(连续): 当前章节和页码由屏幕顶部的图片决定
  void _onPositionsChanged() {
    if (hdClosed || isLoading || chapters.isEmpty) return;
    if (readingMethod != ReadingMethod.topToBottomContinuously) return;
    final positions = itemScrollListener.itemPositions.value;
    if (positions.isEmpty) return;
    final top = positions.map((e) => e.index).reduce(min);
    if (autoNextChapter && top < chapters.first.start) {
      chapters.extend(chapters.first.order - 1);
    }
    var target = chapters.pageAt(top);
    if (target == null) {
      final next = chapters[chapters.chapterAfterGap(top)];
      target = next != null
          ? (next, 0)
          : (chapters.last, chapters.last.urls.length - 1);
    }
    if (autoNextChapter && _scrolled && _isAtBottom &&
        chapters.last.order == chapters.count) {
      // 最后几页较短时, 最后一页不会到达屏幕顶部
      target = (chapters.last, chapters.last.urls.length - 1);
    }
    final (chapter, page) = target;
    if (chapter.order != order) {
      _enterChapter(chapter, page + 1);
      update(["ToolBar"]);
    } else if (page + 1 != index) {
      final backwards = page + 1 < index;
      index = page + 1;
      if (autoNextChapter && backwards && page < 3) {
        chapters.extend(order - 1);
      }
      update(["ToolBar"]);
    }
  }

  void onScroll() => _scrolled = true;

  bool get _isAtBottom {
    if (!scrollController.hasClients) return false;
    final position = scrollController.position;
    return position.hasContentDimensions &&
        position.pixels >= position.maxScrollExtent - 1;
  }

  /// 双页模式下首尾页之间的页数, 包含首尾的过渡页
  int galleryLength(int length) {
    if (!readingMethod.isTwoPage) return length + 2;
    return (length + (singlePageForFirstScreen ? 2 : 1)) ~/ 2 + 2;
  }

  /// 图片所在的页, [page]从1开始
  int galleryPageOf(int page) {
    if (!readingMethod.isTwoPage) return page;
    return singlePageForFirstScreen ? page ~/ 2 + 1 : (page + 1) ~/ 2;
  }

  /// 一页中的第一张图片, 从1开始
  int firstImageOf(int galleryPage, int length) {
    if (!readingMethod.isTwoPage) return galleryPage;
    return singlePageForFirstScreen
        ? (galleryPage * 2 - 2).clamp(1, length)
        : galleryPage * 2 - 1;
  }

  /// 是否停在章节之间的过渡页, 此时没有可以缩放的图片
  bool get isBetweenChapters {
    if (readingMethod == ReadingMethod.topToBottomContinuously ||
        !pageController.hasClients) {
      return false;
    }
    final page = pageController.page?.round() ?? 1;
    return page == 0 || page == galleryLength(length) - 1;
  }

  /// 翻页动画结束, 停在首尾的过渡页时进入相邻的章节
  void onPageSettled() {
    if (hdClosed || isLoading || urls.isEmpty || !autoNextChapter) return;
    if (readingMethod == ReadingMethod.topToBottomContinuously) return;
    if (!pageController.hasClients) return;
    final position = pageController.page ?? 1;
    final page = position.round();
    if ((position - page).abs() > 0.01) return;
    final lastPage = galleryLength(length) - 1;
    if (page != 0 && page != lastPage) return;
    final target = page == 0 ? order - 1 : order + 1;
    if (target < 1 || target > chapterCount) {
      if (page != 0) showToast(message: "已读完".tl);
      jumpByDeviceType(page == 0 ? 1 : lastPage - 1);
      return;
    }
    final chapter = chapters[target];
    if (chapter == null) {
      chapters.extend(target);
      return;
    }
    final entry =
        page == 0 ? galleryLength(chapter.urls.length) - 2 : 1;
    // 旧页面在下一帧才移除
    final controllers = photoViewControllers.values.toList();
    photoViewControllers = {};
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final controller in controllers) {
        controller.dispose();
      }
    });
    viewId++;
    pageController = PageController(initialPage: entry);
    _enterChapter(chapter, firstImageOf(entry, chapter.urls.length));
    update();
    final name = data.eps?.values.elementAtOrNull(target - 1);
    if (name != null) showToast(message: name);
  }

  /// 重新显示当前位置
  void restartView() {
    if (isLoading || urls.isEmpty) return;
    _resetView(index);
    update();
  }

  void _resetView(int page) {
    viewId++;
    _scrolled = false;
    itemScrollListener.itemPositions.removeListener(_onPositionsChanged);
    itemScrollController = ItemScrollController();
    itemScrollListener = ItemPositionsListener.create();
    itemScrollListener.itemPositions.addListener(_onPositionsChanged);
    scrollController = ScrollController(keepScrollOffset: true);
    pageController = PageController(initialPage: galleryPageOf(page));
  }

  /// 章节加载完成
  void onChapterLoaded(List<String> pages) {
    chapters.open(order, pages);
    urls = pages;
    isLoading = false;
    if (_index > length) {
      _resetView(length);
      _index = length;
    }
    refreshHd();
    update();
    preloadNextChapter();
  }


  final void Function() updateHistory;

  ReadingData data;

  bool isLoading = true;

  ///旋转方向: null-跟随系统, false-竖向, true-横向
  bool? rotation;

  ///是否应该显示悬浮按钮, 为-1表示显示上一章, 为0表示不显示, 为1表示显示下一章
  int showFloatingButtonValue = 0;

  double fABValue = 0;

  void showFloatingButton(int value) {
    if (value == 0) {
      if (showFloatingButtonValue != 0) {
        showFloatingButtonValue = 0;
        fABValue = 0;
        update();
      }
    }
    if (value == 1 && showFloatingButtonValue == 0) {
      showFloatingButtonValue = 1;
      update();
    } else if (value == -1 && showFloatingButtonValue == 0 && order != 1) {
      showFloatingButtonValue = -1;
      update();
    }
  }

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  late int _index;

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  int get index => _index;

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  set index(int value) {
    _index = value;
    refreshHd();
    for (var element in _indexChangeCallbacks) {
      element(value);
    }
    updateHistory();
    _releaseImages();
    preloadNextChapter(retry: value < length);
  }

  final _indexChangeCallbacks = <void Function(int)>[];

  void addIndexChangeCallback(void Function(int) callback){
    _indexChangeCallbacks.add(callback);
  }

  void removeIndexChangeCallback(void Function(int) callback){
    _indexChangeCallbacks.remove(callback);
  }

  ///当前的章节位置, 从1开始
  int order;

  ///工具栏是否打开
  bool tools = false;

  ///是否显示设置窗口
  bool showSettings = false;

  ///所有的图片链接
  var urls = <String>[];

  void change() {
    isLoading = !isLoading;
    update();
  }

  ReadingMethod get readingMethod =>
      ReadingMethod.values[int.parse(appdata.settings[9]) - 1];

  void jumpToNextPage() {
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      _scrollBy(600);
    } else {
      _turnPage(1);
    }
  }

  void jumpToLastPage() {
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      _scrollBy(-600);
    } else {
      _turnPage(-1);
    }
  }

  void _scrollBy(double offset) {
    // 音量键和自动翻页可能在章节加载时触发
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    scrollController.jumpTo((position.pixels + offset)
        .clamp(position.minScrollExtent, position.maxScrollExtent));
  }

  void _turnPage(int offset) {
    if (!pageController.hasClients) return;
    // 停在过渡页时, 当前页与[index]不同
    final page = pageController.page!.round() + offset;
    if (page < 0 || page >= galleryLength(length)) return;
    pageController.jumpToPage(page);
  }

  void jumpToPage(int i, [bool updateWidget = false]) {
    i = i.clamp(1, length);
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      _scrolled = false;
      itemScrollController.jumpTo(
          index: (chapters[order]?.start ?? 0) + i - 1);
    } else {
      pageController.jumpToPage(galleryPageOf(i));
    }
    if(index != i){
      index = i;
    }
    if(updateWidget){
      update(["ToolBar"]);
    }
  }

  void jumpByDeviceType(int page){
    Future.microtask(() {
      if(mouseScroll){
        pageController.jumpToPage(page);
      } else {
        pageController.animatedJumpToPage(page);
      }
    });
  }

  void jumpToNextChapter() {
    var eps = data.eps;
    showFloatingButtonValue = 0;
    if (!data.hasEp || order == eps?.length) {
      if(readingMethod != ReadingMethod.topToBottomContinuously){
        if (readingMethod.index < 3) {
          jumpByDeviceType(urls.length);
        } else if (readingMethod == ReadingMethod.twoPage) {
          jumpByDeviceType((urls.length % 2 + urls.length) ~/ 2);
        }
      } else {
        jumpToPage(urls.length);
        index = urls.length;
        update(["ToolBar"]);
      }
      return;
    }
    _openChapter(order + 1);
  }

  void jumpToChapter(int index){
    if (index == order) {
      // 重新加载
      chapters.clear();
    }
    _openChapter(index);
  }

  void _openChapter(int target) {
    order = target;
    urls = [];
    isLoading = true;
    tools = false;
    index = 1;
    _resetView(1);
    clearPhotoViewControllers();
    update();
  }

  void jumpToLastChapter() {
    showFloatingButtonValue = 0;
    if(order == 1 || !data.hasEp){
      if(readingMethod != ReadingMethod.topToBottomContinuously){
        jumpByDeviceType(1);
      } else {
        jumpToPage(1);
        index = 1;
        update(["ToolBar"]);
      }
      return;
    }

    _openChapter(order - 1);
  }

  ///当前章节的长度
  int get length => urls.length;

  /// 是否处于自动翻页状态
  bool runningAutoPageTurning = false;

  /// 是否没有更多内容
  bool get isFinished {
    if (isLoading) return false;
    if (urls.isEmpty) return true;
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      if (!_isAtBottom) return false;
    } else if (!pageController.hasClients ||
        (pageController.page ?? 0).round() < galleryLength(length) - 2) {
      return false;
    }
    if (order >= chapterCount) return true;
    return !autoNextChapter || chapters.errorOf(order + 1) != null;
  }

  /// 自动翻页
  void autoPageTurning() async {
    if (!runningAutoPageTurning) return;
    if (isFinished) {
      runningAutoPageTurning = false;
      update();
      return;
    }
    int sec = int.parse(appdata.settings[33]);
    for (int i = 0; i < sec * 10; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
      if (!runningAutoPageTurning) {
        return;
      }
    }
    jumpToNextPage();
    autoPageTurning();
  }

  void refresh_() {
    _resetView(1);
    clearPhotoViewControllers();
    noScroll = false;
    currentScale = 1.0;
    showFloatingButtonValue = 0;
    isLoading = true;
    index = 1;
    urls = [];
    chapters.clear();
    tools = false;
    showSettings = false;
    update();
  }

  bool isFullScreen = false;

  void fullscreen(){
    const channel = MethodChannel("pica_comic/full_screen");
    channel.invokeMethod("set", !isFullScreen);
    isFullScreen = !isFullScreen;
    focusNode.requestFocus();

    if(isFullScreen){
      StateController.find<WindowFrameController>().hideWindowFrame();
    } else {
      StateController.find<WindowFrameController>().showWindowFrame();
    }
  }

  void handleKeyboard(KeyEvent event) {
    if(event is KeyDownEvent || event is KeyRepeatEvent){
      bool reverse = appdata.settings[9] == "2" || appdata.settings[9] == "6";
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowDown:
        case LogicalKeyboardKey.arrowRight:
          reverse ? jumpToLastPage(): jumpToNextPage();
        case LogicalKeyboardKey.arrowUp:
        case LogicalKeyboardKey.arrowLeft:
          reverse ? jumpToNextPage(): jumpToLastPage();
        case LogicalKeyboardKey.f12:
          fullscreen();
      }
    }
  }

  late final void Function() openEpsView;
}
