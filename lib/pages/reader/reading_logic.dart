part of pica_reader;

extension PageControllerExtension on PageController{
  void animatedJumpToPage(int page){
    if (!hasClients) return;
    if(((this.page ?? 0) - page).abs() > 1){
      jumpToPage(page);
    } else {
      animateToPage(page, duration: const Duration(milliseconds: 300), curve: Curves.ease);
    }
  }

  void jumpByDeviceType(int page) {
    if(StateController.find<ComicReadingPageLogic>().mouseScroll) {
      jumpToPage(page);
    } else {
      animatedJumpToPage(page);
    }
  }
}

/// 章节和其中的页码均从1开始, [length]为该章节的页数
typedef SeenPosition = ({int order, int page, int length, bool isLast});

class ComicReadingPageLogic extends StateController with WidgetsBindingObserver {
  final hd = HdWindow();
  bool hdEnabled = false;
  bool hdClosed = false;
  AppLifecycleListener? hdLifecycle;
  bool hdPaused = false;
  void closeHd() {
    if (hdClosed) return;
    hdClosed = true;
    hdLifecycle?.dispose();
    hd.reset();
  }

  /// 阅读器已退出, 之后才完成的加载不再有任何作用
  void close() {
    runningAutoPageTurning = false;
    autoScrolling = false;
    _justStoppedTimer?.cancel();
    _cancelNextBookTimer();
    nextBook.close();
    closeHd();
    viewId++;
    WidgetsBinding.instance.removeObserver(this);
    OverlayWidget.lockScreen.removeListener(_checkVisibility);
    itemScrollListener.itemPositions.removeListener(_onPositionsChanged);
    chapters.close();
  }

  ModalRoute<dynamic>? _route;

  bool get _canRead {
    final state = WidgetsBinding.instance.lifecycleState;
    return !hdClosed &&
        (_route?.isCurrent ?? true) &&
        OverlayWidget.lockScreen.value == null &&
        (state == null ||
            state == AppLifecycleState.resumed ||
            (state == AppLifecycleState.inactive && appdata.settings[13] != "1"));
  }

  void _checkVisibility() {
    if (!_canRead) return;
    // Images may have finished loading without another position notification.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_canRead) return;
      if (readingMethod == ReadingMethod.topToBottomContinuously) {
        _onPositionsChanged();
      } else {
        _updateSeen();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkVisibility();
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      stopAutoReading();
      _cancelNextBookTimer();
    }
  }

  /// 看完后接着看的漫画, 见[NextBookView]
  late final nextBook = NextBookFinder(data);

  /// 已换成下一本, 这个阅读器即将移除
  bool replaced = false;

  /// 从上一本的接着看页打开
  bool replacing = false;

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
      final local = await data._findLocalImage(ep, page);
      if (local != null) {
        if (await local.length() > 24 * mib) throw const HdError('图片过大');
        bytes = await local.readAsBytes();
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

  /// 控制屏幕上图片的放缩, 停在章节之间时没有可以放缩的图片
  PhotoViewController? get photoViewController {
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      return photoViewControllers[0];
    }
    if (!pageController.hasClients) return null;
    return photoViewControllers[pageController.page?.round()];
  }

  /// 从上至下(连续)阅读方式只有0, 其它阅读方式为[pageController]的页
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
  bool get singlePageForFirstScreen => ReadingMethod.singlePageForFirstScreen;

  var focusNode = FocusNode();

  ComicReadingPageLogic(this.order, this.data, int initialPage, this.updateHistory){
    if(initialPage <= 0){
      initialPage = 1;
    }
    _index = firstImageOf(galleryPageOf(initialPage), initialPage);
    pageController = PageController(initialPage: galleryPageOf(_index));
    order <= 0 ? order = 1 : order;
    WidgetsBinding.instance.addObserver(this);
    OverlayWidget.lockScreen.addListener(_checkVisibility);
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
    preloadNextChapter();
    // 正停在章节之间等待加载
    if (readingMethod != ReadingMethod.topToBottomContinuously) {
      SchedulerBinding.instance.addPostFrameCallback((_) => onPageSettled());
    }
  }

