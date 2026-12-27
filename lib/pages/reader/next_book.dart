part of pica_reader;

/// 是否在看完后显示[NextBookView]
bool get showNextBookPage => appdata.settings[92] == "1";

enum NextBookReason {
  series("同系列"),
  folder("同收藏夹"),
  author("同作者");

  const NextBookReason(this.label);

  final String label;
}

/// 可以接着看的一本, 来自已下载的漫画, 本地收藏或搜索作者的结果
class NextBook {
  NextBook.downloaded(DownloadedItem comic)
      : id = comic.id,
        title = comic.name,
        author = _authorOf(comic.type.toComicType(), comic.name, comic.subTitle),
        sourceKey = comic is CustomDownloadedItem
            ? comic.sourceKey
            : comic.type.toComicType().name,
        isDownloaded = true,
        inFavorites = false,
        item = null,
        download = comic;

  NextBook.favorite(FavoriteItem this.item, {this.inFavorites = true})
      : id = item.toDownloadId(),
        title = item.name,
        author = _authorOf(item.type.comicType, item.name, item.author),
        sourceKey = item.type.comicType == ComicType.other
            ? item.type.comicSource.key
            : item.type.comicType.name,
        isDownloaded = false,
        download = null;

  /// 正在阅读的漫画, 可能既没有下载也没有收藏
  NextBook._current(ReadingData data, this.author)
      : id = data.downloadId,
        title = data.title,
        sourceKey = data.sourceKey,
        isDownloaded = false,
        inFavorites = false,
        item = null,
        download = null;

  /// 与下载的漫画的id相同, 用于区分漫画
  final String id;

  final String title;

  /// 作者未知时为空
  final String author;

  final String sourceKey;

  final bool isDownloaded;

  final bool inFavorites;

  final FavoriteItem? item;

  final DownloadedItem? download;

  NextBookReason reason = NextBookReason.series;

  /// 副标题不是作者的漫画源只能从标题中的"[作者]"得知作者
  static String _authorOf(ComicType type, String title, String subTitle) {
    var author = switch (type) {
      ComicType.ehentai || ComicType.nhentai || ComicType.htManga => "",
      _ => subTitle.trim(),
    };
    if (const {"unknown", "未知"}.contains(author.toLowerCase())) author = "";
    if (author.isEmpty) author = SeriesTitle.parse(title).author;
    // "社团 (作者)"
    return RegExp(r"\(([^()]+)\)$").firstMatch(author)?[1]?.trim() ?? author;
  }

  /// 阅读记录, 以及是否看完过
  (History?, bool) get _record {
    final item = this.item;
    final data = download?.readingData;
    // Hitomi的收藏保存的是链接, 历史记录保存的是编号
    final target = item == null
        ? data!.id
        : item.type == FavoriteType.hitomi
            ? id.replaceFirst("hitomi", "")
            : item.target;
    final chapters = data != null
        ? data.chapterCount
        : switch (item!.type.comicType) {
            ComicType.ehentai ||
            ComicType.hitomi ||
            ComicType.htManga ||
            ComicType.nhentai =>
              0,
            // 收藏没有保存章节数
            _ => null,
          };
    final history = HistoryManager()
        .findSync(target, item?.type.historyType ?? data!.historyType);
    return (history, history?.isFinished(chapters) ?? false);
  }

  /// 有网络时从哪一章打开
  int get _startEp => download!.readingData.start.$1;

  /// 不联网就能从[_startEp]打开. 只有缺少章节时才需要查阅读记录
  bool get isLocal {
    final download = this.download;
    if (download == null) return false;
    final data = download.readingData;
    if (!data.hasEp) return true;
    final eps = download.downloadedEps.toSet();
    final all = Iterable<int>.generate(data.chapterCount!);
    return eps.length >= all.length && eps.containsAll(all) ||
        eps.contains(_startEp - 1);
  }

  /// 没有网络也能打开
  bool get opensOffline => isLocal || offlineEp != null;

