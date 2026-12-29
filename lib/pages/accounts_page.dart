import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:url_launcher/url_launcher_string.dart';

class AccountsPageLogic extends StateController {
  final _reLogin = <String, bool>{};
  final _loggingOut = <String>{};
}

Future<Res<bool>> _login(
    ComicSource source, String username, String password) async {
  // The provider owns the write and its rollback. A newer login or logout
  // may already have replaced the account while we waited for the response.
  final result = await source.login(username, password);
  if (result.error || result.dataOrNull == true) return result;
  return Res.error("登录失败".tl);
}

class AccountsPage extends StatelessWidget {
  const AccountsPage({super.key});

  AccountsPageLogic get logic => StateController.find<AccountsPageLogic>();

  @override
  Widget build(BuildContext context) {
    var body = StateBuilder<AccountsPageLogic>(
      init: AccountsPageLogic(),
      builder: (logic) {
        return CustomScrollView(
          slivers: [
            SliverList(
              delegate: SliverChildListDelegate(
                buildContent(context).toList(),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.only(bottom: context.padding.bottom),
            )
          ],
        );
      },
    );

    if (PopupIndicatorWidget.maybeOf(context) != null) {
      return PopUpWidgetScaffold(title: "账号管理".tl, body: body);
    } else {
      return Scaffold(
        appBar: AppBar(
          title: Text("账号管理".tl),
        ),
        body: body,
      );
    }
  }

  Iterable<Widget> buildContent(BuildContext context) sync* {
    var sources =
        ComicSource.sources.where((element) => element.account != null);
    if (sources.isEmpty) return;

    for (var element in sources) {
      final logged = element.isLogin &&
          (element.key != 'nhentai' || NhentaiNetwork().logged);
      yield Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Text(
          element.name.tl,
          style: const TextStyle(fontSize: 20),
        ),
      );
      if (!logged) {
        yield ListTile(
          title: Text("登录".tl),
          onTap: () async {
            if (SessionGate.isRestoring) {
              showToast(message: SessionGate.restoringMessage);
              return;
            }
            final state = logic;
            try {
              await element.account!.onLogin?.call(context);
              if (element.account!.login != null && context.mounted) {
                await context.to(
                  () => _LoginPage(
                    login: (user, pass) => _login(element, user, pass),
                    registerWebsite: element.account!.registerWebsite,
                  ),
                );
              }
            } catch (_) {
              if (context.mounted) showToast(message: "登录失败".tl);
            } finally {
              if (context.mounted) state.update();
            }
          },
        );
      }
      if (logged) {
        for (var item in element.account!.infoItems) {
          if (item.builder != null) {
            yield item.builder!(context);
          } else {
            yield ListTile(
              title: Text(item.title.tl),
              subtitle: item.data == null ? null : Text(item.data!()),
              onTap: item.onTap,
            );
          }
        }
        if (element.account!.allowReLogin) {
          bool loading = logic._reLogin[element.key] == true;
          yield ListTile(
            title: Text("重新登录".tl),
            subtitle: Text("如果登录失效点击此处".tl),
            onTap: () async {
              final account = element.data["account"];
              if (element.account!.login == null ||
                  account is! List ||
                  account.length != 2 ||
                  account[0] is! String ||
                  account[1] is! String ||
                  (account[0] as String).isEmpty ||
                  (account[1] as String).isEmpty) {
                showToast(message: "无数据".tl);
                return;
              }
              final state = logic;
              if (state._reLogin[element.key] == true ||
                  state._loggingOut.contains(element.key)) {
                return;
              }
              state._reLogin[element.key] = true;
              state.update();
              try {
                final res = await _login(element, account[0], account[1]);
                if (!context.mounted) return;
                showToast(message: res.error ? res.errorMessage! : "重新登录成功".tl);
              } catch (_) {
                if (context.mounted) showToast(message: "登录失败".tl);
              } finally {
                state._reLogin[element.key] = false;
                if (context.mounted) state.update();
              }
            },
            trailing: loading
                ? const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                    ),
                  )
                : const Icon(Icons.refresh),
          );
        }
        yield ListTile(
          title: Text("退出登录".tl),
          onTap: () async {
            final state = logic;
            if (state._reLogin[element.key] == true ||
                !state._loggingOut.add(element.key)) {
              return;
            }
            try {
              await SessionGate.run(
                element.name,
                () async {
                  final revoke = element.beginLogout();
                  final previous = element.data;
                  // An old callback may still hold a reference to the original map.
                  final signedOut = element.data = Map.of(previous);
                  bool saved = false;
                  try {
                    // Providers can erase a session irreversibly. Persist the
                    // sign-out before asking the provider to revoke the session.
                    element.data["account"] = null;
                    if (element.isBuiltIn) {
                      switch (element.key) {
                        case 'picacg':
                          element.data.remove('user');
                          element.data.remove('token');
                        case 'jm':
                          element.data.remove('name');
                          element.data.remove('id');
                        case 'ehentai':
                        case 'htmanga':
                          element.data.remove('name');
                      }
                    }
                    await element.saveData();
                    saved = true;
                    revoke();
                  } catch (_) {
                    if (!saved && identical(element.data, signedOut)) {
                      element.data = previous;
                    }
                    if (context.mounted) showToast(message: "更新失败".tl);
                  }
                },
                onRestoring: () {
                  if (context.mounted) {
                    showToast(message: SessionGate.restoringMessage);
                  }
                },
              );
            } finally {
              state._loggingOut.remove(element.key);
              if (context.mounted) state.update();
            }
          },
          trailing: const Icon(Icons.logout),
        );
      }
      yield const Divider();
    }
  }

  void setClipboard(String text) {
    Clipboard.setData(ClipboardData(text: text));
    showToast(message: "已复制".tl, icon: const Icon(Icons.check));
  }
}

