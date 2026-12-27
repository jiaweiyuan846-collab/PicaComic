part of pica_reader;

/// 看完最后一章后再往后翻时显示, 用于接着看下一本, 以及整理刚看完的这本.
///
/// 在分页方式中是最后的过渡页, 往回翻与其它页相同. 从上至下(连续)方式见[NextBookSheet]
class NextBookView extends StatefulWidget {
  const NextBookView(this.page, this.logic, {super.key});

  final ComicReadingPage page;

  final ComicReadingPageLogic logic;

  @override
  State<NextBookView> createState() => _NextBookViewState();
}

class _NextBookViewState extends State<NextBookView> {
  ComicReadingPageLogic get logic => widget.logic;

  NextBookFinder get finder => logic.nextBook;

  ReadingData get current => finder.current;

  /// 正在打开的漫画
  NextBook? _opening;

  /// 整理的结果
  String? _message;

  bool _failed = false;

  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    // 页面已经打开, 此时才搜索作者
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted && !logic.hdClosed) finder.start();
    });
  }

  void _show(String message, {bool failed = false}) {
    if (!mounted) {
      showToast(message: message);
      return;
    }
    setState(() {
      _message = message;
      _failed = failed;
    });
  }

  Future<void> _open(NextBook book, {bool offline = false}) async {
    if (_opening != null || logic.hdClosed) return;
    final ep = offline || finder.isOffline ? book.offlineEp : null;
    setState(() => _opening = book);
    final res = await book.load();
    // 加载时已翻回去或退出. 翻回去的动画结束前, 这个页面仍然存在
    if (!mounted || logic.hdClosed) return;
    setState(() => _opening = null);
    if (!logic.isAtNextBook) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    if (res.error) {
      _show("${"打开失败".tl}: ${res.errorMessage}", failed: true);
      final others = finder.downloaded..remove(book);
      if (!book.isDownloaded && others.isNotEmpty) {
        _showBooks(() => others, offline: true);
      }
      return;
    }
    widget.page.openNext(logic, res.data, ep);
  }

  /// [offline]为打开失败后改看已下载的
  Future<void> _showBooks(List<NextBook> Function() books,
      {bool offline = false}) async {
    final book = await showModalBottomSheet<NextBook>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => ConstrainedBox(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: ListenableBuilder(
          listenable: finder,
          builder: (context, _) => ListView(
            shrinkWrap: true,
            padding: EdgeInsets.fromLTRB(
                8, 0, 8, 16 + MediaQuery.paddingOf(context).bottom),
            children: [
              if (offline)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  child: Text("打开失败, 这些已下载的可以直接看".tl,
                      style: const TextStyle(fontSize: 18)),
                ),
              for (final book in books())
                _BookRow(book, onTap: () => Navigator.of(context).pop(book)),
            ],
          ),
        ),
      ),
    );
    if (book != null && mounted) {
      // 弹窗收起后, 阅读器才是当前页面
      _open(book, offline: offline);
    }
  }

  Future<void> _move() async {
    // 页面显示后收藏可能已经改变
    final folders = LocalFavoritesManager()
        .foldersOf(current.favoriteId, current.favoriteType);
    if (folders.isEmpty) {
      _show("这本已不在收藏夹中".tl, failed: true);
      return;
    }
    final res = await showModalBottomSheet<(String, String)>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _MoveFavoriteSheet(folders),
    );
    if (res == null) return;
    final (from, to) = res;
    try {
      LocalFavoritesManager()
          .moveComic(from, to, current.favoriteId, current.favoriteType);
      _show("已移到「@folder」".tlParams({"folder": to}));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "NextBook", "$e\n$s");
      _show("移动失败, 收藏仍在「@folder」".tlParams({"folder": from}), failed: true);
    }
  }

  void _delete() {
    final comic = current;
    showConfirmDialog(
      context,
      "确认删除".tl,
      "将删除《@title》的下载文件, 此操作无法撤销. 阅读记录和收藏会保留"
          .tlParams({"title": comic.title}),
      () async {
        final manager = DownloadManager();
        if (manager.isQueued(comic.downloadId)) {
          _show("${"删除失败".tl}: ${"正在下载".tl}", failed: true);
          return;
        }
        if (_deleting || !mounted) return;
        setState(() => _deleting = true);
        String? error;
        try {
          await manager.delete([comic.downloadId]);
          StateController.findOrNull<DownloadPageLogic>()?.reload();
        } catch (e) {
          error = e.toString();
        }
        _deleting = false;
        if (error != null) {
          _show("${"删除失败".tl}: $error", failed: true);
        } else {
          _show("已删除下载".tl);
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    var theme = Theme.of(context);
    if (widget.page.useDarkBackground && theme.brightness != Brightness.dark) {
      // 阅读器的背景为黑色时, 不能突然变亮
      theme = ThemeData(
        colorScheme: ColorScheme.fromSeed(
            seedColor: theme.colorScheme.primary, brightness: Brightness.dark),
        fontFamily: theme.textTheme.bodyMedium?.fontFamily,
      );
    }
    return Theme(
      data: theme,
      child: Material(
        color: widget.page.useDarkBackground
            ? Colors.black
            : theme.colorScheme.surface,
        child: SafeArea(
          // 桌面端的阅读器已在标题栏下方
          top: !App.isDesktop,
          minimum: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final landscape = constraints.maxWidth > constraints.maxHeight &&
                  constraints.maxWidth >= 600;
              // 窗口很小时才需要滚动, 否则不影响翻页
              final height =
                  max(constraints.maxHeight, landscape ? 340.0 : 440.0);
              return SingleChildScrollView(
                primary: false,
                child: Center(
                  child: ListenableBuilder(
                    listenable: finder,
                    builder: (context, _) {
                      // 没有可以并排显示的内容时居中
                      final wide = landscape && _best != null;
                      return SizedBox(
                        width: min(constraints.maxWidth, wide ? 1040 : 600),
                        height: height,
                        child:
                            wide ? _buildWide(context) : _buildNarrow(context),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  NextBook? get _best => finder.books.firstOrNull;

  /// 列表中没有其它漫画, 之后也不会有
  bool get _onlyBest =>
      finder.books.length < 2 && !finder.canSearchAuthor && !finder.isOffline;

  Widget _buildNarrow(BuildContext context) {
    final best = _best;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(context),
        const SizedBox(height: 16),
        if (best == null)
          Expanded(child: _buildEmpty(context))
        else if (_onlyBest)
...[
          Expanded(child: _BestBook(best, onTap: () => _open(best))),
          const SizedBox(height: 8),
        ] else ...[
          _BestCard(best, onTap: () => _open(best)),
          const SizedBox(height: 8),
          Expanded(child: _buildOthers(context)),
        ],
        _buildTidyUp(context),
        const SizedBox(height: 8),
        _buildPrimaryButton(context),
      ],
    );
  }

  Widget _buildWide(BuildContext context) {
    final best = _best!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 5,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(context),
              const SizedBox(height: 12),
              Expanded(
                child: _BestBook(best, onTap: () => _open(best)),
              ),
              const SizedBox(height: 16),
              _buildPrimaryButton(context),
            ],
          ),
        ),
        const SizedBox(width: 40),
        Expanded(
          flex: 6,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _buildOthers(context),
              ),
              _buildTidyUp(context),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(BuildContext context) {
    final theme = Theme.of(context);
    // 连续方式中列表的末尾已有"已读完", 上滑之前刚看到
    final showFinished =
        logic.readingMethod != ReadingMethod.topToBottomContinuously;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!logic.hasSeenEnd)
          Text(
            "最后一页没有显示出来, 这本还没有记为看完".tl,
            style: TextStyle(fontSize: 13, color: theme.colorScheme.error),
          )
        else if (showFinished)
          Text(
            "已读完".tl,
            style: TextStyle(
                fontSize: 13, color: theme.colorScheme.onSurfaceVariant),
          ),
        Text(
          "接着看".tl,
          style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }

  /// 其它推荐, 放不下时可以查看全部
  Widget _buildOthers(BuildContext context) {
    final others = finder.books.skip(1).toList();
    return LayoutBuilder(
      builder: (context, constraints) {
        final rowHeight = _BookRow.heightOf(context);
        final status = _buildAuthorStatus(context);
        var space = constraints.maxHeight - (status == null ? 0 : 48);
        final fits = others.length * rowHeight <= space;
        if (!fits) space -= 48;
        final count = max(0, space ~/ rowHeight);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final book in others.take(count))
              SizedBox(
                height: rowHeight,
                child: _NoPageTurning(
                  child: _BookRow(book,
                      isOpening: book == _opening, onTap: () => _open(book)),
                ),
              ),
            if (!fits && space >= 0)
              SizedBox(
                height: 48,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _NoPageTurning(
                    child: TextButton(
                      onPressed: () => _showBooks(() => finder.books),
                      child: Text("查看全部@count本".tlParams(
                          {"count": finder.books.length.toString()})),
                    ),
                  ),
                ),
              ),
            if (status != null) Flexible(child: status),
          ],
        );
      },
    );
  }

  /// 搜索作者的进展. 可以搜索时始终占据位置, 结果出现时其它漫画不会移动
  Widget? _buildAuthorStatus(BuildContext context) {
    if (!finder.canSearchAuthor && !finder.isOffline) return null;
    final style = TextStyle(
        fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant);
    final Widget child;
    if (finder.isSearching) {
      child = Row(
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: style.color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text((finder.isOffline ? "正在找下一本" : "正在找同作者的漫画").tl,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
          ),
        ],
      );
    } else if (finder.isOffline) {
      child = _buildRetry(context, "没有网络, 只显示已下载的".tl);
    } else if (finder.authorError != null) {
      child = _buildAuthorError(context);
    } else {
      return const SizedBox(height: 48);
    }
    return Container(
      height: 48,
      padding: const EdgeInsets.only(left: 8),
      alignment: Alignment.centerLeft,
      child: child,
    );
  }

  Widget _buildAuthorError(BuildContext context) =>
      _buildRetry(context, "${"同作者加载失败".tl}: ${finder.authorError}");

  Widget _buildRetry(BuildContext context, String message) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Flexible(
          child: Text(
            message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        _NoPageTurning(
          child: TextButton(
              onPressed: finder.searchAuthor, child: Text("重试".tl)),
        ),
      ],
    );
  }

  Widget _buildEmpty(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(fontSize: 14, color: colors.onSurfaceVariant);
    if (finder.isLoading || finder.isSearching) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(height: 16),
            Text(
                (finder.isSearching ? "本机没有下一本, 正在找同作者的漫画" : "正在找下一本").tl,
                textAlign: TextAlign.center,
                style: style),
          ],
        ),
      );
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.auto_stories_outlined, size: 56, color: colors.outline),
          const SizedBox(height: 16),
          Text("没有找到下一本".tl, style: const TextStyle(fontSize: 18)),
          const SizedBox(height: 6),
          if (finder.localError != null)
            Text("本机的下载和收藏读取失败".tl, textAlign: TextAlign.center, style: style)
          else
            Text(
              (finder.canSearchAuthor && finder.authorError == null
                      ? "同系列、同收藏夹和同作者里都没有其它漫画"
                      : "同系列和同收藏夹里没有其它漫画")
                  .tl,
              textAlign: TextAlign.center,
              style: style,
            ),
          if (finder.authorError != null) _buildAuthorError(context),
        ],
      ),
    );
  }

  /// 顺手整理刚看完的这本
  Widget _buildTidyUp(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    List<String> folders;
    bool downloaded;
    try {
      folders = LocalFavoritesManager()
          .foldersOf(current.favoriteId, current.favoriteType);
      downloaded = DownloadManager().isExists(current.downloadId);
    } catch (e) {
      folders = const [];
      downloaded = false;
    }
    final style = TextButton.styleFrom(
      foregroundColor: colors.onSurfaceVariant,
      minimumSize: const Size(48, 48),
      padding: const EdgeInsets.symmetric(horizontal: 12),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _message!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 13, color: _failed ? colors.error : colors.primary),
            ),
          ),
        if (folders.isNotEmpty || downloaded)
          _NoPageTurning(
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              children: [
                if (folders.isNotEmpty)
                  TextButton.icon(
                    style: style,
                    onPressed: _move,
                    icon: const Icon(Icons.drive_file_move_outline, size: 20),
                    label: Text("移动收藏".tl),
                  ),
                if (downloaded)
                  TextButton.icon(
                    style: style,
                    onPressed: _deleting ? null : _delete,
                    icon: const Icon(Icons.delete_outline, size: 20),
                    label: Text("删除下载".tl),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  /// 位于拇指容易够到的底部
  Widget _buildPrimaryButton(BuildContext context) {
    final best = _best;
    final style = FilledButton.styleFrom(
      minimumSize: const Size.fromHeight(52),
      textStyle: Theme.of(context)
          .textTheme
          .labelLarge
          ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600),
    );
    final Widget button;
    if (best != null) {
      button = FilledButton(
        style: style,
        onPressed: _opening == null ? () => _open(best) : () {},
        child: _opening == null
            ? Text("看下一本".tl)
            : SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    color: Theme.of(context).colorScheme.onPrimary),
              ),
      );
    } else {
      button = FilledButton.tonal(
        style: style,
        // 查找时不能点, 避免点下时换成了另一个按钮
        onPressed: finder.isLoading || finder.isSearching
            ? null
            : () => App.globalBack(),
        child: Text("退出阅读".tl),
      );
    }
    return _NoPageTurning(child: button);
  }
}

