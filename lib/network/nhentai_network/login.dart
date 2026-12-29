import 'dart:io' as io;

import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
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

  if(App.isDesktop && (await DesktopWebview.isAvailable())){
    var webview = DesktopWebview(
      initialUrl: "${NhentaiNetwork().baseUrl}/login/?next=/",
      onClose: finish,
      onTitleChange: (title, controller) async{
        if (finished) return;
        if(title == "nhentai.net")  return;
        if (!title.contains("Login") && !title.contains("Register") && title.contains("nhentai")) {
          var ua = controller.userAgent;
          if(ua != null){
            appdata.implicitData[3] = ua;
            appdata.writeImplicitData();
          }
          var cookies = await controller.getCookies("${NhentaiNetwork().baseUrl}/");
          if (finished) return;
          List<io.Cookie> cookiesList = [];
          cookies.forEach((key, value) {
            var cookie = io.Cookie(key, value);
            if(key == "sessionid" || key == "XSRF-TOKEN"){
              NhentaiNetwork().logged = true;
            }
            cookie.domain = ".nhentai.net";
            if (key != "cf_clearance") {
              cookiesList.add(cookie);
            }
          });
          NhentaiNetwork().cookieJar!.saveFromResponse(
              Uri.parse(NhentaiNetwork().baseUrl), cookiesList);
          finish();
          controller.close();
        }
      },
    );
    webview.open();
  } else if(App.isMobile) {
    await App.globalTo(() => AppWebview(
      initialUrl: "${NhentaiNetwork().baseUrl}/login/?next=/",
      singlePage: true,
      onTitleChange: (title, controller) async{
        if (!title.contains("Login") && !title.contains("Register") && title.contains("nhentai")) {
          var ua = await controller.getUA();
          if(ua != null){
            appdata.implicitData[3] = ua;
            appdata.writeImplicitData();
          }
          var cookies = await controller.getCookies("${NhentaiNetwork().baseUrl}/") ?? {};
          if (finished) return;
          List<io.Cookie> cookiesList = [];
          cookies.forEach((key, value) {
            var cookie = io.Cookie(key, value);
            if(key == "sessionid" || key == "XSRF-TOKEN"){
              NhentaiNetwork().logged = true;
            }
            cookie.domain = ".nhentai.net";
            if (key != "cf_clearance") {
              cookiesList.add(cookie);
            }
          });
          NhentaiNetwork().cookieJar!.saveFromResponse(
              Uri.parse(NhentaiNetwork().baseUrl), cookiesList);
          finish();
          App.globalBack();
        }
      },
    ));
    finish();
  } else {
    finish();
    showToast(message: "当前设备不支持".tl);
  }
}
