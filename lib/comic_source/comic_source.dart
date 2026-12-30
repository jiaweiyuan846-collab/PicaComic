library comic_source;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/update.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import '../base.dart';
import '../foundation/js_engine.dart';
import '../foundation/session_gate.dart';
import '../network/base_comic.dart';
import '../network/res.dart';
import 'built_in/ehentai.dart';
import 'built_in/hitomi.dart';
import 'built_in/ht_manga.dart';
import 'built_in/jm.dart';
import 'built_in/nhentai.dart';
import 'built_in/picacg.dart';

export '../foundation/session_gate.dart' show SessionGate;

part 'category.dart';

part 'favorites.dart';

part 'parser.dart';

/// build comic list, [Res.subData] should be maxPage or null if there is no limit.
typedef ComicListBuilder = Future<Res<List<BaseComic>>> Function(int page);

typedef LoginFunction = Future<Res<bool>> Function(String, String);

typedef LoadComicFunc = Future<Res<ComicInfoData>> Function(String id);

typedef LoadComicPagesFunc = Future<Res<List<String>>> Function(
    String id, String? ep);

typedef CommentsLoader = Future<Res<List<Comment>>> Function(
    String id, String? subId, int page, String? replyTo);

typedef SendCommentFunc = Future<Res<bool>> Function(
    String id, String? subId, String content, String? replyTo);

typedef GetImageLoadingConfigFunc = Map<String, dynamic> Function(
    String imageKey, String comicId, String epId)?;
typedef GetThumbnailLoadingConfigFunc = Map<String, dynamic> Function(
    String imageKey)?;

/// Snapshot the session that produced a page, form or menu. Never resolve a
/// stale callback by key alone: built-ins reuse objects and scripts reuse keys.
class SourceSession {
  SourceSession([String? key])
      : this._(key, key == null ? null : ComicSource.find(key));

  SourceSession.of(ComicSource source) : this._(source.key, source);

  SourceSession._(this._sourceKey, this.source)
      : _account = source?._data['account'],
        _ehProfile = source?.key == 'ehentai' ? source?._data : null,
        epoch = SessionGate.restored.value;

  // EH publishes the same 'ok' marker for every sign-in. The profile is
  // replaced on login/logout even when the marker is identical.
  final Object? _ehProfile;

  static const retry = '数据刚恢复，请重试';
  final int epoch;
  final String? _sourceKey;
  final ComicSource? source;
  final Object? _account;

  bool get isCurrent =>
      !SessionGate.isSwapping &&
      SessionGate.epoch == epoch &&
      (_sourceKey == null || identical(ComicSource.find(_sourceKey), source));

  bool get sameAccount =>
      isCurrent && identical(source?._data['account'], _account) &&
      (_ehProfile == null || identical(_ehProfile, source?._data));

  bool canSend() => sameAccount;

  /// UI entry points call this both at the tap and before committing a draft.
  bool check({VoidCallback? onStale, BuildContext? dismiss}) {
    if (sameAccount) return true;
    if (SessionGate.isSwapping) {
      showToast(message: SessionGate.restoringMessage);
    } else {
      showToast(message: retry);
      onStale?.call();
      if (dismiss != null && dismiss.mounted) {
        final route = ModalRoute.of(dismiss);
        if (route != null && route.isCurrent && !route.isFirst) {
          route.navigator!.pop();
        }
      }
    }
    return false;
  }
}

/// One sign-in may publish its result only while its account and source
/// are still current. Replacing credentials, restoring or logging out
/// invalidates any older request, including a sign-in for the same name.
class LoginAttempt {
  LoginAttempt._(this._source)
      : _registered = ComicSource.find(_source.key),
        _version = _source._loginVersion,
        _epoch = SessionGate.epoch,
        _account = _source._data['account'];

  final ComicSource _source;
  final ComicSource? _registered;
  final int _version;
  final int _epoch;
  Object? _account;

  bool get isCurrent =>
      SessionGate.canWrite(_epoch) &&
      _source.loginIsCurrent &&
      _version == _source._loginVersion &&
      identical(_source._data['account'], _account) &&
      identical(ComicSource.find(_source.key), _registered);

