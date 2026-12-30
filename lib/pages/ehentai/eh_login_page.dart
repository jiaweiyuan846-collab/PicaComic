import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pica_comic/network/eh_network/archive_approval.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart' show SessionGate, SourceSession;
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:sqlite3/sqlite3.dart' show OpenMode, sqlite3;
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/pages/ehentai/eh_user_cookie_parser.dart';
import 'package:pica_comic/pages/webview.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../foundation/app.dart';
import '../../network/eh_network/eh_main_network.dart';

class EhLoginPage extends StatefulWidget {
  const EhLoginPage({Key? key}) : super(key: key);

  @override
  State<EhLoginPage> createState() => _EhLoginPageState();
}

class _EhLoginPageState extends State<EhLoginPage> {
  final _session = SourceSession('ehentai');
  final c1 = TextEditingController();
  final c2 = TextEditingController();
  final c3 = TextEditingController();
  final c4 = TextEditingController();
  bool logging = false;
  DesktopWebview? _desktopWebview;
  late EhUserCookieParserController cookieParserController;

  @override
  void initState() {
    super.initState();
    cookieParserController = EhUserCookieParserController();
  }

  @override
  void dispose() {
    _desktopWebview?.close();
    _desktopWebview = null;
    c1.dispose();
    c2.dispose();
    c3.dispose();
    c4.dispose();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("登录".tl),
      ),
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Center(
              child: SizedBox(
                width: 400,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      "Cookies",
                      style: TextStyle(fontSize: 18),
                    ).paddingLeft(6),
                    const SizedBox(
                      height: 8,
                    ),
                    Padding(
                      padding: const EdgeInsets.all(5),
                      child: TextField(
                        controller: c1,
                        decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            labelText: "ipb_member_id"),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(5),
                      child: TextField(
                        controller: c2,
                        decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            labelText: "ipb_pass_hash"),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(5),
                      child: TextField(
                        controller: c3,
                        decoration: InputDecoration(
                            border: const OutlineInputBorder(),
                            labelText: "igneous(非必要)".tl),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(5),
                      child: TextField(
                        controller: c4,
                        decoration: InputDecoration(
                            border: const OutlineInputBorder(),
                            labelText: "star(非必要)".tl),
                      ),
                    ),
                    EhUserCookieParser(
                      controller: cookieParserController,
                    ),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 500),
                      switchInCurve: Curves.easeInOut,
                      switchOutCurve: Curves.easeInOut,
                      child: cookieParserController.visible
                          ? _buildCookieParserButtonGroup(cookieParserController)
                          : TextButton(
                        onPressed: () {
                          if (cookieParserController.visible) return;
                          cookieParserController.show();
                          setState(() {});
                        },
                        child: Text('通过 cookie 身份信息快速填写'.tl),
                      ),
                    ),
                    const SizedBox(height: 8,),
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(0, 8, 0, 0),
                        child: !logging
                            ? FilledButton(
                                child: Text("登录".tl),
                                onPressed: () {
                                  if (!_session.check(dismiss: context)) return;
                                  if (c1.text == "" || c2.text == "") {
                                    showToast(message: "请填写完整".tl);
                                  } else {
                                    login(c1.text, c2.text, c3.text, c4.text);
                                  }
                                },
                              )
                            : const CircularProgressIndicator(),
                      ),
                    ),
                    const SizedBox(
                      height: 10,
                    ),
                    Center(
                      child: SizedBox(
                        height: 40,
                        child: TextButton(
                          onPressed: loginWithWebview,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text("在Webview中登录".tl),
                              const Icon(
                                Icons.arrow_outward,
                                size: 15,
                              )
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(
                      height: 5,
                    ),
                    Center(
                      child: SizedBox(
                        height: 40,
                        child: TextButton(
                          onPressed: () => launchUrlString(
                              "https://forums.e-hentai.org/index.php?act=Reg&CODE=00",
                              mode: LaunchMode.externalApplication),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text("注册".tl),
                              const Icon(
                                Icons.arrow_outward,
                                size: 15,
                              )
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          ],
        ),
      ),
    );
  }

  Row _buildCookieParserButtonGroup(
      EhUserCookieParserController cookieParserController) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Button.text(
          onPressed: () {
            cookieParserController.hide();
            setState(() {});
          },
          child: Text('隐藏'.tl),
        ),
        const SizedBox(width: 16),
        Button.outlined(
          onPressed: () {
            final cookieMap = cookieParserController.parse();
            setState(() {
              c1.text = cookieMap['ipb_member_id'] ?? '';
              c2.text = cookieMap['ipb_pass_hash'] ?? '';
              c3.text = cookieMap['igneous'] ?? '';
              c4.text = cookieMap['star'] ?? '';
            });
          },
          child: Text('解析'.tl),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  void loginWithWebview() async {
    if (!_session.check(dismiss: context)) return;
    final webviewEpoch = _session.epoch;
    if (App.isMobile) {
      Map<String, String>? pendingCookies;
      await App.globalTo(() => AppWebview(
            singlePage: true,
            initialUrl:
                "https://forums.e-hentai.org/index.php?act=Login&CODE=00",
            onTitleChange: (title, controller) async {
              if (title == "E-Hentai Forums") {
                var ua = await controller.getUA();
                if (ua != null && _session.sameAccount) {
                  appdata.implicitData[3] = ua;
                  appdata.writeImplicitData();
                }
                var cookies1 =
                    await controller.getCookies("https://e-hentai.org") ?? {};
                var cookies2 =
                    await controller.getCookies("https://exhentai.org") ?? {};
                pendingCookies = {...cookies1, ...cookies2};
                App.globalBack();
              }
            },
          ));
      if (pendingCookies != null && mounted) {
        await loginWithCookies(pendingCookies!, initialEpoch: webviewEpoch);
      }
    } else if (App.isDesktop) {
      if (await DesktopWebview.isAvailable()) {
        _desktopWebview?.close();
        late final DesktopWebview webview;
        webview = DesktopWebview(
          initialUrl: "https://forums.e-hentai.org/index.php?act=Login&CODE=00",
          onClose: () {
            if (identical(_desktopWebview, webview)) _desktopWebview = null;
          },
          onTitleChange: (url, controller) async {
            if (url == "E-Hentai Forums") {
              var ua = controller.userAgent;
              if (ua != null && _session.sameAccount) {
                appdata.implicitData[3] = ua;
                appdata.writeImplicitData();
              }
              var cookies1 = await controller.getCookies("https://e-hentai.org");
              var cookies2 = await controller.getCookies("https://exhentai.org");
              controller.close();
              if (identical(_desktopWebview, webview)) _desktopWebview = null;
              if (mounted) {
                await loginWithCookies(
                  {...cookies1, ...cookies2},
                  initialEpoch: webviewEpoch,
                );
              }
            }
          },
        );
        _desktopWebview = webview;
        if (!await webview.open()) {
          if (identical(_desktopWebview, webview)) _desktopWebview = null;
          if (mounted) showToast(message: "登录失败".tl);
        }
      } else {
        showToast(message: "Unsupported device".tl);
      }
    }
  }

  void login(String id, String hash, String igneous, String star) {
    loginWithCookies({
      "ipb_member_id": id,
      "ipb_pass_hash": hash,
      if (igneous != "") "igneous": igneous,
      if (star != "") "star": star,
    });
  }

  Future<void> loginWithCookies(Map<String, String> cookiesMap,
      {int? initialEpoch}) async {
    if (!mounted || logging) return;
    if (SessionGate.isBlocked) {
      showToast(message: SessionGate.restoringMessage);
      return;
    }
    final epoch = initialEpoch ?? _session.epoch;
    if (!_session.sameAccount || !SessionGate.canWrite(epoch)) {
      showToast(message: SessionGate.restoredRetryMessage);
      return;
    }
    if ((cookiesMap['ipb_member_id'] ?? '').isEmpty ||
        (cookiesMap['ipb_pass_hash'] ?? '').isEmpty) {
      showToast(message: "登录失败".tl);
      return;
    }
    setState(() => logging = true);
    final route = ModalRoute.of(context);
    final version = ehentai.loginVersion;
    _LoginJar? draft;
    bool saved = false;
    bool restored = false;
    try {
      draft = _LoginJar();
      for (final site in _loginSites) {
        draft.saveFromResponse(site, [
          for (final entry in cookiesMap.entries)
            Cookie(entry.key, entry.value)..domain = '.${site.host}',
        ]);
      }
      final candidate = _LoginNetwork(draft);
      final verified = await candidate.validateCookies();
      if (!mounted || route?.isActive == false) return;
      if (!_session.sameAccount || !SessionGate.canWrite(epoch)) {
        restored = true;
      } else if (verified && version == ehentai.loginVersion) {
        await draft.publish(SingleInstanceCookieJar.instance!, version, epoch);
        if (!_session.isCurrent) throw StateError('Login changed');
        saved = true;
        EhNetwork.cache
          ?..id = candidate.id
          ..hash = candidate.hash
          ..igneous = candidate.igneous
          ..cookiesStr = candidate.cookiesStr;
      }
    } catch (_) {
      if (!SessionGate.canWrite(epoch)) restored = true;
      // Invalid input or a failed database write leaves the old session intact.
    } finally {
      draft?.dispose();
      if (mounted) setState(() => logging = false);
    }

    if (!mounted || route?.isActive == false) return;
    if (!saved) {
      showToast(
          message: restored ? SessionGate.restoredRetryMessage : "登录失败".tl);
      return;
    }
    if (route != null && !route.isCurrent) {
      route.navigator!.removeRoute(route);
    } else {
      context.pop();
    }
    showToast(message: "登录成功".tl);
  }
}

final _loginSites = [
  Uri.https('e-hentai.org', '/'),
  Uri.https('exhentai.org', '/'),
];

// Reuse the existing validator without changing the live network singleton.
class _LoginNetwork extends EhNetwork {
  _LoginNetwork(this._draft) : super.create();

  final _LoginJar _draft;

  @override
  SingleInstanceCookieJar get cookieJar => _draft;
}

class _LoginJar extends CookieJarSql implements SingleInstanceCookieJar {
  _LoginJar() : super(':memory:');

  // A separate connection owns this short transaction. No network request
  // runs under the write lock, and closing it rolls back any partial changes.
  Future<void> publish(
      SingleInstanceCookieJar active, int version, int epoch) async {
    if (version != ehentai.loginVersion || !SessionGate.canWrite(epoch)) {
      throw StateError('Login changed');
    }
    final db = sqlite3.open(active.path, mode: OpenMode.readWrite);
    try {
      db.execute('BEGIN IMMEDIATE');
      if (version != ehentai.loginVersion || !SessionGate.canWrite(epoch)) {
        throw StateError('Login changed');
      }
      for (final site in _loginSites) {
        final items = loadForRequest(site);
        if (!items.any((item) => item.name == 'ipb_member_id') ||
            !items.any((item) => item.name == 'ipb_pass_hash')) {
          throw const FormatException('Incomplete session');
        }
        db.execute('DELETE FROM cookies WHERE domain IN (?, ?)',
            [site.host, '.${site.host}']);
        for (final item in items) {
          db.execute('''
            INSERT INTO cookies (name, value, domain, path, expires, secure, httpOnly)
            VALUES (?, ?, ?, ?, ?, ?, ?)
          ''', [
            item.name,
            item.value,
            item.domain,
            item.path,
            item.expires?.millisecondsSinceEpoch,
            item.secure ? 1 : 0,
            item.httpOnly ? 1 : 0
          ]);
        }
      }
      // Keep the session transaction open across the local profile write.
      // Even COMMIT can fail (e.g. a reader holds a shared lock).
      final profile = File('${App.dataPath}/comic_source/${ehentai.key}.data');
      final original = profile.existsSync() ? profile.readAsBytesSync() : null;
      final previous = ehentai.data;
      if (version != ehentai.loginVersion || !SessionGate.canWrite(epoch)) {
        throw StateError('Login changed');
      }
      final saved =
          await ehentai.saveLogin({'account': 'ok', 'name': 'PLACEHOLDER'});
      if (saved.error ||
          version != ehentai.loginVersion ||
          !SessionGate.canWrite(epoch)) {
        throw StateError('Failed to save login');
      }
      try {
        EhArchiveApproval.revoke();
        db.execute('COMMIT');
      } catch (_) {
        ehentai.data = previous;
        if (original != null) {
          profile.replaceSync(original);
        } else {
          profile.deleteSync();
        }
        rethrow;
      }
    } finally {
      db.dispose();
    }
  }
}
