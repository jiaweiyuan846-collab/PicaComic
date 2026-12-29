import 'dart:io' as io;

import 'package:app_links/app_links.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/js_engine.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/http_proxy.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/tools/app_links.dart';
import 'package:pica_comic/tools/background_service.dart';
import 'package:pica_comic/tools/cache_auto_clear.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import 'base.dart';
import 'comic_source/built_in/ehentai.dart';
import 'comic_source/built_in/ht_manga.dart';
import 'comic_source/built_in/jm.dart';
import 'comic_source/built_in/nhentai.dart';
import 'comic_source/built_in/picacg.dart';
import 'foundation/app.dart';
import 'legacy_sessions.dart';
import 'network/nhentai_network/nhentai_main_network.dart';

Future<void> init() async {
  try {
    await App.init();
    io.File? logFile = io.File("${App.dataPath}/log.txt");
    if(App.isAndroid) {
      var externalDirectory = await getExternalStorageDirectory();
      if (externalDirectory != null) {
        logFile = io.File("${externalDirectory.path}/log.txt");
      }
    }
    if(App.isIOS) {
      logFile = null;
    }
    if(logFile?.existsSync() ?? false) {
      await logFile?.delete();
    }
    LogManager.logFile = logFile;
    LogManager.addLog(LogLevel.info, "App Status", "Start initialization.");
    await appdata.readData();
    SingleInstanceCookieJar("${App.dataPath}/cookies.db");
    HttpProxyServer.createConfigFile();
    if (appdata.settings[58] == "1") {
      HttpProxyServer.startServer();
    }
    startClearCache();
    if (App.isAndroid) {
      final appLinks = AppLinks();
      appLinks.allUriLinkStream.listen((uri) async {
        while(App.mainNavigatorKey == null) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
        handleAppLinks(uri);
      });
    }
    if (App.isMobile) {
      Workmanager().initialize(
        onStart,
      );
    }
    await checkDownloadPath();
    await checkOldData();

    await JsEngine().init();

    await ComicSource.init();

    await Future.wait([
      downloadManager.init(),
      if (appdata.appSettings.isComicSourceEnabled('nhentai'))
        NhentaiNetwork().init(),
      if (appdata.appSettings.isComicSourceEnabled('jm'))
        JmNetwork().init(),
      LocalFavoritesManager().init(),
      HistoryManager().init(),
      AppTranslation.init(),
    ]);
    CacheManager().setLimitSize(appdata.appSettings.cacheLimit);
  } catch (e, s) {
    LogManager.addLog(
        LogLevel.error, "Init", "App initialization failed!\n$e$s");
  }
}

Future<void> checkOldData() async {
  try {
    if (int.parse(appdata.settings[17]) >= 4) {
      appdata.settings[17] = '0';
    }
    if (int.parse(appdata.settings[40]) > 40) {
      appdata.settings[40] = '40';
    }
    appdata.blockingKeyword.removeWhere((value) => value.isEmpty);

    final active = SingleInstanceCookieJar.instance;
    if (active != null) migrateLegacySessions(App.dataPath, active.path);

    if (io.File("${App.dataPath}/cache.json").existsSync()) {
      io.File("${App.dataPath}/cache.json").deleteIgnoreError();
    }
    if (io.Directory("${App.cachePath}/imageCache").existsSync()) {
      io.Directory("${App.cachePath}/imageCache")
          .deleteIgnoreError(recursive: true);
    }
    if (io.Directory("${App.cachePath}/cachedNetwork").existsSync()) {
      io.Directory("${App.cachePath}/cachedNetwork")
          .deleteIgnoreError(recursive: true);
    }
    await _checkAccountData();
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "Init", "Check old data failed!\n$e$s");
  }
}

Future<void> _checkAccountData() async {
  final s = await SharedPreferences.getInstance();

  Future<void> migrate(ComicSource source, String marker,
      Map<String, dynamic> Function(String) legacy) async {
    final conflict = 'legacyAccountConflict.${source.key}';
    final name = s.getString(marker);
    if (name == null || s.getBool(conflict) == true) return;
    try {
      // Startup has not loaded the sources yet. A saved account, including
      // an explicit logout, takes precedence over any remaining legacy data.
      await source.loadData();
      final previous = source.data;
      if (previous.containsKey('account')) {
        await s.setBool(conflict, true);
        return;
      }
      source.data = {...previous, ...legacy(name)};
      try {
        await source.saveData();
      } catch (_) {
        source.data = previous;
        rethrow;
      }
      await s.remove(marker);
    } catch (_) {
      Log.warning('Init', 'Account migration will retry on startup.');
    }
  }

  await migrate(picacg, 'picacgAccount', (account) => {
    'account': [account, s.getString('picacgPassword')],
    'token': s.getString('token'),
    'user': Profile(
      s.getString("userId") ?? "",
      s.getString("userAvatar") ?? '',
      s.getString("userEmail") ?? "",
      s.getInt("userExp") ?? 0,
      s.getInt("userLevel") ?? 0,
      s.getString("userName") ?? "",
      s.getString("userTitle") ?? "",
      false,
      '',
      '',
    ).toJson(),
    if (!picacg.data.containsKey('appChannel'))
      'appChannel': s.getString("appChannel") ?? "3",
    if (!picacg.data.containsKey('imageQuality'))
      'imageQuality': s.getString('image') ?? "original",
  });
  await migrate(jm, 'jmName', (account) => {
    'account': [account, s.getString('jmPwd')],
    'name': account,
  });
  await migrate(ehentai, 'ehAccount', (account) => {
    'account': 'ok',
    'name': account,
  });
  await migrate(htManga, 'htName', (account) => {
    'account': [account, s.getString('htPwd')],
    'name': account,
  });
  final network = NhentaiNetwork()..logged = false;
  await network.init();
  // Sources are loaded later in startup. Keep the rest of the saved settings.
  await nhentai.loadData();
  if (network.logged && nhentai.data['account'] == null) {
    nhentai.data['account'] = 'ok';
    await nhentai.saveData();
  } else if (!network.logged && nhentai.data['account'] != null) {
    nhentai.data.remove('account');
    await nhentai.saveData();
  }
}