  bool get isRestored => !SessionGate.canWrite(_epoch);

  Res<bool> get invalidResult =>
      isRestored ? const Res.error(SessionGate.restoredRetryMessage) : changed;

  static const changed = Res<bool>.error('Login changed');

  Future<Res<bool>> save(String name, String password,
      [Map<String, dynamic> fields = const {}]) async {
    if (!isCurrent) return invalidResult;
    // An automatic refresh rotates credentials without changing the identity
    // observed by requests still waiting for their first response.
    final saved = _account;
    if (saved is! List || saved.length != 2 ||
        saved[0] != name || saved[1] != password) {
      _account = <String>[name, password];
    }
    final result = await _source.saveLogin({...fields, 'account': _account});
    return result.error || isCurrent ? result : invalidResult;
  }
}

class ComicSource {
  static int _nextJsInstanceId = 0;
  static int nextJsInstanceId() => ++_nextJsInstanceId;

  static final builtIn = [picacg, ehentai, jm, hitomi, htManga, nhentai];

  static List<ComicSource> sources = [];

  static ComicSource? find(String key) =>
      sources.firstWhereOrNull((element) => element.key == key);

  static ComicSource? fromIntKey(int key) =>
      sources.firstWhereOrNull((element) => element.key.hashCode == key);

  static Future<void> init() async {
    final epoch = SessionGate.epoch;
    for (var source in builtInSources) {
      var s = builtIn.firstWhere((e) => e.key == source);
      if (appdata.appSettings.isComicSourceEnabled(source)) {
        sources.add(s);
        await s.loadData();
        if (!SessionGate.canWrite(epoch)) return;
        s.initData?.call(s);
      } else {
        s.invalidateLogin();
        s.data = {};
      }
    }
    final path = "${App.dataPath}/comic_source";
    if (!(await Directory(path).exists())) {
      Directory(path).create();
      return;
    }
    if (SessionGate.canWrite(epoch)) await _loadCustomSources();
  }

