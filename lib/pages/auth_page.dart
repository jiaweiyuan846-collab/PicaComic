import 'package:flutter/scheduler.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/app_page_route.dart';
import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';
import 'package:pica_comic/pages/main_page.dart';
import 'package:pica_comic/tools/translations.dart';

class AuthPage extends StatefulWidget {
  const AuthPage({Key? key}) : super(key: key);

  static bool lock = false;

  static bool initial = true;

  /// Lock the app above everything that is open. Tasks that finish meanwhile
  /// may close their own pages, but not this one, even if it was not built yet
  /// because the app is in the background.
  static void show() {
    initial = false;
    lock = true;
    Navigator.of(App.globalContext!).push(AppPageRoute<dynamic>(
        builder: (context) => const AuthPage(), pinned: true));
  }

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> with WidgetsBindingObserver {
  ModalRoute<dynamic>? _route;

  bool _unlocked = false;

  void _setPinned(bool value) {
    if (_route case final AppPageRoute route) route.pinned = value;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _setPinned(!_unlocked);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // All pages were replaced, the app may be locked again.
    if (!_unlocked) AuthPage.lock = false;
    super.dispose();
  }

  @override
  void initState() {
    AuthPage.lock = true;
    WidgetsBinding.instance.addObserver(this);
    if(SchedulerBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      auth();
    }
    super.initState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if(state == AppLifecycleState.resumed && AuthPage.lock && mounted && !inProgress) {
      auth();
    }
    super.didChangeAppLifecycleState(state);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: auth,
      child: Scaffold(
        body: BlockingDialogScope(
          child: SizedBox(
            width: MediaQuery.of(context).size.width,
            height: MediaQuery.of(context).size.height,
            child: Center(
              child: SizedBox(
                height: 100,
                child: Column(
                  children: [
                    Icon(
                      Icons.security,
                      size: 40,
                      color: context.colorScheme.secondary,
                    ),
                    const SizedBox(
                      height: 5,
                    ),
                    Text("点击完成身份验证".tl)
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool inProgress = false;

  void auth() async {
    if(inProgress) {
      return;
    }
    inProgress = true;
    bool res;
    try {
      res = await LocalAuthentication().authenticate(localizedReason: "需要身份验证".tl);
    } catch (_) {
      // The platform may be unavailable. Keep the lock and allow another tap.
      return;
    } finally {
      inProgress = false;
    }
    if (res && mounted) {
      _unlocked = true;
      AuthPage.lock = false;
      _setPinned(false);
      if (AuthPage.initial) {
        App.offAll(() => const MainPage());
      } else if (_route!.isCurrent) {
        App.globalBack();
      } else {
        _route!.navigator?.removeRoute(_route!);
      }
    }
  }
}
