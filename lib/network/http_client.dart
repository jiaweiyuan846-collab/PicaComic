import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/tools/extensions.dart';
import '../base.dart';
import '../foundation/app.dart';

/// 获取系统设置中的代理。
Future<String?> getProxy() async{
  if(appdata.settings[58] == "1"){
    final file = File("${App.dataPath}/rule.json");
    var json = const JsonDecoder().convert(file.readAsStringSync());
    return "${InternetAddress.loopbackIPv4.address}:${json["port"]}";
  }

  //手动设置的代理
  if(appdata.settings[8].removeAllBlank=="") return null;
  if(appdata.settings[8]!="0")  return appdata.settings[8];
  //对于安卓, 将获取WIFI设置中的代理

  String res;
  if(!App.isLinux) {
    const channel = MethodChannel("com.github.pacalini.pica_comic/proxy");
    try {
      res = await channel.invokeMethod("getProxy");
    }
    catch(e){
      return null;
    }
  }else{
    res = "No Proxy";
  }
  if(res == "No Proxy") return null;
  //windows上部分代理工具会将代理设置为http=127.0.0.1:8888;https=127.0.0.1:8888;ftp=127.0.0.1:7890的形式
  //下面的代码从中提取正确的代理地址
  if(res.contains("https")){
    var proxies = res.split(";");
    for (String proxy in proxies) {
      proxy = proxy.removeAllBlank;
      if (proxy.startsWith('https=')) {
        res = proxy.substring(6);
        break;
      }
    }
  }
  // A system HTTP proxy may use a DNS name, IPv4 or bracketed IPv6.
  // Accept exactly one endpoint, never additional proxy directives.
  final match = RegExp(r'^([a-zA-Z0-9.-]+|\[[0-9a-fA-F:.]+\]):(\d{1,5})$')
      .firstMatch(res);
  if (match == null) return null;
  final port = int.parse(match[2]!);
  if (port < 1 || port > 65535) return null;
  final host = match[1]!;
  if (host.startsWith('[')) {
    final ip = InternetAddress.tryParse(host.substring(1, host.length - 1));
    return ip?.type == InternetAddressType.IPv6 ? res : null;
  }
  if (RegExp(r'^[0-9.]+$').hasMatch(host)) {
    return InternetAddress.tryParse(host) != null ? res : null;
  }
  final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
  if (host.length > 253 || !host.split('.').every(label.hasMatch)) return null;
  return res;
}

ProxyHttpOverrides? proxyHttpOverrides;

///获取代理设置并应用
Future<void> setNetworkProxy() async{
  //Image加载使用的是Image.network()和CachedNetworkImage(), 均使用flutter内置http进行网络请求
  var proxy = await getProxy();

  if(proxy != null) {
    proxy = "PROXY $proxy;";
  }

  if(proxyHttpOverrides == null){
    proxyHttpOverrides = ProxyHttpOverrides(proxy);
    HttpOverrides.global = proxyHttpOverrides;
    Log.info("Network", "Set Proxy $proxy");
  } else if(proxyHttpOverrides!.proxy != proxy) {
    proxyHttpOverrides!.proxy = proxy;
    Log.info("Network", "Set Proxy $proxy");
  }
}

void setProxy(String? proxy){
  if(proxy != null) {
    proxy = "PROXY $proxy;";
  }
  var proxyHttpOverrides = ProxyHttpOverrides(proxy);
  HttpOverrides.global = proxyHttpOverrides;
}

class ProxyHttpOverrides extends HttpOverrides {
  String? proxy;
  ProxyHttpOverrides(this.proxy);

  String? get proxyStr => proxy?.replaceAll("PROXY", "").replaceAll(" ", "").replaceAll(";", "");

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionTimeout = const Duration(seconds: 5);
    client.findProxy = (uri) => proxy??"DIRECT";
    client.idleTimeout = const Duration(seconds: 100);
    client.badCertificateCallback = (X509Certificate cert, String host, int port){
      if(host.contains("cdn"))  return true;
      final ipv4RegExp = RegExp(
          r'^((25[0-5]|2[0-4]\d|[0-1]?\d?\d)(\.(25[0-5]|2[0-4]\d|[0-1]?\d?\d)){3})$');
      if(ipv4RegExp.hasMatch(host)){
        // 允许ip访问
        return true;
      }
      return false;
    };
    return client;
  }
}