  static String _normalizePath(String path) {
    final normalized = File(path)
        .absolute
        .path
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'/+'), '/');
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static Future<void> _loadCustomSources({bool onlyMissing = false}) async {
    final dir = Directory("${App.dataPath}/comic_source");
    final startEpoch = SessionGate.epoch;
    if (!await dir.exists() || !SessionGate.canWrite(startEpoch)) return;
    final loadedPaths =
        onlyMissing ? sources.map((s) => _normalizePath(s.filePath)).toSet() : null;
    await for (var entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith(".js")) continue;
      if (loadedPaths != null &&
          loadedPaths.contains(_normalizePath(entity.path))) {
        continue;
      }
      try {
        final script = await entity.readAsString();
        if (!SessionGate.canWrite(startEpoch)) return;
        final source = await ComicSourceParser().parse(script, entity.absolute.path);
        if (!SessionGate.canWrite(startEpoch) ||
            (onlyMissing && sources.any((s) => s.key == source.key))) {
          return;
        }
        sources.add(source);
      } catch (e, s) {
        log("$e\n$s", "ComicSource", LogLevel.error);
      }
    }
  }

  static Future<void> loadMissing() => _loadCustomSources(onlyMissing: true);

  static Future reload() async {
    if (SessionGate.isBlocked) return;
    cancelAllLogins();
    sources.clear();
    if (JsEngine.isOpen) {
      JsEngine().runCode("ComicSource.sources = {};");
    }
    await init();
  }

  static void cancelAllLogins() {
    for (final source in {...builtIn, ...sources}) {
      source.cancelLogin();
    }
  }

  /// Name of this source.
  final String name;

  /// Identifier of this source.
  final String key;

  int get intKey {
    return key.hashCode;
  }

  /// Account config.
  final AccountConfig? account;

  /// Category data used to build a static category tags page.
  final CategoryData? categoryData;

  /// Category comics data used to build a comics page with a category tag.
  final CategoryComicsData? categoryComicsData;

  /// Favorite data used to build favorite page.
  final FavoriteData? favoriteData;

  /// Explore pages.
  final List<ExplorePageData> explorePages;

  /// Search page.
  final SearchPageData? searchPageData;

  /// Settings.
  final List<SettingItem> settings;

  /// Load comic info.
  final LoadComicFunc? loadComicInfo;

  /// Load comic pages.
  final LoadComicPagesFunc? loadComicPages;

  final Map<String, dynamic> Function(
      String imageKey, String comicId, String epId)? getImageLoadingConfig;

  final Map<String, dynamic> Function(String imageKey)?
      getThumbnailLoadingConfig;

  final String? matchBriefIdReg;

  // Login callbacks may outlive their page and write data directly before
  // saveData. Associate those writes with the request that started them.
  static final _loginScope = Object();
  Object? _attempt;
  Map<String, dynamic> _data = {};
  int? jsInstanceId;

  bool get loginIsCurrent {
    final request = Zone.current[_loginScope] as (String, Object)?;
    return request == null || request.$1 != key || identical(request.$2, _attempt);
  }

  Map<String, dynamic> get data {
    if (!loginIsCurrent) throw StateError('Login changed');
    return _data;
  }

  set data(Map<String, dynamic> value) {
    if (!loginIsCurrent) throw StateError('Login changed');
    _data = value;
  }

  // Invalidate requests immediately. Revoke sessions only once the caller
  // has persisted the logout and no newer login has started.
  void Function() beginLogout() {
    final session = SourceSession.of(this);
    if (!session.isCurrent) return () {};
    invalidateLogin();
    final attempt = _attempt = Object();
    return () {
      if (!session.isCurrent || !identical(attempt, _attempt)) return;
      _attempt = null;
      account!.logout();
    };
  }

  Future<Res<bool>> login(String username, String password) async {
    if (SessionGate.isBlocked) {
      return const Res.error(SessionGate.restoringMessage);
    }
    if (!identical(find(key), this)) {
      return const Res.error(SourceSession.retry);
    }
    final epoch = SessionGate.epoch;
    final attempt = _attempt = Object();
    try {
      final result = await runZoned(() => account!.login!(username, password),
          zoneValues: {_loginScope: (key, attempt)});
      if (!SessionGate.canWrite(epoch)) {
        return const Res.error(SessionGate.restoredRetryMessage);
      }
      if (identical(attempt, _attempt)) return result;
      // A provider can publish its session after saving its profile. If
      // logout completed in between, discard that late session too.
      if (_attempt == null &&
          !isLogin &&
          result.dataOrNull == true &&
          identical(ComicSource.find(key), this)) {
        account!.logout();
      }
    } catch (_) {
      if (!SessionGate.canWrite(epoch)) {
        return const Res.error(SessionGate.restoredRetryMessage);
      }
      if (identical(attempt, _attempt)) rethrow;
    }
    return const Res.error('Login changed');
  }

  bool get isLogin => data["account"] != null;

  final String filePath;

  final String url;

  final String version;

  final CommentsLoader? commentsLoader;

  final SendCommentFunc? sendCommentFunc;

  final RegExp? idMatcher;

  final Widget Function(BuildContext context, String id, String? cover)? comicPageBuilder;

  Future<void> loadData() async {
    invalidateLogin();
    _attempt = null;
    var file = File("${App.dataPath}/comic_source/$key.data");
    final epoch = SessionGate.epoch;
    final saved = await file.exists() ? await file.readAsString() : null;
    // Built-in instances survive a restore. A late read from a toggle or
    // settings reload must not replace the new profile.
    if (!SessionGate.canWrite(epoch)) return;
    data = saved == null ? {} : Map.from(jsonDecode(saved));
  }

  /// It contains the login. Written at once, a backup may be made or restored
  /// at any time.
  Future<void> saveData() async {
    if (jsInstanceId != null && !identical(find(key), this)) {
      throw StateError(SourceSession.retry);
    }
    var file = File("${App.dataPath}/comic_source/$key.data");
    file.parent.createSync(recursive: true);
    file.replaceWithStringSync(jsonEncode(data));
  }

  /// Called after authentication. Keep the old object intact until the
  /// replacement succeeds, including when a synchronous write fails.
  Future<Res<bool>> saveLogin(Map<String, dynamic> fields) async {
    if (SessionGate.isBlocked) return const Res.error(SessionGate.restoringMessage);
    if (!loginIsCurrent) return const Res.error("Login changed");
    final previous = data;
    final candidate = {...previous, ...fields};
    data = candidate;
    try {
      await saveData();
      if (!loginIsCurrent || !identical(data, candidate)) {
        return const Res.error("Login changed");
      }
      return const Res(true);
    } catch (_) {
      if (loginIsCurrent && identical(data, candidate)) data = previous;
      return const Res.error("Failed to save login");
    }
  }

  int _loginVersion = 0;
  (Object, Future<bool>)? _refresh;

  int get loginVersion => _loginVersion;

  void invalidateLogin() {
    _loginVersion++;
    _refresh = null;
  }

  /// Invalidate all in-flight login/re-login requests without triggering a
  /// late logout callback when a backup restore is replacing files.
  void cancelLogin() {
    invalidateLogin();
    _attempt = Object();
  }

  LoginAttempt beginLogin() {
    invalidateLogin();
    return LoginAttempt._(this);
  }

  static bool _sameAccount(Object? current, List saved) =>
      identical(current, saved) ||
      (current is List &&
          current.length == 2 &&
          current[0] == saved[0] &&
          current[1] == saved[1]);

  Future<bool> reLogin() async {
    if (SessionGate.isBlocked) return false;
    final saved = data['account'];
    if (account?.login == null || account?.allowReLogin != true ||
        saved is! List || saved.length != 2 ||
        saved[0] is! String || saved[1] is! String) {
      return false;
    }
    final pending = _refresh;
    if (pending != null && identical(pending.$1, saved)) return pending.$2;

    final result = login(saved[0], saved[1]).then((res) {
      if (res.error) Log.error("Failed to re-login", "Login rejected");
      return res.success && res.dataOrNull == true &&
          _sameAccount(data['account'], saved);
    });
    _refresh = (saved, result);
    try {
      return await result;
    } finally {
      if (identical(_refresh?.$2, result)) _refresh = null;
    }
  }

  // only for built-in comic sources
  final FutureOr<void> Function(ComicSource source)? initData;

  bool get isBuiltIn => filePath == 'built-in';

  final Widget Function(BuildContext, BaseComic, List<ComicTileMenuOption>?)?
      comicTileBuilderOverride;

  ComicSource(
      this.name,
      this.key,
      this.account,
      this.categoryData,
      this.categoryComicsData,
      this.favoriteData,
      this.explorePages,
      this.searchPageData,
      this.settings,
      this.loadComicInfo,
      this.loadComicPages,
      this.getImageLoadingConfig,
      this.getThumbnailLoadingConfig,
      this.matchBriefIdReg,
      this.filePath,
      this.url,
      this.version,
      this.commentsLoader,
      this.sendCommentFunc)
      : initData = null,
        comicTileBuilderOverride = null,
        idMatcher = null,
        comicPageBuilder = null;

  ComicSource.named({
    required this.name,
    required this.key,
    this.account,
    this.categoryData,
    this.categoryComicsData,
    this.favoriteData,
    this.explorePages = const [],
    this.searchPageData,
    this.settings = const [],
    this.loadComicInfo,
    this.loadComicPages,
    this.getImageLoadingConfig,
    this.getThumbnailLoadingConfig,
    this.matchBriefIdReg,
    required this.filePath,
    this.url = '',
    this.version = '',
    this.commentsLoader,
    this.sendCommentFunc,
    this.initData,
    this.comicTileBuilderOverride,
    this.idMatcher,
    this.comicPageBuilder,
  });

  ComicSource.unknown(this.key)
      : name = "Unknown",
        account = null,
        categoryData = null,
        categoryComicsData = null,
        favoriteData = null,
        explorePages = [],
        searchPageData = null,
        settings = [],
        loadComicInfo = null,
        loadComicPages = null,
        getImageLoadingConfig = null,
        getThumbnailLoadingConfig = null,
        matchBriefIdReg = null,
        filePath = "",
        url = "",
        version = "",
        commentsLoader = null,
        sendCommentFunc = null,
        initData = null,
        comicTileBuilderOverride = null,
        idMatcher = null,
        comicPageBuilder = null;
}

