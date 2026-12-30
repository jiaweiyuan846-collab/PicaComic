import 'dart:io' as io;

import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/comic_source/comic_source.dart' show SessionGate, SourceSession;
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/pages/webview.dart';
import 'package:pica_comic/tools/translations.dart';


void nhLogin(void Function() onFinished) async {
  var finished = false;
  void finish() {
    if (finished) return;
    finished = true;
    onFinished();
  }

  final client = NhentaiNetwork();
  final version = nhentai.loginVersion;
  final session = SourceSession('nhentai');
  final origin = Uri.parse(client.baseUrl);
  final home = "${client.baseUrl}/";
  final login = "${home}login/?next=/";

  bool saveSession(Map<String, String> fields, String? userAgent) {
    if (finished || fields['sessionid']?.trim().isNotEmpty != true) {
      return false;
    }
    if (version != nhentai.loginVersion || !session.sameAccount) {
      finish();
      showToast(message: SessionGate.restoredRetryMessage);
      return true;
    }
    final jar = client.cookieJar ?? SingleInstanceCookieJar.instance;
    if (jar == null) return false;
    jar.saveFromResponse(origin, [
      for (final entry in fields.entries)
        if (entry.key != 'cf_clearance')
          io.Cookie(entry.key, entry.value)..domain = '.${origin.host}',
    ]);
    if (userAgent != null) {
      appdata.implicitData[3] = userAgent;
      appdata.writeImplicitData();
    }
    client.logged = true;
    finish();
    return true;
  }

  bool isCandidate(String title) =>
      !finished && !title.contains("Login") &&
      !title.contains("Register") && title.contains("nhentai");

  if (App.isDesktop && await DesktopWebview.isAvailable()) {
    final webview = DesktopWebview(
      initialUrl: login,
      onClose: finish,
      onTitleChange: (title, controller) async {
        if (title == "nhentai.net" || !isCandidate(title)) return;
        final fields = await controller.getCookies(home);
        if (saveSession(fields, controller.userAgent)) controller.close();
      },
    );
    if (!await webview.open()) {
      showToast(message: "登录失败".tl);
    }
  } else if (App.isMobile) {
    await App.globalTo(() => AppWebview(
      initialUrl: login,
      singlePage: true,
      onTitleChange: (title, controller) async {
        if (!isCandidate(title)) return;
        final ua = await controller.getUA();
        if (finished) return;
        final fields = await controller.getCookies(home) ?? {};
        if (saveSession(fields, ua)) App.globalBack();
      },
    ));
    finish();
  } else {
    finish();
    showToast(message: "当前设备不支持".tl);
  }
}
