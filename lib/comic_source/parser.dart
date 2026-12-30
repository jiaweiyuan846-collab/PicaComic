part of comic_source;

class ComicSourceParseException implements Exception {
  final String message;

  ComicSourceParseException(this.message);

  @override
  String toString() {
    return message;
  }
}

class ComicSourceParser {
  Future<ComicSource> createAndParse(String js, String fileName) async{
    if(!fileName.endsWith("js")){
      fileName = "$fileName.js";
    }
    var file = File("${App.dataPath}/comic_source/$fileName");
    if(file.existsSync()){
      int i = 0;
      while(file.existsSync()){
        file = File("${App.dataPath}/comic_source/$fileName($i).js");
        i++;
      }
    }
    final epoch = SessionGate.epoch;
    file.replaceWithStringSync(js);
    try{
      return await parse(js, file.path);
    } catch (e) {
      if (SessionGate.canWrite(epoch)) file.deleteSync();
      rethrow;
    }
  }

  Future<ComicSource> parse(String js, String filePath) =>
      _SourceScript().parse(js, filePath);
}

// Every callback captured by a script belongs to exactly one parse, even if
// the caller reuses its ComicSourceParser for multiple scripts.
class _SourceScript {
  String? _key;
  String? _name;
  final instanceId = ComicSource.nextJsInstanceId();

  String? get _writeError {
    if (SessionGate.isSwapping) return SessionGate.restoringMessage;
    return ComicSource.find(_key!)?.jsInstanceId == instanceId
        ? null
        : SourceSession.retry;
  }

  Future<ComicSource> parse(String js, String filePath) async {
    js = js.replaceAll("\r\n", "\n");
    var line1 = js.split('\n')
        .firstWhereOrNull((element) => element.removeAllBlank.isNotEmpty);
    if(line1 == null || !line1.startsWith("class ") || !line1.contains("extends ComicSource")){
      throw ComicSourceParseException("Invalid Content");
    }
    var className = line1.split("class")[1].split("extends ComicSource").first;
    className = className.trim();
    JsEngine().runCode("""
      (function(Network) {
        $js
        this['temp'] = new $className()
        this['temp']._instanceId = $instanceId
      }).call(globalThis, _createScopedNetwork($instanceId))
    """);
    late final String key;
    late final String? version;
    late final String? url;
    late final String? matchBriefIdRegex;
    try {
      _name = JsEngine().runCode("this['temp'].name")
          ?? (throw ComicSourceParseException('name is required'));
      key = JsEngine().runCode("this['temp'].key")
          ?? (throw ComicSourceParseException('key is required'));
      version = JsEngine().runCode("this['temp'].version")
          ?? (throw ComicSourceParseException('version is required'));
      var minAppVersion = JsEngine().runCode("this['temp'].minAppVersion");
      url = JsEngine().runCode("this['temp'].url");
      matchBriefIdRegex =
          JsEngine().runCode("this['temp'].comic.matchBriefIdRegex");
      if(minAppVersion != null){
        if(compareSemVer(minAppVersion, appVersion.split('-').first)){
          throw ComicSourceParseException("minAppVersion $minAppVersion is required");
        }
      }
      for(var source in ComicSource.sources){
        if(source.key == key){
          throw ComicSourceParseException("key($key) already exists");
        }
      }
      _key = key;
      _checkKeyValidation();

      JsEngine().runCode("""
        // Do not return the whole source and its function handles to Dart.
        void (ComicSource.sources.$_key = this['temp']);
      """);
    } finally {
      if (JsEngine.isOpen) {
        JsEngine().runCode("delete globalThis.temp;");
      }
    }

    final account = _loadAccountConfig();
    final explorePageData = _loadExploreData();
    final categoryPageData = _loadCategoryData();
    final categoryComicsData =
    _loadCategoryComicsData();
    final searchData = _loadSearchData();
    final loadComicFunc = _parseLoadComicFunc();
    final loadComicPagesFunc = _parseLoadComicPagesFunc();
    final getImageLoadingConfigFunc = _parseImageLoadingConfigFunc();
    final getThumbnailLoadingConfigFunc = _parseThumbnailLoadingConfigFunc();
    final favoriteData = _loadFavoriteData();
    final commentsLoader = _parseCommentsLoader();
    final sendCommentFunc = _parseSendCommentFunc();

    var source =  ComicSource(
        _name!,
        key,
        account,
        categoryPageData,
        categoryComicsData,
        favoriteData,
        explorePageData,
        searchData,
        [],
        loadComicFunc,
        loadComicPagesFunc,
        getImageLoadingConfigFunc,
        getThumbnailLoadingConfigFunc,
        matchBriefIdRegex,
        filePath,
        url ?? "",
        version ?? "1.0.0",
        commentsLoader,
        sendCommentFunc)
      ..jsInstanceId = instanceId;

    await source.loadData();

    final sourceKey = _key;
    Future.delayed(const Duration(milliseconds: 50), () {
      if (sourceKey == null || !JsEngine.isOpen) return;
      if (!identical(ComicSource.find(sourceKey), source)) return;
      JsEngine().runCode("ComicSource.sources.$sourceKey?.init?.()");
    });

    return source;
  }