class AccountConfig {
  final LoginFunction? login;

  final FutureOr<void> Function(BuildContext)? onLogin;

  final String? loginWebsite;

  final String? registerWebsite;

  final void Function() logout;

  final bool allowReLogin;

  final List<AccountInfoItem> infoItems;

  const AccountConfig(
      this.login, this.loginWebsite, this.registerWebsite, this.logout,
      {this.onLogin})
      : allowReLogin = true,
        infoItems = const [];

  const AccountConfig.named({
    this.login,
    this.loginWebsite,
    this.registerWebsite,
    required this.logout,
    this.onLogin,
    this.allowReLogin = true,
    this.infoItems = const [],
  });
}

class AccountInfoItem {
  final String title;
  final String Function()? data;
  final void Function()? onTap;
  final WidgetBuilder? builder;

  AccountInfoItem({required this.title, this.data, this.onTap, this.builder});
}

class LoadImageRequest {
  String url;

  Map<String, String> headers;

  LoadImageRequest(this.url, this.headers);
}

class ExplorePageData {
  final String title;

  final ExplorePageType type;

  final ComicListBuilder? loadPage;

  final Future<Res<List<ExplorePagePart>>> Function()? loadMultiPart;

  /// return a `List` contains `List<BaseComic>` or `ExplorePagePart`
  final Future<Res<List<Object>>> Function(int index)? loadMixed;