  /// 看到的位置接近已加载内容的末尾时, 提前加载之后的章节. 章节很短时会依次加载
  /// 几章, 加载失败后等待用户重试
  void preloadNextChapter() {
    if (hdClosed || !autoNextChapter || isLoading || urls.isEmpty) return;
    final current = chapters[order];
    if (current == null) return;
    int visible = current.start + index - 1;
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      for (final item in itemScrollListener.itemPositions.value) {
        visible = max(visible, item.index);
      }
    }
    if (chapters.last.end - visible <=
        max(8, int.parse(appdata.settings[28]) + 3)) {
      chapters.extend(chapters.last.order + 1);
    }
  }

  /// 已看过的图片只保留附近的几页
  void _releaseImages() {
    final chapter = chapters[order];
    if (chapter == null) return;
    chapters.releaseImages(chapter.start + index - 1,
        before: 10, after: 30);
  }

  /// 最后真正看到的位置, 历史记录只保存它. [order]和[index]是正在前往的位置, 其中的
  /// 图片可能尚未加载
  SeenPosition? seen;

  /// 返回之前是否未读
  bool markRead(int order) {
    _markedChapters.add(order);
    final (data, ep) = this.data.resolve(order);
    return data.ensureHistory()?.readEpisode.add(ep) ?? false;
  }

  /// 不重新加载, 直接切换到已加载的章节
  void _enterChapter(ReaderChapter chapter, int page) {
    order = chapter.order;
    urls = chapter.urls;
    index = page;
  }

  /// 图片的状态, 从上至下(连续)方式中图片加载完成前其大小不确定. 同一位置的图片可能
  /// 短暂存在两个. 单页方式中只有未显示的图片, 见[ImageStatusReporter]
  final _imageStatus = <int, Map<Object, ComicImageStatus>>{};

  void setImageStatus(
      int view, int index, Object owner, ComicImageStatus? status) {
    if (view != viewId) return;
    final owners = _imageStatus[index] ??= {};
    if (status == null) {
      owners.remove(owner);
      if (owners.isEmpty) _imageStatus.remove(index);
    } else {
      owners[owner] = status;
    }
    _scheduleUpdateSeen();
  }

  bool _hasImageStatus(ReaderChapter chapter, int page, ComicImageStatus status) =>
      _imageStatus[chapter.start + page]?.containsValue(status) ?? false;

  bool _isImageLoaded(ReaderChapter chapter, int page) =>
      _hasImageStatus(chapter, page, ComicImageStatus.loaded);

  /// 屏幕上的图片都已加载或加载失败, 不会再改变大小
  bool get _isLayoutSettled => visibleImages.every((e) =>
      _isImageLoaded(e.$1, e.$2) ||
      _hasImageStatus(e.$1, e.$2, ComicImageStatus.failed));

  /// 从上至下(连续): 屏幕上显示过的图片, 章节对应其中的首尾页码, 从0开始.
  /// 不包含未加载的图片
  final _displayedPages = <int, (int, int)>{};

  /// 已标为已读的章节
  final _markedChapters = <int>{};

  /// 本次经过的章节范围
  late int _firstPassed = order, _lastPassed = order;

  /// 图片已加载并且在屏幕上, [page]从0开始
  bool _isShown(ReaderChapter chapter, int page) =>
      visibleImages.contains((chapter, page)) &&
      (readingMethod.useComicImage
          ? _isImageLoaded(chapter, page)
          : !_imageStatus.containsKey(chapter.start + page));

  /// 分页阅读方式: 下一帧才能确定页面和其中图片的状态. 从上至下(连续)方式见
  /// [_onPositionsChanged]
  void _scheduleUpdateSeen() {
    if (readingMethod == ReadingMethod.topToBottomContinuously) return;
    SchedulerBinding.instance.addPostFrameCallback((_) => _updateSeen());
  }

  /// 前往的图片显示后才更新[seen]和历史记录, 在此之前离开则保留原有记录.
  ///
  /// 经过并且显示过的章节也标为已读, 很短的章节可能没有到达屏幕顶部
  void _updateSeen() {
    if (!_canRead || isLoading || urls.isEmpty) return;
    final chapter = chapters[order];
    if (chapter == null) return;
    _firstPassed = min(_firstPassed, order);
    _lastPassed = max(_lastPassed, order);
    final passed = _displayedPages.keys
        .where((e) =>
            e != order &&
            e >= _firstPassed &&
            e <= _lastPassed &&
            !_markedChapters.contains(e))
        .toList()
      ..sort();
    // 离开时看到的页码, 从1开始
    int pageOf(int target) {
      final (first, last) = _displayedPages[target]!;
      return (target < order ? last : first) + 1;
    }

    final shown = _isShown(chapter, index - 1);
    final SeenPosition position;
    if (shown) {
      final end = (order: order, page: index, length: length, isLast: true);
      position = (
        order: order,
        page: index,
        length: length,
        // 看完后在很长的最后一页中往回滑动, 仍然是看完
        isLast: seen == end ||
            isLastPage &&
                _isShown(chapter, length - 1) &&
                _isEndVisible(chapter)
      );
    } else if (passed.isNotEmpty) {
      final nearest = passed
          .reduce((a, b) => (a - order).abs() < (b - order).abs() ? a : b);
      position = (
        order: nearest,
        page: pageOf(nearest),
        length: chapters[nearest]!.urls.length,
        isLast: nearest < order &&
            pageOf(nearest) == chapters[nearest]!.urls.length
      );
    } else {
      return;
    }
    final isNew = shown && markRead(order);
    if (passed.isEmpty && !isNew && position == seen) return;
    seen = position;
    final current = data.resolve(position.order).$1;
    for (final target in passed) {
      markRead(target);
      final (book, ep) = data.resolve(target);
      final history = book.history;
      if (identical(book, current) || history == null) continue;
      // 合并阅读的每部漫画有各自的历史记录
      history.ep = ep;
      history.page = pageOf(target);
      history.maxPage = chapters[target]!.urls.length;
      final end = (
        order: target,
        page: history.page,
        length: history.maxPage!,
        isLast: target < order && history.page == history.maxPage
      );
      if (book.isLastChapter(ep) && data.isChapterEnd(end)) {
        history.finished = true;
      }
      // 继续阅读时从最后保存的漫画开始, 因此须早于当前漫画
      HistoryManager().saveReadHistory(
          history,
          false,
          DateTime.now().subtract(const Duration(milliseconds: 1)),
          data.comicIds);
    }
    updateHistory();
    // 趁用户在看最后一页时准备好, 翻过去时不必等待
    if (hasSeenEnd && showNextBookPage) {
      SchedulerBinding.instance
          .addPostFrameCallback((_) => nextBook.loadLocal());
    }
  }

  /// 最后一章的最后一页是否显示过
  bool get hasSeenEnd =>
      seen != null && seen!.order >= chapterCount && data.isChapterEnd(seen!);

  /// 最后的过渡页是否为接着看页, 仅用于分页阅读方式
  bool get _endsWithNextBook => showNextBookPage && order >= chapterCount;

  /// 从上至下(连续): 接着看页是否已盖在最后一页上. 列表留在原处, 见[NextBookSheet]
  bool _nextBookOpen = false;

  /// 由[NextBookSheet]设置, 参数为展开的时长
  void Function(Duration duration)? _showNextBook;

  void Function()? _hideNextBook;

  void Function(ScrollNotification notification)? _onNextBookScroll;

  /// 从上至下(连续): 已在漫画末尾, 继续向后时可以展开接着看页. 图片还在加载时等待
  bool get _canOpenNextBook =>
      showNextBookPage &&
      !hdClosed &&
      !isLoading &&
      (autoNextChapter ? chapters.last.order : order) >= chapterCount &&
      readingMethod == ReadingMethod.topToBottomContinuously &&
      _isAtBottom &&
      _isLayoutSettled;

  void _openNextBook([Duration duration = const Duration(milliseconds: 300)]) {
    if (_nextBookOpen || !_canOpenNextBook) return;
    _showNextBook?.call(duration);
  }

  /// 是否停在接着看页
  bool get isAtNextBook {
    if (isLoading || urls.isEmpty) return false;
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      return _nextBookOpen;
    }
    return _endsWithNextBook &&
        pageController.hasClients &&
        pageController.page?.round() == galleryLength(length) - 1;
  }

  Timer? _nextBookTimer;

  void _cancelNextBookTimer() {
    _nextBookTimer?.cancel();
    _nextBookTimer = null;
  }

  /// 自动滚动在漫画末尾停下后, 留出看完这一屏的时间, 再展开接着看页. 期间触摸屏幕,
  /// 滚动, 跳转, 自己展开或旋转屏幕则取消
  void _openNextBookLater() {
    _cancelNextBookTimer();
    if (_nextBookOpen || !_canOpenNextBook) return;
    final seconds =
        scrollController.position.viewportDimension / autoScrollSpeed;
    // 不包含状态栏和安全区的变化
    Size screen() => View.of(App.globalContext!).physicalSize;
    final size = screen();
    _nextBookTimer =
        Timer(Duration(milliseconds: (seconds.clamp(3, 8) * 1000).round()), () {
      if (tools || screen() != size) return;
      _openNextBook(const Duration(milliseconds: 800));
    });
  }

  /// 整部漫画都在屏幕上, 无法滚动
  bool get _showsEverything =>
      (!autoNextChapter || chapters.first.order == 1) &&
      scrollController.position.maxScrollExtent -
              scrollController.position.minScrollExtent <
          1;

  /// 从上至下(连续): 打开时前往的章节和页码, 用户滚动前有效. 之后的内容较短时, 列表
  /// 无法将它滚动到屏幕顶部
  (int, int)? _goal;

  /// 自动滚动等待时确认过的章节和下标, 在屏幕顶部的图片之后. 直到它到达顶部, 用户往回
  /// 滚动或跳转前, 进度都留在这里
  (int, int)? _confirmed;

  /// 确认[_confirmed]之后用户往回滚动的距离
  double _scrolledBack = 0;

  /// 从上至下(连续): 当前章节和页码由屏幕顶部的图片决定
  void _onPositionsChanged() {
    if (!_canRead || isLoading || chapters.isEmpty) return;
    if (readingMethod != ReadingMethod.topToBottomContinuously) return;
    // 图片被接着看页挡住, 此时才加载的不算看过
    if (_nextBookOpen) return;
    final positions = itemScrollListener.itemPositions.value;
    if (positions.isEmpty) return;
    final images = visibleImages;
    for (final (chapter, page) in images) {
      if (!_isImageLoaded(chapter, page)) continue;
      final (first, last) = _displayedPages[chapter.order] ?? (page, page);
      _displayedPages[chapter.order] = (min(first, page), max(last, page));
    }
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
    final goal =
        images.where((e) => (e.$1.order, e.$2 + 1) == _goal).firstOrNull;
    if (goal != null) {
      target = goal;
    } else {
      leaveGoal();
    }
    (int, int)? confirmed;
    final end = autoNextChapter ? chapters.last : chapters[order];
    if (end != null &&
        (!autoNextChapter || end.order == chapters.count) &&
        _isAtBottom &&
        _isLayoutSettled &&
        _isImageLoaded(end, end.urls.length - 1) &&
        (_scrolled ||
            _showsEverything &&
                images.every((e) => _isImageLoaded(e.$1, e.$2)))) {
      // 最后几页较短时, 最后一页不会到达屏幕顶部. 加载中的图片大小不确定
      target = (end, end.urls.length - 1);
    } else if (autoScrolling && _screenStatus != ComicImageStatus.loaded) {
      // 自动滚动停在章末等待之后的内容. 本章的最后一页已完整显示, 但不会到达屏幕顶部
      bool isEnded(ReaderChapter chapter) =>
          positions.any(
              (e) => e.index == chapter.end - 1 && e.itemTrailingEdge <= 1) &&
          images.every((e) => e.$1 != chapter || _isImageLoaded(e.$1, e.$2));
      var last = target;
      ReaderChapter? current = target.$1;
      while (current != null && isEnded(current)) {
        // 下面的短章也已完整显示. 进入它之前先记下上一章的最后一页
        if (current != last.$1 && last.$1.order == order) {
          index = last.$2 + 1;
          _updateSeen();
        }
        last = (current, current.urls.length - 1);
        current = chapters[current.order + 1];
      }
      if (last != target) confirmed = (last.$1.order, last.$2);
      target = last;
    }
    if (_confirmed case (final order, final page)
        when target.$1.order < order ||
            target.$1.order == order && target.$2 < page) {
      // 只是顶部还没有到达它, 或者图片改变了大小
      target = (chapters[order]!, page);
    } else {
      _confirmed = confirmed;
      _scrolledBack = 0;
    }
    final (chapter, page) = target;
    final backwards = chapter.order < order ||
        chapter.order == order && page + 1 < index;
    if (chapter.order != order) {
      _enterChapter(chapter, page + 1);
      update(["ToolBar"]);
    } else if (page + 1 != index) {
      index = page + 1;
      update(["ToolBar"]);
    }
    _updateSeen();
    if (!autoNextChapter) return;
    if (backwards && chapter.start + page - chapters.first.start < 3) {
      chapters.extend(chapters.first.order - 1);
    }
    preloadNextChapter();
  }

  /// 跳转后的位置修正也是滚动, 只有[byUser]时才离开[_goal]
  void onScroll({required bool byUser, double delta = 0}) {
    _scrolled = true;
    if (byUser) _onUserScroll(delta);
  }

  /// 用户用任何方式滚动, [delta]小于0时为往回
  void _onUserScroll(double delta) {
    leaveGoal();
    _cancelNextBookTimer();
    // 手指抬起时可能稍微往回
    _scrolledBack = max(0, _scrolledBack - delta);
    if (_scrolledBack > kTouchSlop) _confirmed = null;
  }

  void leaveGoal() => _goal = null;

  /// 已到末尾, 但仍然尝试继续向后
  void onScrollPastEnd() {
    if (_scrolled) return;
    _scrolled = true;
    _onPositionsChanged();
  }

  /// 从上至下(连续)方式中最后一页可以比屏幕高, 只看到它的上半截不算看完
  bool _isEndVisible(ReaderChapter chapter) =>
      readingMethod != ReadingMethod.topToBottomContinuously ||
      _isAtBottom ||
      itemScrollListener.itemPositions.value.any((e) =>
          e.index == chapter.end - 1 &&
          (e.itemTrailingEdge <= 1 ||
              e.itemTrailingEdge - e.itemLeadingEdge <= 1));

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
  int galleryPageOf(int page) =>
      readingMethod.galleryPageOf(page, singlePageForFirstScreen);

  /// 一页中的第一张图片, 从1开始
  int firstImageOf(int galleryPage, int length) {
    if (!readingMethod.isTwoPage) return galleryPage;
    return singlePageForFirstScreen
        ? (galleryPage * 2 - 2).clamp(1, length)
        : galleryPage * 2 - 1;
  }

  /// 是否看到了当前章节的最后一张图片
  bool get isLastPage =>
      urls.isNotEmpty && galleryPageOf(index) >= galleryPageOf(length);

  /// 屏幕上的图片, 页码从0开始. 停在尚未加载的章节时为空
  List<(ReaderChapter, int)> get visibleImages {
    final current = chapters[order];
    if (isLoading || urls.isEmpty || current == null) return const [];
    if (_nextBookOpen) return const [];
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      final indices = itemScrollListener.itemPositions.value
          .map((e) => e.index)
          .toList()
        ..sort();
      return [
        for (final index in indices)
          if (chapters.pageAt(index) case final item?) item
      ];
    }
    if (!pageController.hasClients) return const [];
    var chapter = current;
    var page = pageController.page?.round() ?? pageController.initialPage;
    if (page <= 0 || page >= galleryLength(length) - 1) {
      // 过渡页上已经是相邻章节的图片
      final next = chapters[page <= 0 ? order - 1 : order + 1];
      if (!autoNextChapter || next == null) return const [];
      chapter = next;
      page = page <= 0 ? galleryLength(next.urls.length) - 2 : 1;
    }
    return [
      for (int i = firstImageOf(page, chapter.urls.length);
          i <= chapter.urls.length && galleryPageOf(i) == page;
          i++)
        (chapter, i - 1)
    ];
  }

  /// 屏幕上已经显示出来的图片, 用于收藏, 保存和分享
  List<(ReaderChapter, int)> get shownImages =>
      visibleImages.where((e) => _isShown(e.$1, e.$2)).toList();

  /// 是否停在章节之间的过渡页
  bool get isBetweenChapters {
    if (readingMethod == ReadingMethod.topToBottomContinuously ||
        !pageController.hasClients) {
      return false;
    }
    final page = pageController.page?.round() ?? 1;
    return page == 0 || page == galleryLength(length) - 1 && !isAtNextBook;
  }

  /// 翻页动画结束, 停在首尾的过渡页时进入相邻的章节
  void onPageSettled() {
    if (hdClosed || isLoading || urls.isEmpty) return;
    if (readingMethod == ReadingMethod.topToBottomContinuously) return;
    if (isAtNextBook) {
      stopAutoReading();
      return;
    }
    if (!autoNextChapter) return;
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
    _dropPhotoViewControllers();
    viewId++;
    _imageStatus.clear();
    pageController = PageController(initialPage: entry);
    _enterChapter(chapter, firstImageOf(entry, chapter.urls.length));
    // 继续往回翻时不必等待
    if (page == 0) chapters.extend(target - 1);
    update();
    final name = data.eps?.values.elementAtOrNull(target - 1);
    if (name != null) showToast(message: name);
  }

  /// 重新显示当前位置, 用于改变影响布局的设置之后
  void restartView() {
    if (isLoading || urls.isEmpty) return;
    index = firstImageOf(galleryPageOf(index), length);
    _resetView(index);
    update();
  }

  void _dropPhotoViewControllers() {
    // 旧页面在下一帧才移除
    final controllers = photoViewControllers.values.toList();
    photoViewControllers = {};
    SchedulerBinding.instance.addPostFrameCallback((_) {
      for (final controller in controllers) {
        controller.dispose();
      }
    });
  }

  void _resetView(int page) {
    viewId++;
    currentScale = 1.0;
    showFloatingButtonValue = 0;
    fABValue = 0;
    _dropPhotoViewControllers();
    _imageStatus.clear();
    _displayedPages.clear();
    _markedChapters.clear();
    _firstPassed = _lastPassed = order;
    _goal = (order, page);
    _confirmed = null;
    _scrolled = false;
    _nextBookOpen = false;
    _cancelNextBookTimer();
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
    // 记录的页码可能超出范围, 加载时也可能改变了阅读方式
    final page = firstImageOf(galleryPageOf(_index.clamp(1, length)), length);
    _resetView(page);
    index = page;
    update();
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
    _scheduleUpdateSeen();
    _releaseImages();
    preloadNextChapter();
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

  void toggleTools() {
    tools = !tools;
    update(["ToolBar"]);
    if (tools) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      StateController.findOrNull<WindowFrameController>()?.resetTheme();
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersive);
      if (appdata.settings[81] == "1") {
        StateController.findOrNull<WindowFrameController>()?.setDarkTheme();
      }
    }
  }

  ///是否显示设置窗口
  bool showSettings = false;

  ///所有的图片链接
  var urls = <String>[];

  void change() {
    isLoading = !isLoading;
    update();
  }

  ReadingMethod get readingMethod => ReadingMethod.current;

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

  /// 从上至下(连续): 点按翻页滚动将近一屏, 上下留出一点重叠
  void _scrollByScreen({required bool next}) {
    if (!scrollController.hasClients) return;
    final distance = scrollController.position.viewportDimension * 0.85;
    _scrollBy(next ? distance : -distance);
  }

  void _scrollBy(double offset) {
    // 音量键和自动翻页可能在章节加载时触发
    if (!scrollController.hasClients) return;
    _onUserScroll(offset);
    if (offset < 0 && _nextBookOpen) {
      _hideNextBook?.call();
      return;
    }
    if (offset > 0 && _isAtBottom) {
      onScrollPastEnd();
      _openNextBook();
      return;
    }
    final position = scrollController.position;
    _jumpToPixels((position.pixels + offset)
        .clamp(position.minScrollExtent, position.maxScrollExtent));
  }

  /// 正在由点按翻页或自动滚动改变位置, 不是用户在滑动, 随后的点按仍然有效
  bool _isJumping = false;

  void _jumpToPixels(double pixels) {
    _isJumping = true;
    scrollController.jumpTo(pixels);
    _isJumping = false;
  }

  void _turnPage(int offset) {
    if (!pageController.hasClients) return;
    // 停在过渡页时, 当前页与[index]不同
    final page = pageController.page!.round() + offset;
    if (page < 0 || page >= galleryLength(length)) return;
    pageController.jumpToPage(page);
  }

  void jumpToPage(int i, [bool updateWidget = false]) {
    i = firstImageOf(galleryPageOf(i.clamp(1, length)), length);
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      if (_nextBookOpen) _hideNextBook?.call();
      // 最后一页可能无法到达屏幕顶部
      _scrolled = i == length;
      leaveGoal();
      _confirmed = null;
      _cancelNextBookTimer();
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
      if (!pageController.hasClients) return;
      if(mouseScroll){
        pageController.jumpToPage(page);
      } else {
        pageController.animatedJumpToPage(page);
      }
    });
  }

  void jumpToNextChapter() {
    showFloatingButtonValue = 0;
    if (order >= chapterCount) {
      if(readingMethod != ReadingMethod.topToBottomContinuously){
        jumpByDeviceType(galleryPageOf(length));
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

  /// 历史记录在图片显示后才改变, 见[_updateSeen]
  void _openChapter(int target) {
    order = target;
    urls = [];
    isLoading = true;
    tools = false;
    index = 1;
    _resetView(1);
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

  Timer? _autoTurnTimer;
  bool _runningAutoPageTurning = false;

  /// 是否处于自动翻页状态
  bool get runningAutoPageTurning => _runningAutoPageTurning;

  set runningAutoPageTurning(bool value) {
    if (_runningAutoPageTurning != value) {
      _runningAutoPageTurning = value;
      updateKeepScreenOn();
    }
    if (value) {
      autoScrolling = false;
    } else {
      _autoTurnTimer?.cancel();
      _autoTurnTimer = null;
    }
  }

  /// 是否处于自动滚动状态, 等待加载和按住屏幕时也是. 仅用于从上至下(连续)方式, 见
  /// [AutoScrollBar]
  bool get autoScrolling => _autoScrolling;

  bool _autoScrolling = false;

  set autoScrolling(bool value) {
    if (_autoScrolling == value) return;
    _autoScrolling = value;
    updateKeepScreenOn();
    if (!value) _releaseDisplay();
  }

  /// 不为null时, Windows不会息屏
  Timer? _displayTimer;

  /// 自动滚动每次前进时调用. 等图, 打开弹窗或被其它页面遮挡后不再前进, 10秒后允许息屏
  void _keepDisplayOn() {
    if (_displayTimer == null) setWindowsDisplayRequired(true);
    _displayTimer?.cancel();
    _displayTimer = Timer(const Duration(seconds: 10), _releaseDisplay);
  }

  void _releaseDisplay() {
    if (_displayTimer == null) return;
    _displayTimer!.cancel();
    _displayTimer = null;
    setWindowsDisplayRequired(false);
  }

  /// 手机上自动翻页和自动滚动时没有触摸, 不论设置如何都不能息屏. Windows只在自动滚动时
  /// 保持常亮, 见[_keepDisplayOn], macOS和Linux没有处理
  bool get keepScreenOn =>
      appdata.settings[14] == "1" || runningAutoPageTurning || autoScrolling;

  void updateKeepScreenOn() =>
      keepScreenOn ? setKeepScreenOn() : cancelKeepScreenOn();

  /// 自动滚动时手指按住屏幕的时间
  Duration _heldTime = Duration.zero;

  /// 自动滚动的小条是否已收起, 由[AutoScrollBar]更新
  bool _barCollapsed = false;

  /// 小条多久没有操作, 归零后展开
  Duration _barIdleTime = Duration.zero;

  void toggleAutoScroll() {
    if (autoScrolling) {
      stopAutoReading();
      return;
    }
    runningAutoPageTurning = false;
    autoScrolling = true;
    _barCollapsed = false;
    _barIdleTime = Duration.zero;
    if (tools) toggleTools();
    update();
  }

  /// 自动滚动刚停下, 换章按钮稍后才出现在停止按钮的位置, 以免连点停止时换章
  bool get _justStopped => _justStoppedTimer?.isActive ?? false;

  Timer? _justStoppedTimer;

  /// 停止自动翻页和自动滚动
  void stopAutoReading() {
    if (!runningAutoPageTurning && !autoScrolling) return;
    if (autoScrolling) {
      _justStoppedTimer?.cancel();
      _justStoppedTimer = Timer(const Duration(seconds: 1), update);
    }
    runningAutoPageTurning = false;
    autoScrolling = false;
    update();
  }

  /// 是否没有更多内容
  bool get isFinished {
    if (isLoading) return false;
    if (urls.isEmpty) return true;
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      if (!_isAtBottom) return false;
      if (autoNextChapter) {
        if (!_isLayoutSettled) return false;
        return chapters.last.order >= chapterCount ||
            chapters.errorOf(chapters.last.order + 1) != null;
      }
    } else if (!pageController.hasClients ||
        (pageController.page ?? 0).round() < galleryLength(length) - 2) {
      return false;
    }
    if (order >= chapterCount) return true;
    return !autoNextChapter || chapters.errorOf(order + 1) != null;
  }

  /// 自动翻页
  void autoPageTurning() {
    _autoTurnTimer?.cancel();
    _autoTurnTimer = null;
    if (!runningAutoPageTurning || hdClosed) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      runningAutoPageTurning = false;
      update();
      return;
    }
    if (isFinished &&
        (isAtNextBook || !showNextBookPage || order < chapterCount)) {
      runningAutoPageTurning = false;
      update();
      return;
    }
    int sec = int.parse(appdata.settings[33]);
    _autoTurnTimer = Timer(Duration(seconds: sec), () {
      _autoTurnTimer = null;
      if (!runningAutoPageTurning || hdClosed) return;
      if (_canRead) jumpToNextPage();
      autoPageTurning();
    });
  }

  void refresh_() {
    _resetView(1);
    noScroll = false;
    isLoading = true;
    urls = [];
    index = 1;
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