  /// 没有网络时从哪一章打开, 从没看过的可以从第一个已下载的章节开始. 上次停在没有下载
  /// 的章节时为null, 从别处打开会改掉进度
  int? get offlineEp {
    if (isLocal) return _startEp;
    final eps = download?.downloadedEps ?? const [];
    final history = _record.$1;
    if (eps.isEmpty ||
        history != null &&
            (history.ep > 0 || history.readEpisode.isNotEmpty)) {
      return null;
    }
    return eps.reduce(min) + 1;
  }

  /// 能否用来确认网络. 没有登录哔咔或漫画源已被移除时, 不发出请求就会失败
  bool get _canProbe =>
      !isLocal &&
      (sourceKey == ComicType.picacg.name
          ? PicacgNetwork().token.isNotEmpty
          : download is! CustomDownloadedItem ||
              ComicSource.find(sourceKey) != null);

  /// 从服务器加载打开时需要的内容
  Future<bool> _probe() async {
    try {
      final data = download?.readingData;
      final res =
          data == null ? await load() : await data.loadEpNetwork(_startEp);
      return !res.error;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "NextBook", "$e\n$s");
      return false;
    }
  }

  bool get isRead => _record.$2;

  String get progress {
    final (history, isRead) = _record;
    if (history == null || history.readEpisode.isEmpty) return "还没看过".tl;
    if (isRead) return "看过".tl;
    if (history.ep <= 1) {
      // 停在第一页时保存的是0
      return "看到第@page页".tlParams({"page": "${max(1, history.page)}"});
    }
    return "看到第@ep话 第@page页".tlParams({
      "ep": history.ep.toString(),
      "page": history.page.toString(),
    });
  }

  /// 打开时才读取章节, 不写阅读记录: 图片显示后由阅读器写入
  Future<Res<ReadingData>> load() async {
    try {
      if (await DownloadManager().getComicOrNull(id) case final comic?) {
        return Res(comic.readingData);
      }
      final item = this.item;
      if (item == null) return Res.error("漫画已被删除".tl);
      Res<ReadingData> convert<T>(
              Res<T> res, ReadingData Function(T data) builder) =>
          res.error ? Res.error(res.errorMessage!) : Res(builder(res.data));
      final target = item.target;
      return switch (item.type.comicType) {
        ComicType.picacg => convert(
            await PicacgNetwork().getEps(target),
            (eps) => PicacgReadingData(item.name, target, eps)
              ..historyModel = _FavoriteHistory(item)),
        ComicType.ehentai => convert(await EhNetwork().getGalleryInfo(target),
            (data) => EhReadingData(data)..historyModel = data),
        ComicType.jm => convert(
            await JmNetwork().getComicInfo(target),
            (data) => JmReadingData(data.name, data.id,
                data.series.values.toList(), data.epNames)
              ..historyModel = data),
        ComicType.hitomi => convert(
            await HiNetwork().getComicInfo(target),
            (data) =>
                HitomiReadingData(data.title, data.target, data.files, target)
                  ..historyModel = data),
        ComicType.htManga => convert(
            await HtmangaNetwork().getComicInfo(target),
            (data) => HtReadingData(item.name, data.id)..historyModel = data),
        ComicType.nhentai => convert(
            await NhentaiNetwork().getComicInfo(target),
            (data) =>
                NhentaiReadingData(data.title, data.id)..historyModel = data),
        _ => convert(
            await item.type.comicSource.loadComicInfo!(target),
            (data) => CustomReadingData(data.target, data.title,
                item.type.comicSource, data.chapters)
              ..historyModel = data),
      };
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "NextBook", "$e\n$s");
      return Res.error(e.toString());
    }
  }
}

class _FavoriteHistory with HistoryMixin {
  _FavoriteHistory(this.item);

  final FavoriteItem item;

  @override
  String get title => item.name;

  @override
  String? get subTitle => item.author;

  @override
  String get cover => item.coverPath;

  @override
  String get target => item.target;

  @override
  HistoryType get historyType => item.type.historyType;
}