  final WidgetBuilder? overridePageBuilder;

  ExplorePageData(this.title, this.type, this.loadPage, this.loadMultiPart)
      : loadMixed = null,
        overridePageBuilder = null;

  ExplorePageData.named({
    required this.title,
    required this.type,
    this.loadPage,
    this.loadMultiPart,
    this.loadMixed,
    this.overridePageBuilder,
  });
}

class ExplorePagePart {
  final String title;

  final List<BaseComic> comics;

  /// If this is not null, the [ExplorePagePart] will show a button to jump to new page.
  ///
  /// Value of this field should match the following format:
  ///   - search:keyword
  ///   - category:categoryName
  ///
  /// End with `@`+`param` if the category has a parameter.
  final String? viewMore;

  const ExplorePagePart(this.title, this.comics, this.viewMore);
}

enum ExplorePageType {
  multiPageComicList,
  singlePageWithMultiPart,
  mixed,
  override,
}

typedef SearchFunction = Future<Res<List<BaseComic>>> Function(
    String keyword, int page, List<String> searchOption);

class SearchPageData {
  /// If this is not null, the default value of search options will be first element.
  final List<SearchOptions>? searchOptions;

  final Widget Function(BuildContext, List<String> initialValues, void Function(List<String>))?
      customOptionsBuilder;

  final Widget Function(String keyword, List<String> options)?
      overrideSearchResultBuilder;

  final SearchFunction? loadPage;

  final bool enableLanguageFilter;

  final bool enableTagsSuggestions;

  const SearchPageData(this.searchOptions, this.loadPage)
      : enableLanguageFilter = false,
        customOptionsBuilder = null,
        overrideSearchResultBuilder = null,
        enableTagsSuggestions = false;

  const SearchPageData.named({
    this.searchOptions,
    this.loadPage,
    this.enableLanguageFilter = false,
    this.customOptionsBuilder,
    this.overrideSearchResultBuilder,
    this.enableTagsSuggestions = false,
  });
}

class SearchOptions {
  final LinkedHashMap<String, String> options;

  final String label;

  const SearchOptions(this.options, this.label);

  String get defaultValue => options.keys.first;

  const SearchOptions.named({required this.options, required this.label});
}