  _checkKeyValidation() {
    // 仅允许数字和字母以及下划线
    if (!_key!.contains(RegExp(r"^[a-zA-Z0-9_]+$"))) {
      throw ComicSourceParseException("key $_key is invalid");
    }
  }

  bool _checkExists(String index){
    return JsEngine().runCode("ComicSource.sources.$_key.$index !== null "
        "&& ComicSource.sources.$_key.$index !== undefined");
  }

  dynamic _getValue(String index) {
    return JsEngine().runCode("ComicSource.sources.$_key.$index");
  }

  AccountConfig? _loadAccountConfig() {
    if (!_checkExists("account")) {
      return null;
    }

    Future<Res<bool>> login(account, pwd) async {
      if (_writeError case final error?) return Res.error(error);
      final source = ComicSource.find(_key!);
      if (source == null) return const Res.error('Comic source unavailable');
      final attempt = source.beginLogin();
      try {
        await JsEngine().runCode("""
          ComicSource.sources.$_key.account.login(${jsonEncode(account)},
          ${jsonEncode(pwd)})
        """);
        return await attempt.save(account, pwd);
      } catch (e) {
        if (attempt.isRestored) return attempt.invalidResult;
        log("Login failed (${e.runtimeType})", "Network", LogLevel.error);
        return const Res.error("Login failed");
      }
    }

    void logout() {
      if (_writeError != null) return;
      ComicSource.find(_key!)?.invalidateLogin();
      if (JsEngine.isOpen) {
        JsEngine().runCode("ComicSource.sources.$_key?.account?.logout?.()");
      }
    }

    return AccountConfig(
      login,
      _getValue("account.login.website"),
      _getValue("account.registerWebsite"),
      logout
    );
  }

  List<ExplorePageData> _loadExploreData() {
    if (!_checkExists("explore")) {
      return const [];
    }
    var length = JsEngine().runCode("ComicSource.sources.$_key.explore.length");
    var pages = <ExplorePageData>[];
    for (int i=0; i<length; i++) {
      final String title = _getValue("explore[$i].title");
      final String type = _getValue("explore[$i].type");
      Future<Res<List<ExplorePagePart>>> Function()? loadMultiPart;
      Future<Res<List<BaseComic>>> Function(int page)? loadPage;
      if (type == "singlePageWithMultiPart") {
        loadMultiPart = () async {
          try {
            var res = await JsEngine()
                .runCode("ComicSource.sources.$_key.explore[$i].load()");
            return Res(List.from(res.keys.map((e) => ExplorePagePart(
                e,
                (res[e] as List)
                    .map<CustomComic>((e) => CustomComic.fromJson(e, _key!))
                    .toList(),
                null))
                .toList()));
          } catch (e, s) {
            log("$e\n$s", "Data Analysis", LogLevel.error);
            return Res.error(e.toString());
          }
        };
      } else if (type == "multiPageComicList") {
        loadPage = (int page) async {
          try {
            var res = await JsEngine()
                .runCode("ComicSource.sources.$_key.explore[$i].load(${jsonEncode(page)})");
            return Res(
                List.generate(res["comics"].length,
                        (index) => CustomComic.fromJson(res["comics"][index], _key!)),
                subData: res["maxPage"]);
          } catch (e, s) {
            log("$e\n$s", "Network", LogLevel.error);
            return Res.error(e.toString());
          }
        };
      }
      pages.add(ExplorePageData(
          title,
          switch (type) {
            "singlePageWithMultiPart" =>
              ExplorePageType.singlePageWithMultiPart,
            "multiPageComicList" => ExplorePageType.multiPageComicList,
            _ =>
              throw ComicSourceParseException("Unknown explore page type $type")
          },
          loadPage,
          loadMultiPart));
    }
    return pages;
  }