/// 查找接着看的漫画: 先是本机已有的同系列, 同收藏夹和同作者, 再搜索作者.
///
/// 后找到的只加在[books]末尾, 已经显示的不会移动.
///
/// 最推荐的一本需要联网时先确认能连上, 连不上则只推荐本机能打开的
class NextBookFinder extends ChangeNotifier {
  NextBookFinder(this.data);

  static const _maxInFolder = 30;

  static const _maxByAuthor = 20;

  final ReadingData data;

  /// 最推荐的在最前
  final books = <NextBook>[];

  /// 正在读取本机的记录
  bool isLoading = true;

  bool isSearching = false;

  String? localError;

  String? authorError;

  /// 当前漫画的作者, 未知时为空
  String author = "";

  final _known = <String>{};

  /// 没有网络也能打开的, 见[NextBook.opensOffline]
  Map<NextBook, NextBookReason> _downloaded = const {};

  /// 因为没有网络而没有显示的
  Map<NextBook, NextBookReason> _hidden = const {};

  bool isOffline = false;

  /// 已下载的推荐, 打开失败时改看这些
  List<NextBook> get downloaded =>
      {...books, ..._downloaded.keys}.where((e) => e.opensOffline).toList();

  bool _closed = false;

  /// 刚看完的一本, 合并阅读时为其中的最后一本
  ReadingData get current => data.resolve(data.eps?.length ?? 1).$1;

  ComicSource? get _source =>
      ComicSource.find(current.sourceKey) ??
      ComicSource.find(current.sourceKey.toLowerCase());

  /// Hitomi没有返回列表的搜索接口
  bool get canSearchAuthor =>
      author.isNotEmpty && _source?.searchPageData?.loadPage != null;