class SettingItem {
  final String name;
  final String iconName;
  final SettingType type;
  final List<String>? options;

  const SettingItem(this.name, this.iconName, this.type, this.options);
}

enum SettingType {
  switcher,
  selector,
  input,
}

class ComicInfoData with HistoryMixin {
  @override
  final String title;

  @override
  final String? subTitle;

  @override
  final String cover;

  final String? description;

  final Map<String, List<String>> tags;

  /// id-name
  final Map<String, String>? chapters;

  final List<String>? thumbnails;

  final Future<Res<List<String>>> Function(String id, int page)?
      thumbnailLoader;

  final int thumbnailMaxPage;

  final List<BaseComic>? suggestions;

  final String sourceKey;

  final String comicId;

  final bool? isFavorite;

  final String? subId;

  const ComicInfoData(
      this.title,
      this.subTitle,
      this.cover,
      this.description,
      this.tags,
      this.chapters,
      this.thumbnails,
      this.thumbnailLoader,
      this.thumbnailMaxPage,
      this.suggestions,
      this.sourceKey,
      this.comicId,
      {this.isFavorite,
      this.subId});

  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "subTitle": subTitle,
      "cover": cover,
      "description": description,
      "tags": tags,
      "chapters": chapters,
      "sourceKey": sourceKey,
      "comicId": comicId,
      "isFavorite": isFavorite,
      "subId": subId,
    };
  }

  static Map<String, List<String>> _generateMap(Map<String, dynamic> map) {
    var res = <String, List<String>>{};
    map.forEach((key, value) {
      res[key] = List<String>.from(value);
    });
    return res;
  }

  ComicInfoData.fromJson(Map<String, dynamic> json)
      : title = json["title"],
        subTitle = json["subTitle"],
        cover = json["cover"],
        description = json["description"],
        tags = _generateMap(json["tags"]),
        chapters = json["chapters"] == null
            ? null
            : Map<String, String>.from(json["chapters"]),
        sourceKey = json["sourceKey"],
        comicId = json["comicId"],
        thumbnails = null,
        thumbnailLoader = null,
        thumbnailMaxPage = 0,
        suggestions = null,
        isFavorite = json["isFavorite"],
        subId = json["subId"];

  @override
  HistoryType get historyType => HistoryType(sourceKey.hashCode);

  @override
  String get target => comicId;
}

typedef CategoryComicsLoader = Future<Res<List<BaseComic>>> Function(
    String category, String? param, List<String> options, int page);

class CategoryComicsData {
  /// options
  final List<CategoryComicsOptions> options;

  /// [category] is the one clicked by the user on the category page.

  /// if [BaseCategoryPart.categoryParams] is not null, [param] will be not null.
  ///
  /// [Res.subData] should be maxPage or null if there is no limit.
  final CategoryComicsLoader load;

  final RankingData? rankingData;

  const CategoryComicsData(this.options, this.load, {this.rankingData});

  const CategoryComicsData.named({
    this.options = const [],
    required this.load,
    this.rankingData,
  });
}

class RankingData {
  final Map<String, String> options;

  final Future<Res<List<BaseComic>>> Function(String option, int page) load;

  const RankingData(this.options, this.load);

  const RankingData.named({
    required this.options,
    required this.load,
  });
}

class CategoryComicsOptions {
  /// Use a [LinkedHashMap] to describe an option list.
  /// key is for loading comics, value is the name displayed on screen.
  /// Default value will be the first of the Map.
  final LinkedHashMap<String, String> options;

  /// If [notShowWhen] contains category's name, the option will not be shown.
  final List<String> notShowWhen;

  final List<String>? showWhen;

  const CategoryComicsOptions(this.options, this.notShowWhen, this.showWhen);

  const CategoryComicsOptions.named({
    required this.options,
    this.notShowWhen = const [],
    this.showWhen,
  });
}

class Comment {
  final String userName;
  final String? avatar;
  final String content;
  final String? time;
  final int? replyCount;
  final String? id;

  const Comment(this.userName, this.avatar, this.content, this.time,
      this.replyCount, this.id);
}