/// 从上至下(连续)方式中, 到达末尾后继续上滑, 接着看页随手指从底部盖住最后一页, 下滑则
/// 收回. 列表不动, 因此回到的总是原来的位置
class NextBookSheet extends StatefulWidget {
  NextBookSheet(this.page, this.logic) : super(key: ValueKey(logic.viewId));

  final ComicReadingPage page;

  final ComicReadingPageLogic logic;

  @override
  State<NextBookSheet> createState() => _NextBookSheetState();
}

class _NextBookSheetState extends State<NextBookSheet>
    with SingleTickerProviderStateMixin {
  /// 拉出或收回超过这个比例时, 松手后继续
  static const _threshold = 0.15;

  static const _minFlingVelocity = 300.0;

  ComicReadingPageLogic get logic => widget.logic;

  late final _controller = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 300));

  /// 这次滑动开始时已在末尾. 快速滑到末尾时不应展开, 用户还没有看到最后一页
  bool _startedAtEnd = false;

  bool _pulling = false;

  @override
  void initState() {
    super.initState();
    logic._showNextBook = _show;
    logic._hideNextBook = _hide;
    logic._onNextBookScroll = _onScroll;
  }

  @override
  void dispose() {
    // 重新显示时, 新的已经设置
    if (logic._showNextBook == _show) {
      logic._showNextBook = null;
      logic._hideNextBook = null;
      logic._onNextBookScroll = null;
      logic._nextBookOpen = false;
    }
    _controller.dispose();
    super.dispose();
  }

  void _setOpen(bool value) {
    if (logic._nextBookOpen == value || logic.hdClosed) return;
    logic._nextBookOpen = value;
    logic._cancelNextBookTimer();
    if (value) {
      logic.stopAutoReading();
    } else {
      logic._onPositionsChanged();
    }
    logic.update(["ToolBar"]);
  }

  void _show([Duration duration = const Duration(milliseconds: 300)]) {
    _setOpen(true);
    _controller.animateTo(1, duration: duration, curve: Curves.easeOutCubic);
  }

  void _hide() {
    _setOpen(false);
    _controller.animateBack(0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic);
  }

  void _pull(double offset) =>
      _controller.value += offset / max(1, context.size?.height ?? 1);

  /// 列表的滑动
  void _onScroll(ScrollNotification notification) {
    if (logic._nextBookOpen || logic.currentScale > 1.05) return;
    if (notification is ScrollStartNotification) {
      _startedAtEnd =
          notification.dragDetails != null && logic._canOpenNextBook;
    } else if (notification is OverscrollNotification) {
      if (notification.dragDetails == null ||
          notification.overscroll <= 0 ||
          !_startedAtEnd) {
        return;
      }
      _pulling = true;
      _pull(notification.overscroll);
    } else if (notification is ScrollUpdateNotification) {
      if (_pulling && notification.dragDetails != null) {
        _pull(notification.scrollDelta ?? 0);
      }
    } else if (notification is ScrollEndNotification && _pulling) {
      _pulling = false;
      final velocity = notification.dragDetails?.primaryVelocity ?? 0;
      if (velocity < _minFlingVelocity &&
          (_controller.value > _threshold || velocity < -_minFlingVelocity)) {
        _show();
      } else {
        _hide();
      }
    }
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity > -_minFlingVelocity &&
        (_controller.value < 1 - _threshold || velocity > _minFlingVelocity)) {
      _hide();
    } else {
      _show();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      top: App.isDesktop ? MediaQuery.of(context).padding.top : 0,
      child: AnimatedBuilder(
        animation: _controller,
        child: Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent && event.scrollDelta.dy < 0) {
              _hide();
            }
          },
          child: GestureDetector(
            onVerticalDragUpdate: (details) => _pull(-details.delta.dy),
            onVerticalDragEnd: _onDragEnd,
            onVerticalDragCancel: () {
              if (_controller.value < 1 && logic._nextBookOpen) _show();
            },
            child: NextBookView(widget.page, logic),
          ),
        ),
        builder: (context, child) {
          final value = _controller.value;
          if (value == 0) return const IgnorePointer(child: SizedBox.expand());
          return ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                IgnorePointer(
                  child: ColoredBox(
                      color: Colors.black.withValues(alpha: 0.4 * value)),
                ),
                FractionalTranslation(
                  translation: Offset(0, 1 - value),
                  child: child,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// [child]上的点按不翻页, 也不打开工具栏
class _NoPageTurning extends StatelessWidget {
  const _NoPageTurning({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (event) {
        if (event.buttons != kSecondaryMouseButton) {
          TapController.ignoreNextTap = true;
        }
      },
      child: child,
    );
  }
}

class _BookCover extends StatelessWidget {
  const _BookCover(this.book, {this.radius = 8});

  final NextBook book;

  final double radius;

  Widget _buildPlaceholder(BuildContext context) => Center(
        child: Icon(Icons.auto_stories_outlined,
            color: Theme.of(context).colorScheme.outline),
      );

  Widget? _buildImage(BuildContext context) {
    Widget onError(BuildContext context, Object error, StackTrace? stack) =>
        _buildPlaceholder(context);
    if (book.isDownloaded) {
      return Image.file(
        DownloadManager().getCover(book.id),
        cacheWidth: coverCacheWidth,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
        errorBuilder: onError,
      );
    }
    final item = book.item!;
    if (item.coverPath.isEmpty) return null;
    if (book.inFavorites) return _FavoriteCover(item, onError);
    if (item.type.comicType == ComicType.other) {
      return Image(
        image: StreamImageProvider(
            () => ImageManager()
                .getCustomThumbnail(item.coverPath, book.sourceKey),
            item.target),
        fit: BoxFit.cover,
        errorBuilder: onError,
      );
    }
    return Image(
      image: CachedImageProvider(item.coverPath, headers: {
        if (item.type == FavoriteType.ehentai ||
            item.type == FavoriteType.htManga)
          "User-Agent": webUA,
      }),
      fit: BoxFit.cover,
      errorBuilder: onError,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: AspectRatio(
        aspectRatio: 0.72,
        child: ColoredBox(
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: SizedBox.expand(
            child: _buildImage(context) ?? _buildPlaceholder(context),
          ),
        ),
      ),
    );
  }
}

/// 收藏的封面保存在本机, 离线时也能显示
class _FavoriteCover extends StatefulWidget {
  const _FavoriteCover(this.item, this.errorBuilder);

  final FavoriteItem item;

  final ImageErrorWidgetBuilder errorBuilder;

  @override
  State<_FavoriteCover> createState() => _FavoriteCoverState();
}

class _FavoriteCoverState extends State<_FavoriteCover> {
  late final _file = LocalFavoritesManager().getCover(widget.item);

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _file,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return widget.errorBuilder(context, snapshot.error!, null);
        }
        if (snapshot.data == null) return const SizedBox();
        return Image.file(
          snapshot.data!,
          cacheWidth: coverCacheWidth,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
          errorBuilder: widget.errorBuilder,
        );
      },
    );
  }
}