  void close() {
    _closed = true;
    _connecting?.call(false);
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  Future<void>? _local;

  /// 最后一页显示后就可以调用, 只读取本机的数据. 需要确认网络时会加载最推荐的一本
  Future<void> loadLocal() => _local ??= () async {
        try {
          await _loadLocal();
        } catch (e, s) {
          LogManager.addLog(LogLevel.error, "NextBook", "$e\n$s");
          localError = e.toString();
        }
        isLoading = false;
        _notify();
      }();

  bool _started = false;

  /// 接着看页打开后调用
  Future<void> start() async {
    if (_started) return;
    _started = true;
    await loadLocal();
    if (!_closed && !isOffline) await searchAuthor();
  }

  void _addAll(Map<NextBook, NextBookReason> found) {
    found.forEach((book, reason) {
      if (_known.add(book.id)) books.add(book..reason = reason);
    });
  }

  /// 结束[_canConnect]的等待
  void Function(bool)? _connecting;

  /// 确认网络时用过的漫画源. 其中一个连不上时, 重试换另一个
  final _probed = <String>{};

  NextBook? _nextProbe(Iterable<NextBook> books) {
    final usable = books.where((e) => e._canProbe).toList();
    var book =
        usable.where((e) => !_probed.contains(e.sourceKey)).firstOrNull;
    if (book == null) {
      _probed.clear();
      book = usable.firstOrNull;
    }
    if (book != null) _probed.add(book.sourceKey);
    return book;
  }

  /// 能否连上网, 无法确认时视为可以. 服务器回应了但打不开, 例如漫画已下架时, 仍然是有网络
  Future<bool> _canConnect(Iterable<NextBook> books) async {
    final book = _nextProbe(books);
    if (book == null) return true;
    final responses = AppHttpAdapter.responses;
    final completer = Completer<bool>();
    final timer =
        Timer(const Duration(seconds: 5), () => _connecting?.call(false));
    _connecting = (loaded) {
      if (completer.isCompleted) return;
      timer.cancel();
      completer.complete(loaded || AppHttpAdapter.responses != responses);
    };
    runZoned(book._probe, zoneValues: {CachedNetwork.skipCache: true})
        .then(_connecting!);
    return completer.future;
  }

  Future<void> _loadLocal() async {
    final data = this.data;
    final current = this.current;
    _known.addAll(data is SeriesReadingData
        ? data.chapters.map((e) => e.data.downloadId)
        : [data.downloadId]);
    var subTitle = current.history?.subtitle ?? "";
    if (subTitle.trim().isEmpty) {
      subTitle = current.historyModel?.subTitle ?? "";
    }
    author = NextBook._authorOf(current.favoriteType.comicType, current.title, subTitle);

    final pool = <String, NextBook>{
      for (final comic in await DownloadManager().loadAll())
        comic.id: NextBook.downloaded(comic)
    };
    final favorites = LocalFavoritesManager();
    final folders = <List<NextBook>>[];
    final watch = Stopwatch()..start();
    for (final name in favorites.folderNames) {
      final comics = <NextBook>[];
      for (final item in favorites.getAllComics(name)) {
        // 漫画源已被移除
        if (!item.available) continue;
        final book = NextBook.favorite(item);
        comics.add(pool.putIfAbsent(book.id, () => book));
        if (watch.elapsedMilliseconds > 6) {
          await Future.delayed(Duration.zero);
          watch.reset();
        }
      }
      final at = comics.indexWhere((e) => e.id == current.downloadId);
      if (at != -1) folders.add([...comics.skip(at + 1), ...comics.take(at)]);
    }
    if (_closed) return;

    final all = _recommend(pool, folders, current);
    if (all.isNotEmpty && !all.keys.first.isLocal) {
      // 重新查找, 排在后面的可能因为数量限制不在其中
      _downloaded = _recommend({
        for (final book in pool.values)
          if (book.opensOffline) book.id: book
      }, [
        for (final folder in folders)
          folder.where((e) => e.opensOffline).toList()
      ], current);
      _downloaded.forEach((book, reason) => book.reason = reason);
      final offline = _downloaded.isNotEmpty && !await _canConnect(all.keys);
      if (_closed) return;
      if (offline) {
        isOffline = true;
        _hidden = {
          for (final MapEntry(key: book, value: reason) in all.entries)
            if (!book.opensOffline) book: reason
        };
        _addAll(_downloaded);
        return;
      }
    }
    _addAll(all);
  }

  /// 按推荐的顺序
  Map<NextBook, NextBookReason> _recommend(Map<String, NextBook> pool,
      List<List<NextBook>> folders, ReadingData current) {
    final found = <NextBook, NextBookReason>{};
    void add(Iterable<NextBook> books, NextBookReason reason) {
      for (final book in books) {
        if (!_known.contains(book.id)) found.putIfAbsent(book, () => reason);
      }
    }

    Iterable<NextBook> remaining(Iterable<NextBook> books) => books
        .where((e) => !_known.contains(e.id) && !found.containsKey(e));

    add(_findSeries(pool, current), NextBookReason.series);
    for (final folder in folders) {
      add(_unreadFirst(remaining(folder), _maxInFolder), NextBookReason.folder);
    }
    if (author.isNotEmpty) {
      final name = normalize(author);
      add(
          _unreadFirst(
              remaining(pool.values.where((e) => normalize(e.author) == name)),
              _maxByAuthor),
          NextBookReason.author);
    }
    return found;
  }

  List<NextBook> _unreadFirst(Iterable<NextBook> candidates, int limit) {
    final unread = <NextBook>[], read = <NextBook>[];
    for (final book in candidates) {
      if (unread.length >= limit) break;
      if (!book.isRead) {
        unread.add(book);
      } else if (read.length < limit) {
        read.add(book);
      }
    }
    return [...unread, ...read.take(limit - unread.length)];
  }

  /// 与已下载页面识别系列的规则相同. 先是之后的各卷, 再是之前没看过的
  Iterable<NextBook> _findSeries(
      Map<String, NextBook> pool, ReadingData current) {
    final id = current.downloadId;
    final names = DownloadManager().seriesNames;
    final name = names[id];
    if (name == "") return const [];
    final parsed = SeriesTitle.parse(current.title);
    // 先粗略筛选, 不必解析每本漫画的标题
    final cores = {
      parsed.core,
      if (name != null)
        for (final book in pool.values)
          if (names[book.id] == name) SeriesTitle.parse(book.title).core
    };
    final related = pool.values.where((e) {
      if (e.id == id || name != null && names[e.id] == name) return true;
      final title = normalize(e.title);
      return cores.any(title.contains);
    }).toList();
    if (!pool.containsKey(id)) related.add(NextBook._current(current, author));
    final series = groupSeries(
      related,
      title: (e) => e.title,
      source: (e) => e.sourceKey.toLowerCase(),
      author: (e) =>
          const {"picacg", "jm"}.contains(e.sourceKey) ? e.author : "",
      override: (e) => names[e.id],
    ).firstWhere((e) => e.items.any((book) => book.id == id)).items;
    final at = series.indexWhere((e) => e.id == id);
    return [
      // 同一卷的其它版本不是下一本
      ...series.skip(at + 1).where((e) =>
          name != null || SeriesTitle.parse(e.title).compareTo(parsed) != 0),
      ...series.take(at).where((e) =>
          !e.isRead &&
          (name != null || SeriesTitle.parse(e.title).compareTo(parsed) != 0)),
    ];
  }

  /// 失败后可以再次调用. 之前没有网络时, 连上后先在末尾加上没有显示的
  Future<void> searchAuthor() async {
    if (isSearching || !canSearchAuthor && !isOffline) return;
    isSearching = true;
    authorError = null;
    _notify();
    try {
      if (isOffline) {
        if (!await _canConnect([..._hidden.keys, ...books]) || _closed) return;
        isOffline = false;
        _addAll(_hidden);
        _hidden = const {};
        _notify();
        if (!canSearchAuthor) return;
      }
      final comics =
          await _search(author).timeout(const Duration(seconds: 20));
      if (_closed) return;
      final name = normalize(author);
      final found = <NextBook>[
        for (final comic in comics)
          // 关键词搜索的结果可能与作者无关
          if (isBlocked(comic) == null &&
              [comic.subTitle, comic.title, ...comic.tags]
                  .any((e) => normalize(e).contains(name)))
            NextBook.favorite(FavoriteItem.fromBaseComic(comic),
                inFavorites: false)
      ];
      final parsed = SeriesTitle.parse(current.title);
      final titles = {for (final e in found) e: SeriesTitle.parse(e.title)};
      final following = found
          .where((e) =>
              titles[e]!.core == parsed.core &&
              titles[e]!.compareTo(parsed) > 0)
          .toList()
        ..sort((a, b) => titles[a]!.compareTo(titles[b]!));
      final known = {..._known};
      final candidates = {...following, ...found}.where((e) => known.add(e.id));
      _addAll({
        for (final book in _unreadFirst(candidates, _maxByAuthor))
          book: NextBookReason.author
      });
    } on TimeoutException {
      authorError = "超时".tl;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "NextBook", "$e\n$s");
      authorError = e.toString();
    } finally {
      isSearching = false;
      _notify();
    }
  }

  Future<List<BaseComic>> _search(String keyword) async {
    final search = _source!.searchPageData!;
    // 各图源开始搜索时会记下关键词, 这不是用户的搜索
    final searched = List.of(appdata.searchHistory);
    final Future<Res<List<BaseComic>>> request;
    if (current is EhReadingData) {
      // 图源的[loadPage]会清除正在浏览的搜索页的状态
      request = EhNetwork().search(keyword).then((res) => res.error
          ? Res.error(res.errorMessage!)
          : Res(List<BaseComic>.of(res.data.galleries)));
    } else if (current is PicacgReadingData) {
      request = PicacgNetwork().search(
          keyword, search.searchOptions!.first.defaultValue, 1);
    } else {
      request = search.loadPage!(keyword, 1,
          [...?search.searchOptions?.map((e) => e.defaultValue)]);
    }
    if (!listEquals(searched, appdata.searchHistory)) {
      appdata.searchHistory = searched;
      unawaited(appdata.writeHistory());
    }
    final res = await request;
    if (res.error) throw res.errorMessage!;
    return res.data;
  }
}
