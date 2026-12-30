import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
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

  static void revoke() {
    final file = _generation;
    if (file.existsSync()) file.deleteSync();
  }

  static String? _member(Uri uri, CookieJarSql jar) {
    final ids = jar.loadForRequest(uri)
        .where((c) => c.name == 'ipb_member_id')
        .map((c) => c.value)
        .toSet();
    if (ids.length != 1 || ids.single.isEmpty || ids.single == '0') return null;
    return ids.single;
  }

  // Never trust the cached UI name, the fixed 'ok' profile flag, or the
  // identity of the Dart singleton. Check the actual destination as well.
  static String? _fingerprint(String? endpoint, int type, {bool issue = false}) {
    if (SessionGate.isSwapping || type == 0 || endpoint == null) return null;
    try {
      final source = ComicSource.find('ehentai');
      final jar = SingleInstanceCookieJar.instance;
      final target = Uri.tryParse(endpoint);
      if (source?.isLogin != true || jar == null ||
          target == null || target.host.isEmpty) return null;
      final active = Uri.https(appdata.settings[20] == '0'
          ? 'e-hentai.org'
          : 'exhentai.org', '/');
      final id = _member(active, jar);
      if (id == null || id != _member(target, jar)) return null;
      final file = _generation;
      if (!file.existsSync()) {
        if (!issue) return null;
        file.replaceWithStringSync(const Uuid().v4());
      }
      final generation = file.readAsStringSync();
      if (generation.length != 36) return null;
      final record = jsonEncode([generation, id, endpoint, type]);
      return sha256.convert(utf8.encode(record)).toString();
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