class _LoginPage extends StatefulWidget {
  const _LoginPage({required this.login, this.registerWebsite});

  final LoginFunction login;

  final String? registerWebsite;

  @override
  State<_LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<_LoginPage> {
  String username = "";
  String password = "";
  bool loading = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: Appbar(
        title: Text("登录".tl),
      ),
      body: Column(children: [
        const Spacer(),
        TextField(
          decoration: InputDecoration(
            labelText: "用户名".tl,
            border: const OutlineInputBorder(),
          ),
          onChanged: (s) {
            username = s;
          },
        ),
        const SizedBox(height: 16),
        TextField(
          decoration: InputDecoration(
            labelText: "密码".tl,
            border: const OutlineInputBorder(),
          ),
          obscureText: true,
          onChanged: (s) {
            password = s;
          },
          onSubmitted: (s) => login(),
        ),
        const SizedBox(height: 32),
        Button.filled(
          isLoading: loading,
          onPressed: login,
          child: Text("继续".tl),
        ),
        const Spacer(),
        if (widget.registerWebsite != null)
          TextButton(
            onPressed: () => launchUrlString(widget.registerWebsite!),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text("注册".tl),
                const SizedBox(width: 4),
                const Icon(
                  Icons.open_in_new,
                  size: 16,
                ),
              ],
            ),
          ),
        if (UiMode.m1(context))
          SizedBox(
            height: MediaQuery.of(context).padding.bottom,
          ),
      ]).paddingLeft(32).paddingRight(32).paddingBottom(16),
    );
  }

  void login() async {
    if (loading) return;
    if (username.isEmpty || password.isEmpty) {
      showToast(message: "不能为空".tl, icon: const Icon(Icons.error_outline));
      return;
    }
    setState(() {
      loading = true;
    });
    try {
      final value = await widget.login(username, password);
      if (!mounted) return;
      if (value.error) {
        showToast(message: value.errorMessage!);
      } else {
        showToast(message: "登录成功".tl, icon: const Icon(Icons.check));
        context.pop();
      }
    } catch (_) {
      if (mounted) showToast(message: "登录失败".tl);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }
}
