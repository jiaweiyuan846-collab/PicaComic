import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/app_build_in_favorites.dart';
import 'package:pica_comic/comic_source/built_in/jm.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/res.dart';

class _Jm extends JmNetwork {
  _Jm(this.replies) : super.create();

  final List<Res<dynamic>> replies;
  final calls = <String>[];

  @override
  String get baseUrl => 'https://example.invalid';

  @override
  Future<Res<dynamic>> post(String url, String data) async {
    calls.add(data);
    return replies.removeAt(0);
  }
}

class _Missing extends JmNetwork {
  _Missing() : super.create();

  @override
  String get baseUrl => 'https://example.invalid';

  @override
  Future<Res<dynamic>> get(String url,
          {Map<String, String>? header,
          CacheExpiredTime expiredTime = CacheExpiredTime.long,
          bool isRetry = false}) async =>
      const Res.error('Empty data');
}

void main() {
  const added = Res({'type': 'add'});
  const removed = Res({'type': 'del'});
  const failed = Res.error('offline');

  test('failed move must not report a successful add', () async {
    final client = _Jm([added, failed]);
    final result = await client.favorite('1', '2');
    expect(result.errorMessage, 'offline');
  });

  test('failed second toggle does not report a successful removal', () async {
    final client = _Jm([added, failed]);
    final result = await client.favorite('1', null);
    expect(result.errorMessage, 'offline');
  });

  test('failed second add stops before moving to a folder', () async {
    final client = _Jm([removed, failed, added]);
    final result = await client.favorite('1', '2');
    expect(result.errorMessage, 'offline');
    expect(client.calls, hasLength(2));
  });

  test('a completed add or removal returns the final state', () async {
    expect((await _Jm([removed, added]).favorite('1', '0')).data, isTrue);
    expect((await _Jm([added, removed]).favorite('1', null)).data, isFalse);
  });

  test('folder names are sent as a single form value', () async {
    final client = _Jm([const Res(true)]);
    await client.createFolder('A+B & test');
    final fields = Uri.splitQueryString(client.calls.single);
    expect(fields['folder_name'], 'A+B & test');
  });

  test('nonexistent JM books are returned as a request error', () async {
    final result = await _Missing().getComicInfo('1');
    expect(result.error, isTrue);
  });

  test('automatic endpoint selection finishes when all probes fail', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    appdata.settings[85] = 'one.invalid,two.invalid';
    final picked = await JmNetwork.create()
        .selectDomain()
        .timeout(const Duration(seconds: 2));
    expect(picked, isNull);
  });

  test('both source callbacks remove a JM favorite with one toggle', () async {
    final previous = JmNetwork.cache;
    addTearDown(() => JmNetwork.cache = previous);
    for (final data in [jm.favoriteData!, jmFavorites]) {
      final client = _Jm([removed, added]);
      JmNetwork.cache = client;
      final result = await data.addOrDelFavorite!('1', '0', false);
      expect(result.error, isFalse);
      expect(result.data, isFalse);
      expect(client.calls, hasLength(1));
    }
  });

  for (final folder in <String?>[null, '0']) {
    test('unrecognized favorite result stops before toggling again ($folder)',
        () async {
      final client = _Jm([const Res({'type': 'unknown'}), added]);
      final result = await client.favorite('1', folder);
      expect(result.error, isTrue);
      expect(client.calls, hasLength(1));
    });
  }
}