class _Reason extends StatelessWidget {
  const _Reason(this.reason);

  final NextBookReason reason;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: colors.tertiaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        reason.label.tl,
        style: TextStyle(fontSize: 12, color: colors.onTertiaryContainer),
      ),
    );
  }
}

/// 最推荐的一本, 旁边还有其它推荐时使用
class _BestCard extends StatelessWidget {
  const _BestCard(this.book, {required this.onTap});

  final NextBook book;

  final void Function() onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final height =
        (MediaQuery.sizeOf(context).height * 0.24).clamp(150.0, 230.0);
    return _NoPageTurning(
      child: Material(
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            height: height,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                _BookCover(book),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _Reason(book.reason),
                      const SizedBox(height: 8),
                      Flexible(
                        child: Text(
                          book.title,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 18,
                              height: 1.3,
                              fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        book.progress,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 13, color: colors.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 最推荐的一本, 空间充足时封面尽量大
class _BestBook extends StatelessWidget {
  const _BestBook(this.book, {required this.onTap});

  final NextBook book;

  final void Function() onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        Expanded(
          child: Center(
            child: _NoPageTurning(
              child: Stack(
                children: [
                  _BookCover(book, radius: 12),
                  Positioned.fill(
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: onTap,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          book.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: const TextStyle(
              fontSize: 18, height: 1.3, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _Reason(book.reason),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                book.progress,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _BookRow extends StatelessWidget {
  const _BookRow(this.book, {required this.onTap, this.isOpening = false});

  final NextBook book;

  final void Function() onTap;

  final bool isOpening;

  static double heightOf(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return max(78, scaler.scale(15) * 1.3 * 2 + scaler.scale(12) * 1.4 + 20);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              SizedBox(height: 66, child: _BookCover(book, radius: 6)),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      book.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15, height: 1.3),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      "${book.reason.label.tl} · ${book.progress}",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          color: colors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (isOpening)
                const Padding(
                  padding: EdgeInsets.only(left: 8),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 返回从哪个收藏夹移到哪个收藏夹
class _MoveFavoriteSheet extends StatefulWidget {
  const _MoveFavoriteSheet(this.folders);

  /// 已收藏这本的收藏夹
  final List<String> folders;

  @override
  State<_MoveFavoriteSheet> createState() => _MoveFavoriteSheetState();
}

class _MoveFavoriteSheetState extends State<_MoveFavoriteSheet> {
  late var _from = widget.folders.first;

  @override
  Widget build(BuildContext context) {
    final targets = LocalFavoritesManager().folderNames..remove(_from);
    return ConstrainedBox(
      constraints:
          BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(
              widget.folders.length == 1
                  ? "从「@folder」移到".tlParams({"folder": _from})
                  : "从哪个收藏夹移走".tl,
              style: const TextStyle(fontSize: 18),
            ),
          ),
          if (widget.folders.length > 1) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final folder in widget.folders)
                    ChoiceChip(
                      label: Text(folder),
                      selected: folder == _from,
                      onSelected: (_) => setState(() => _from = folder),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 4),
              child: Text("移到".tl, style: const TextStyle(fontSize: 18)),
            ),
          ],
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.only(
                  bottom: 16 + MediaQuery.paddingOf(context).bottom),
              children: [
                if (targets.isEmpty)
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                    title: Text("没有其它收藏夹".tl),
                  ),
                for (final folder in targets)
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(folder),
                    subtitle: widget.folders.contains(folder)
                        ? Text("已有这本, 只从原来的收藏夹移走".tl)
                        : null,
                    onTap: () => Navigator.of(context).pop((_from, folder)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
