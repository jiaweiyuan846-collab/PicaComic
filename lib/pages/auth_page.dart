import 'package:flutter/scheduler.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/app_page_route.dart';
import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';
import 'package:pica_comic/pages/main_page.dart';
import 'package:pica_comic/tools/translations.dart';

class AuthPage extends StatefulWidget {
  const AuthPage({super.key, this.lockRoute, this.previousFocus});

  final FocusNode? previousFocus;

  final AppPageRoute<dynamic>? lockRoute;

  static bool lock = false;

  static bool initial = true;

  /// Lock the app above everything that is open. Tasks that finish meanwhile
  /// may close their own pages, but not this one, even if it was not built yet
  /// because the app is in the background.
  static void show() {
    if (lock) return;
    Navigator.of(App.globalContext!).push(prepareLock(atStartup: false));
  }

  static AppPageRoute<dynamic> prepareLock({required bool atStartup}) {
    initial = atStartup;
    lock = true;
    // Keep a pinned route for tasks that pop their own dialog. The actual
    // lock must survive even a replacement of the entire navigation stack.
    final route = AppPageRoute<dynamic>(
      builder: (_) => const PopScope(canPop: false, child: SizedBox.expand()),
      pinned: true,
      enableIOSGesture: false,
    );
    OverlayWidget.lockScreen.value = AuthPage(
      key: UniqueKey(),
      lockRoute: route,
      previousFocus: atStartup ? null : FocusManager.instance.primaryFocus,
    );
    return route;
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
    _route = widget.lockRoute ?? ModalRoute.of(context);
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
      if (widget.lockRoute != null) OverlayWidget.lockScreen.value = null;
      if (AuthPage.initial) {
        App.offAll(() => const MainPage());
      } else if (widget.lockRoute != null) {
        final route = widget.lockRoute!;
        if (route.isActive) route.navigator!.removeRoute(route);
        // ExcludeFocus releases the reader's keyboard listener while locked.
        // Wait for it to rebuild, and never focus a page opened underneath.
        final focus = widget.previousFocus;
        if (focus != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final owner = focus.context;
            if (!AuthPage.lock && owner != null && owner.mounted &&
                focus.canRequestFocus && ModalRoute.isCurrentOf(owner) == true) {
              focus.requestFocus();
            }
          });
        }
      } else if (_route!.isCurrent) {
        App.globalBack();
      } else {
        _route!.navigator?.removeRoute(_route!);
      }
    }
  }
}
