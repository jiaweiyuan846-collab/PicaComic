import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:uuid/uuid.dart';

/// Only a confirmation in the current EH login may authorize an unlock.
/// The queue contains a fingerprint, never the member number or cookies.
/// The local generation is outside the backup, and outlives a normal restart.
class EhArchiveApproval {
  static File get _generation => File('${App.dataPath}/eh_archive_generation');

  static final revoked = ValueNotifier<int>(0);
  static bool _invalid = false;

  static Future<void> waitForSwap() async {
    while (SessionGate.isSwapping) {
      final done = Completer<void>();
      void listener() {
        SessionGate.restored.removeListener(listener);
        done.complete();
      }
      SessionGate.restored.addListener(listener);
      await done.future;
    }
  }

  static void revoke() {
    _invalid = true;
    try {
      final file = _generation;
      if (file.existsSync()) file.deleteSync();
    } finally {
      revoked.value++;
    }
  }

  static String? _member(Uri uri, CookieJarSql jar) {
    final ids = jar
        .loadForRequest(uri)
        .where((c) => c.name == 'ipb_member_id')
        .map((c) => c.value)
        .toSet();
    if (ids.length != 1 || ids.single.isEmpty || ids.single == '0') return null;
    return ids.single;
  }

  static String? _activeMember() {
    final jar = SingleInstanceCookieJar.instance;
    if (ComicSource.find('ehentai')?.isLogin != true || jar == null) return null;
    final active = Uri.https(
        appdata.settings[20] == '0' ? 'e-hentai.org' : 'exhentai.org', '/');
    return _member(active, jar);
  }

  // Never trust the cached UI name or fixed 'ok' profile flag.
  static String? _currentMember(String? endpoint) {
    if (SessionGate.isSwapping || endpoint == null) return null;
    try {
      final jar = SingleInstanceCookieJar.instance;
      final target = Uri.tryParse(endpoint);
      if (jar == null || target == null || target.host.isEmpty) return null;
      final id = _activeMember();
      return id != null && id == _member(target, jar) ? id : null;
    } catch (_) {
      return null;
    }
  }

  static String _digest(List<Object> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();

  static Map<String, dynamic>? _login(String id) {
    if (_invalid || !_generation.existsSync()) return null;
    final data = jsonDecode(_generation.readAsStringSync());
    if (data is! Map<String, dynamic>) return null;
    final nonce = data['generation'];
    if (nonce is! String || data['owner'] != _digest([nonce, id])) return null;
    return data;
  }

  // A queue can be absent during a sync, then come back from an older export.
  // Revoke the installation's generation independently of the visible queue.
  static void reconcileLogin() {
    if (SessionGate.isSwapping || !_generation.existsSync()) return;
    try {
      final id = _activeMember();
      if (id != null && _login(id) != null) return;
    } catch (_) {
      // An older file without an owner cannot establish identity.
    }
    try {
      revoke();
    } on FileSystemException {
      // Keep every approval disabled even on a read-only volume.
    }
  }

  /// Bind displayed prices to the person who fetched them. Even a cookie
  /// replacement that left the profile object untouched invalidates the dialog.
  static bool Function() watchMember(String? endpoint) {
    final member = _currentMember(endpoint);
    return () => member != null && member == _currentMember(endpoint);
  }

  static String? _fingerprint(String? endpoint, int type,
      {bool issue = false}) {
    if (type != 1 && type != 2) return null;
    final id = _currentMember(endpoint);
    if (id == null) return null;
    try {
      if (issue) reconcileLogin();
      var login = _login(id);
      if (login == null) {
        if (!issue) return null;
        final nonce = const Uuid().v4();
        login = {'generation': nonce, 'owner': _digest([nonce, id])};
        _generation.replaceWithStringSync(jsonEncode(login));
        _invalid = false;
      }
      return _digest([login['generation'], id, endpoint!, type]);
    } catch (_) {
      // No durable approval when the session database or generation is unreadable.
      return null;
    }
  }

  static String? confirm(String? endpoint, int type) =>
      _fingerprint(endpoint, type, issue: true);

  static bool matches(String? approval, String? endpoint, int type) =>
      approval != null && approval == _fingerprint(endpoint, type);
}