  CategoryData? _loadCategoryData() {
    var doc = _getValue("category");

    if (doc?["title"] == null) {
      return null;
    }

    final String title = doc["title"];
    final bool? enableRankingPage = doc["enableRankingPage"];

    var categoryParts = <BaseCategoryPart>[];

    for (var c in doc["parts"]) {
      final String name = c["name"];
      final String type = c["type"];
      final List<String> tags = List.from(c["categories"]);
      final String itemType = c["itemType"];
      final List<String>? categoryParams =
          c["categoryParams"] == null ? null : List.from(c["categoryParams"]);
      if (type == "fixed") {
        categoryParts
            .add(FixedCategoryPart(name, tags, itemType, categoryParams));
      } else if (type == "random") {
        categoryParts.add(
            RandomCategoryPart(name, tags, c["randomNumber"] ?? 1, itemType));
      }
    }

    return CategoryData(
        title: title,
        categories: categoryParts,
        enableRankingPage: enableRankingPage ?? false,
        key: title);
  }

  CategoryComicsData? _loadCategoryComicsData() {
    if (!_checkExists("categoryComics")) return null;
    var options = <CategoryComicsOptions>[];
    for (var element in _getValue("categoryComics.optionList")) {
      LinkedHashMap<String, String> map = LinkedHashMap<String, String>();
      for (var option in element["options"]) {
        if (option.isEmpty || !option.contains("-")) {
          continue;
        }
        var split = option.split("-");
        var key = split.removeAt(0);
        var value = split.join("-");
        map[key] = value;
      }
      options.add(
          CategoryComicsOptions(
            map,
            List.from(element["notShowWhen"] ?? []),
            element["showWhen"] == null ? null : List.from(element["showWhen"])
          ));
    }
    RankingData? rankingData;
    if(_checkExists("categoryComics.ranking")){
      var options = <String, String>{};
      for(var option in _getValue("categoryComics.ranking.options")){
        if(option.isEmpty || !option.contains("-")){
          continue;
        }
        var split = option.split("-");
        var key = split.removeAt(0);
        var value = split.join("-");
        options[key] = value;
      }
      rankingData = RankingData(options, (option, page) async{
        try {
          var res = await JsEngine().runCode("""
            ComicSource.sources.$_key.categoryComics.ranking.load(
              ${jsonEncode(option)}, ${jsonEncode(page)})
          """);
          return Res(
              List.generate(res["comics"].length,
                      (index) => CustomComic.fromJson(res["comics"][index], _key!)),
              subData: res["maxPage"]);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res.error(e.toString());
        }
      });
    }
    return CategoryComicsData(options, (category, param, options, page) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.categoryComics.load(
            ${jsonEncode(category)}, 
            ${jsonEncode(param)}, 
            ${jsonEncode(options)}, 
            ${jsonEncode(page)}
          )
        """);
        return Res(
            List.generate(res["comics"].length,
                (index) => CustomComic.fromJson(res["comics"][index], _key!)),
            subData: res["maxPage"]);
      } catch (e, s) {
        log("$e\n$s", "Network", LogLevel.error);
        return Res.error(e.toString());
      }
    }, rankingData: rankingData);
  }

  SearchPageData? _loadSearchData() {
    if (!_checkExists("search")) return null;
    var options = <SearchOptions>[];
    for (var element in _getValue("search.optionList") ?? []) {
      LinkedHashMap<String, String> map = LinkedHashMap<String, String>();
      for (var option in element["options"]) {
        if (option.isEmpty || !option.contains("-")) {
          continue;
        }
        var split = option.split("-");
        var key = split.removeAt(0);
        var value = split.join("-");
        map[key] = value;
      }
      options.add(SearchOptions(map, element["label"]));
    }
    return SearchPageData(options, (keyword, page, searchOption) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.search.load(
            ${jsonEncode(keyword)}, ${jsonEncode(searchOption)}, ${jsonEncode(page)})
        """);
        return Res(
            List.generate(res["comics"].length,
                (index) => CustomComic.fromJson(res["comics"][index], _key!)),
            subData: res["maxPage"]);
      } catch (e, s) {
        log("$e\n$s", "Network", LogLevel.error);
        return Res.error(e.toString());
      }
    });
  }

  LoadComicFunc? _parseLoadComicFunc() {
    return (id) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.loadInfo(${jsonEncode(id)})
        """);
        var tags = <String, List<String>>{};
        (res["tags"] as Map<String, dynamic>?)
            ?.forEach((key, value) => tags[key] = List.from(value ?? const []));
        return Res(ComicInfoData(
            res["title"],
            res["subTitle"],
            res["cover"],
            res["description"],
            tags,
            res["chapters"] == null ? null : Map.from(res["chapters"]),
            ListOrNull.from(res["thumbnails"]),
            // TODO: implement thumbnailLoader
            null,
            res["thumbnailMaxPage"] ?? 1,
            (res["recommend"] as List?)
                ?.map((e) => CustomComic.fromJson(e, _key!))
                .toList(),
            _key!,
            id,
            isFavorite: res["isFavorite"],
            subId: res["subId"],));
      } catch (e, s) {
        log("$e\n$s", "Network", LogLevel.error);
        return Res.error(e.toString());
      }
    };
  }

  LoadComicPagesFunc? _parseLoadComicPagesFunc() {
    return (id, ep) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.loadEp(${jsonEncode(id)}, ${jsonEncode(ep)})
        """);
        return Res(List.from(res["images"]));
      } catch (e, s) {
        log("$e\n$s", "Network", LogLevel.error);
        return Res.error(e.toString());
      }
    };
  }

  Future<Res<T>> _runWithRelogin<T>(
    String sourceKey,
    Future<Res<T>> Function() func, {
    bool requireLogin = false,
    bool mutating = false,
  }) async {
    if (mutating) {
      if (_writeError case final error?) return Res.error(error);
    }
    final source = ComicSource.find(sourceKey);
    if (source == null) {
      return const Res.error("Comic source unavailable");
    }
    if (requireLogin && !source.isLogin) {
      return const Res.error("Not login");
    }
    final account = source.data['account'];
    final epoch = SessionGate.epoch;
    bool unchanged() => SessionGate.sameSession(
          currentSource: ComicSource.find(sourceKey),
          initialSource: source,
          currentAccount: source.data['account'],
          initialAccount: account,
          epoch: epoch,
        );

    Res<T> switchedOrUnavailable() {
      if (SessionGate.isSwapping ||
          SessionGate.epoch != epoch ||
          ComicSource.find(sourceKey) != null) {
        return const Res.error("账号已切换，请重试");
      }
      return const Res.error("Comic source unavailable");
    }

    final res = await func();
    if (res.error && (res.errorMessage?.contains("Login expired") ?? false)) {
      if (!unchanged()) {
        return switchedOrUnavailable();
      }
      final reLoginRes = await source.reLogin();
      if (!unchanged()) {
        return switchedOrUnavailable();
      }
      if (!reLoginRes) {
        return const Res.error("Login expired and re-login failed");
      }
      if (!unchanged()) {
        return switchedOrUnavailable();
      }
      final retried = await func();
      if (mutating && !retried.error && !unchanged()) {
        return switchedOrUnavailable();
      }
      return retried;
    }
    if (mutating && !res.error && !unchanged()) {
      return switchedOrUnavailable();
    }
    return res;
  }

  FavoriteData? _loadFavoriteData() {
    if (!_checkExists("favorites")) return null;

    final bool multiFolder = _getValue("favorites.multiFolder");
    final sourceKey = _key!;

    Future<Res<T>> retryZone<T>(Future<Res<T>> Function() func,
            {bool mutating = false}) =>
        _runWithRelogin(sourceKey, func,
            requireLogin: true, mutating: mutating);

    Future<Res<bool>> addOrDelFavFunc(comicId, folderId, isAdding) async {
      func() async {
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.addOrDelFavorite(
              ${jsonEncode(comicId)}, ${jsonEncode(folderId)}, ${jsonEncode(isAdding)})
          """);
          return const Res(true);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res<bool>.error(e.toString());
        }
      }

      return retryZone(func, mutating: true);
    }

    Future<Res<List<BaseComic>>> loadComic(int page, [String? folder]) async {
      Future<Res<List<BaseComic>>> func() async{
        try {
          var res = await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.loadComics(
              ${jsonEncode(page)}, ${jsonEncode(folder)})
          """);
          return Res(
              List.generate(res["comics"].length,
                      (index) => CustomComic.fromJson(res["comics"][index], _key!)),
              subData: res["maxPage"]);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res.error(e.toString());
        }
      }
      return retryZone(func);
    }

    Future<Res<Map<String, String>>> Function([String? comicId])? loadFolders;

    Future<Res<bool>> Function(String name)? addFolder;

    Future<Res<bool>> Function(String key)? deleteFolder;

    if(multiFolder) {
      loadFolders = ([String? comicId]) async {
        Future<Res<Map<String, String>>> func() async{
          try {
            var res = await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.loadFolders(${jsonEncode(comicId)})
          """);
            List<String>? subData;
            if(res["favorited"] != null){
              subData = List.from(res["favorited"]);
            }
            return Res(Map.from(res["folders"]), subData: subData);
          } catch (e, s) {
            log("$e\n$s", "Network", LogLevel.error);
            return Res.error(e.toString());
          }
        }

        return retryZone(func);
      };
      addFolder = (name) async {
        if (_writeError case final error?) return Res.error(error);
        final source = ComicSource.find(sourceKey);
        final account = source?.data['account'];
        final epoch = SessionGate.epoch;
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.addFolder(${jsonEncode(name)})
          """);
          if (source != null &&
              !SessionGate.sameSession(
                currentSource: ComicSource.find(sourceKey),
                initialSource: source,
                currentAccount: source.data['account'],
                initialAccount: account,
                epoch: epoch,
              )) {
            return const Res.error("账号已切换，请重试");
          }
          return const Res(true);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res.error(e.toString());
        }
      };
      deleteFolder = (key) async {
        if (_writeError case final error?) return Res.error(error);
        final source = ComicSource.find(sourceKey);
        final account = source?.data['account'];
        final epoch = SessionGate.epoch;
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.deleteFolder(${jsonEncode(key)})
          """);
          if (source != null &&
              !SessionGate.sameSession(
                currentSource: ComicSource.find(sourceKey),
                initialSource: source,
                currentAccount: source.data['account'],
                initialAccount: account,
                epoch: epoch,
              )) {
            return const Res.error("账号已切换，请重试");
          }
          return const Res(true);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res.error(e.toString());
        }
      };
    }

    return FavoriteData(
        key: _key!,
        title: _name!,
        multiFolder: multiFolder,
        loadComic: loadComic,
        loadFolders: loadFolders,
        addFolder: addFolder,
        deleteFolder: deleteFolder,
        addOrDelFavorite: addOrDelFavFunc,
    );
  }

  CommentsLoader? _parseCommentsLoader(){
    if(!_checkExists("comic.loadComments")) return null;
    return (id, subId, page, replyTo) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.loadComments(
            ${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(page)}, ${jsonEncode(replyTo)})
        """);
        return Res(
            (res["comments"] as List).map((e) => Comment(
                e["userName"], e["avatar"], e["content"], e["time"], e["replyCount"], e["id"].toString()
            )).toList(),
            subData: res["maxPage"]);
      } catch (e, s) {
        log("$e\n$s", "Network", LogLevel.error);
        return Res.error(e.toString());
      }
    };
  }

  SendCommentFunc? _parseSendCommentFunc(){
    if(!_checkExists("comic.sendComment")) return null;
    final sourceKey = _key!;
    return (id, subId, content, replyTo) {
      Future<Res<bool>> func() async{
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$sourceKey.comic.sendComment(
              ${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(content)}, ${jsonEncode(replyTo)})
          """);
          return const Res(true);
        } catch (e, s) {
          log("$e\n$s", "Network", LogLevel.error);
          return Res.error(e.toString());
        }
      }
      return _runWithRelogin(sourceKey, func, mutating: true);
    };
  }

  GetImageLoadingConfigFunc? _parseImageLoadingConfigFunc(){
    if(!_checkExists("comic.onImageLoad")){
      return null;
    }
    return (imageKey, comicId, ep) {
      return JsEngine().runCode("""
          ComicSource.sources.$_key.comic.onImageLoad(
            ${jsonEncode(imageKey)}, ${jsonEncode(comicId)}, ${jsonEncode(ep)})
        """) as Map<String, dynamic>;
    };
  }

  GetThumbnailLoadingConfigFunc? _parseThumbnailLoadingConfigFunc(){
    if(!_checkExists("comic.onThumbnailLoad")){
      return null;
    }
    return (imageKey) {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.comic.onThumbnailLoad(${jsonEncode(imageKey)})
        """);
      if(res is! Map) {
        Log.error("Network", "function onThumbnailLoad return invalid data");
        throw "function onThumbnailLoad return invalid data";
      }
      return res as Map<String, dynamic>;
    };
  }
}
