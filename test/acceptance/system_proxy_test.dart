import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/http_client.dart';

import 'sync_harness.dart';

void main() {
  test('iOS reads enabled, host and port from the same system dictionary', () {
    final delegate = File('ios/Runner/AppDelegate.swift').readAsStringSync();
    expect(delegate.contains('CFNetworkCopySystemProxySettings()?.takeRetainedValue()'),
        isTrue);
    expect(delegate.contains('enabled.boolValue'), isTrue);
    for (final entry in {
      'Enable': 'NSNumber',
      'Proxy': 'String',
      'Port': 'NSNumber',
    }.entries) {
      expect(delegate, contains(
          'proxySettings.object(forKey: kCFNetworkProxiesHTTP${entry.key}) as? ${entry.value}'));
    }
  });

  test('manual system proxy accepts host names and rejects malformed values',
      () async {
    await initTestApp();
    appdata.settings[58] = '0';
    appdata.settings[8] = '0';
    const channel = MethodChannel('com.github.pacalini.pica_comic/proxy');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const accepted = [
      'proxy.example:8080',
      '127.0.0.1:8888',
      'localhost:80',
      '[::1]:1234',
    ];
    for (final value in [
      ...accepted, 'bad:0', 'bad:65536', 'bad:80;DIRECT', 'bad/path:80',
      'bad name:80', 'user@host:80', 'a..b:80', '[12:3]:80', 'No Proxy', '',
    ]) {
      messenger.setMockMethodCallHandler(channel, (_) async => value);
      expect(await getProxy(), accepted.contains(value) ? value : null,
          reason: value);
    }
  }, skip: Platform.isLinux);
}
