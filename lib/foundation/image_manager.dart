import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:html/parser.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_loader/image_recombine.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/file_type.dart';

import '../base.dart';
import '../network/eh_network/eh_main_network.dart';
import '../network/hitomi_network/image.dart';
import '../network/jm_network/jm_network.dart';
import '../network/jm_network/headers.dart';
import '../network/res.dart';

class BadRequestException {
  final String message;

  const BadRequestException(this.message);

  @override
  String toString() => message;
}

class ImageManager {
  static ImageManager? cache;

  ///用于标记正在加载的项目, 避免出现多个异步函数加载同一张图片
  static Map<String, DownloadProgress> loadingItems = {};

  /// Image cache manager for reader and download manager
  factory ImageManager() => cache ??= ImageManager._create();

  static bool get haveTask => loadingItems.isNotEmpty;

  static void clearTasks() {
    loadingItems.clear();
  }

  ImageManager._create();

  final dio = logDio(BaseOptions())
    ..interceptors.add(CookieManagerSql(SingleInstanceCookieJar.instance!));

  int ehgtLoading = 0;

  static String ehCoverUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && uri.host == 's.exhentai.org'
        ? uri.replace(host: 'ehgt.org').toString()
        : url;
  }

  static bool isEhSite(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty &&
        uri.origin == EhNetwork().ehBaseUrl;
  }

  // Only a source hook for this image can establish an origin for its
  // credentials. A cached thumbnail header has no such binding.
  static Map<String, dynamic> _imageHeaders(
      String target, Map<Object?, Object?>? headers, {String? original}) {
    final result = Map<String, dynamic>.from(headers ?? const {});
    final from = original == null ? null : Uri.tryParse(original);
    final to = Uri.tryParse(target);
    if (from == null || to == null ||
        (from.scheme != 'https' && from.scheme != 'http') ||
        from.host.isEmpty || from.scheme != to.scheme ||
        from.host != to.host || from.port != to.port) {
      result.removeWhere((name, _) =>
          name.toLowerCase() == 'cookie' ||
          name.toLowerCase() == 'authorization');
    }
    return result;
  }

  Stream<DownloadProgress> _receive(Response<ResponseBody> response,
      CachingFile file, String url, BytesBuilder data,
      {bool writeChunks = true}) async* {
    final expected = int.tryParse(response.headers.value('content-length') ?? '');
    await for (final chunk in response.data!.stream) {
      if (writeChunks) await file.writeBytes(chunk);
      data.add(chunk);
      final event = DownloadProgress.receiving(
          data.length, expected, url, file.file.path);
      loadingItems[file.key] = event;
      yield event;
    }
  }

  // The last network chunk can arrive before response processing and before
  // the buffer has been written. Only a closed cache entry is ready to use.
  Future<DownloadProgress> _publish(
      CachingFile file, String url, Uint8List data, String? ext) async {
    await file.close();
    if (ext != null) CacheManager().setType(file.key, ext);
    return DownloadProgress(
        data.length, data.length, url, file.file.path, data, ext);
  }

  /// 获取图片, 适用于没有任何限制的图片链接
  Stream<DownloadProgress> getImage(final String url,
      [Map<String, String>? headers]) async* {
    await wait(url);
    CachingFile? caching;
    bool limited = false;

    try {
      final key = url;
      var cache = await CacheManager().findCache(key);
      if (cache != null) {
        yield DownloadProgress(
            1, 1, url, cache, null, CacheManager().getType(key));
        loadingItems.remove(url);
        return;
      }

      final cachingFile = await CacheManager().openWrite(key);
      caching = cachingFile;
      final savePath = cachingFile.file.path;
      yield DownloadProgress.receiving(0, 100, url, savePath);
      final realUrl = ehCoverUrl(url);
      if (Uri.tryParse(realUrl)?.host == "ehgt.org") {
        while (ehgtLoading > 2) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
        ehgtLoading++;
        limited = true;
      }
      final requestHeaders = _imageHeaders(realUrl, headers);
      if (isEhSite(realUrl) && EhNetwork().cookiesStr.isNotEmpty) {
        requestHeaders['Cookie'] = EhNetwork().cookiesStr;
      }
      requestHeaders["User-Agent"] ??= webUA;
      requestHeaders["Connection"] = "Keep-Alive";
      var dioRes = await dio.get<ResponseBody>(realUrl,
          options: Options(
              responseType: ResponseType.stream, headers: requestHeaders));
      if (dioRes.data == null) {
        throw Exception("Empty Data");
      }
      final imageData = BytesBuilder(copy: false);
      yield* _receive(dioRes, cachingFile, url, imageData);
      final ready = await _publish(
          cachingFile, url, imageData.takeBytes(), getExt(dioRes));
      caching = null;
      yield ready;
    } catch (e, s) {
      log("$e\n$s", "Network", LogLevel.error);
      if (e is DioException && e.type == DioExceptionType.badResponse) {
        var statusCode = e.response?.statusCode;
        if (statusCode != null && statusCode >= 400 && statusCode < 500) {
          throw BadRequestException(e.message.toString());
        }
      }
      rethrow;
    } finally {
      await caching?.cancel();
      if (limited) {
        ehgtLoading--;
      }
      loadingItems.remove(url);
    }
  }

  Stream<DownloadProgress> getEhImageNew(
      final Gallery gallery, final int page) async* {
    final galleryLink = gallery.link;
    final cacheKey = "$galleryLink$page";
    final gid = getGalleryId(galleryLink);

    // check whether this image is loading
    await wait(cacheKey);

    CachingFile? caching;

    try {
      final key = cacheKey;
      var cache = await CacheManager().findCache(key);
      if (cache != null) {
        yield DownloadProgress(
            1, 1, key, cache, null, CacheManager().getType(key));
        loadingItems.remove(key);
        return;
      }

      final cachingFile = await CacheManager().openWrite(key);
      caching = cachingFile;
      final savePath = cachingFile.file.path;
      yield DownloadProgress.receiving(0, 100, key, savePath);

      final options = BaseOptions(
          followRedirects: true,
          connectTimeout: const Duration(seconds: 8),
          receiveTimeout: const Duration(seconds: 20),
          headers: {"user-agent": webUA});

      var dio = logDio(options);

      // Get imgKey
      final readerLink =
          (await EhNetwork().getReaderLink(galleryLink, page)).data;

      Future<void> getShowKey() async {
        while (gallery.auth!["showKey"] == "loading") {
          await Future.delayed(const Duration(milliseconds: 100));
        }
        if (gallery.auth!["showKey"] != null ||
            gallery.auth!["mpvKey"] != null) {
          return;
        }
        gallery.auth!["showKey"] = "loading";
        try {
          var res = await EhNetwork().request(readerLink);

          var html = parse(res.data);
          var script = html
              .querySelectorAll("script")
              .firstWhereOrNull((element) => element.text.contains("showkey"));
          if (script != null) {
            var match = RegExp(r'showkey="(.*?)"').firstMatch(script.text);
            final showKey = match!.group(1)!;
            gallery.auth!["showKey"] = showKey;
          } else {
            final script = html
                .querySelectorAll("script")
                .firstWhereOrNull((element) => element.text.contains("mpvkey"))
                ?.text;
            if (script == null) {
              throw Exception("Failed to get showKey or mpvkey");
            }
            var mpvKey = script
                .split(";")
                .firstWhere((element) => element.contains("mpvkey"));
            gallery.auth!["mpvKey"] = mpvKey.removeAllBlank
                .replaceFirst("varmpvkey=", "")
                .replaceAll('"', "");
            var imageListScript = script
                .split(";")
                .firstWhere((element) => element.contains("imagelist"))
                .removeAllBlank
                .replaceFirst("varimagelist=", "");
            gallery.auth!["imgKey"] =
                jsonDecode(imageListScript).map((e) => e["k"]).join(",");
            gallery.auth!.remove("showKey");
          }
        } catch (e) {
          gallery.auth!.remove("showKey");
          rethrow;
        }
      }

      await getShowKey();
      assert(
          gallery.auth?["showKey"] != null || gallery.auth?["mpvKey"] != null);

      yield DownloadProgress.receiving(0, 100, cacheKey, savePath);

      var imgKey = readerLink.split('/')[4];
      final data = BytesBuilder(copy: false);

      Stream<DownloadProgress> readPage(String image) async* {
        if (image.isEmpty) throw "empty url";
        data.clear();
        cachingFile.reset();
        final response = await dio.get<ResponseBody>(image,
            options: Options(responseType: ResponseType.stream, headers: {
              if (isEhSite(image)) 'cookie': EhNetwork().cookiesStr,
            }));
        if (response.headers.value("content-type")?.startsWith("text/html") ==
            true) {
          throw ImageExceedError();
        }
        yield* _receive(response, cachingFile, cacheKey, data);
        if (data.isEmpty) throw const FormatException("Empty image response");
      }

      if (gallery.auth?["mpvKey"] != null) {
        Future<(String image, String nl)> getImageFromApi([String? nl]) async {
          Res<String>? apiRes = await EhNetwork().apiRequest({
            "gid": int.parse(gid),
            "imgkey": gallery.auth!["imgKey"]!.split(',')[page - 1],
            "method": "imagedispatch",
            "page": page,
            "mpvkey": gallery.auth!["mpvKey"],
            if (nl != null) "nl": nl
          });
          var apiJson = const JsonDecoder().convert(apiRes.data);
          return (apiJson["i"].toString(), apiJson["s"].toString());
        }

        var (image, nl) = await getImageFromApi();
        int retryTimes = 0;
        while (true) {
          try {
            yield* readPage(image);
            break;
          } catch (e) {
            retryTimes++;
            if (retryTimes == 4) {
              throw "Failed to load image.\nMaximum number of retries reached.";
            }
            (image, nl) = await getImageFromApi(nl);
          }
        }
      } else {
        Future<(String, String, String?)> getImageFromApi() async {
          // get image url through api
          Res<String>? apiRes = await EhNetwork().apiRequest({
            "gid": int.parse(gid),
            "imgkey": imgKey,
            "method": "showpage",
            "page": page,
            "showkey": gallery.auth!["showKey"]
          });

          if (apiRes.error && apiRes.errorMessage!.contains("handshake")) {
            throw "Failed to make api request.\n"
                "This may be due to too frequent requests.\n"
                "Try to wait for some time and retry.";
          }

          var apiJson = const JsonDecoder().convert(apiRes.data);

          var i6 = apiJson["i6"] as String;

          RegExp regex = RegExp(r"nl\('(.+?)'\)");
          var nl = regex.firstMatch(i6)?.group(1);

          var originImage = i6.split("<a href=\"").last.split("\">").first;

          var image = apiJson["i3"] as String;

          image = image.substring(
              image.indexOf("src=\"") + 5, image.indexOf("\" style"));

          return (image, originImage, nl);
        }

        Future<(String, String, String?)> getImageFromHtml() async {
          var res = await EhNetwork().request(readerLink);
          if (res.error) {
            throw res.errorMessage ?? "error";
          } else {
            var document = parse(res.data);
            var image =
                document.querySelector("div#i3 > a > img")?.attributes["src"];
            var nl = document
                .querySelector("div#i6 > div > a#loadfail")
                ?.attributes["onclick"]
                ?.split('\'')
                .firstWhereOrNull((element) => element.contains('-'));
            var originImage = document
                    .querySelectorAll("div#i6 > div > a")
                    .firstWhereOrNull(
                        (element) => element.text.contains("original"))
                    ?.attributes["href"] ??
                "";
            return (image ?? "", originImage, nl);
          }
        }

        String image, originImage;
        String? nl;

        try {
          (image, originImage, nl) = await getImageFromApi();
        } catch (e) {
          (image, originImage, nl) = await getImageFromHtml();
        }

        if (image.contains("509.gif")) {
          throw ImageExceedError();
        }

        if (appdata.settings[29] == "1" && originImage.isURL) {
          image = originImage;
        }

        int retryTimes = 0;
        while (true) {
          try {
            yield* readPage(image);
            break;
          } catch (e) {
            retryTimes++;
            if (retryTimes == 4) {
              throw "Failed to load image.\nMaximum number of retries reached.";
            }
            if (nl == null) {
              rethrow;
            }
            var (newImage, newNl) = await EhNetwork().getImageLinkWithNL(
                getGalleryId(galleryLink), imgKey, page, nl);
            image = newImage;
            if (newNl != null) {
              nl = newNl;
            }
          }
        }
      }

      final result = data.takeBytes();
      final ext = detectFileType(result).ext.replaceFirst('.', '');
      final ready = await _publish(cachingFile, cacheKey, result, ext);
      caching = null;
      yield ready;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Network", "$e\n$s");
      if (e is DioException && e.type == DioExceptionType.badResponse) {
        var statusCode = e.response?.statusCode;
        if (statusCode != null && statusCode >= 400 && statusCode < 500) {
          throw BadRequestException(e.message.toString());
        }
      }
      rethrow;
    } finally {
      await caching?.cancel();
      loadingItems.remove(cacheKey);
    }
  }

  ///为Hitomi设计的图片加载函数
  ///
  /// 使用hash标识图片
  Stream<DownloadProgress> getHitomiImage(
      HitomiFile image, String galleryId) async* {
    await wait(image.hash);
    CachingFile? caching;

    try {
      final key = image.hash;
      var cache = await CacheManager().findCache(key);
      if (cache != null) {
        yield DownloadProgress(
            1, 1, key, cache, null, CacheManager().getType(key));
        loadingItems.remove(key);
        return;
      }

      final cachingFile = await CacheManager().openWrite(key);
      caching = cachingFile;
      final savePath = cachingFile.file.path;
      yield DownloadProgress.receiving(0, 100, key, savePath);

      final gg = GG();
      var url = await gg.urlFromUrlFromHash(galleryId, image, 'webp', null);
      int l;
      for (l = url.length - 1; l >= 0; l--) {
        if (url[l] == '.') {
          break;
        }
      }
      var dio = logDio();
      dio.options.headers = {
        "User-Agent": webUA,
        "Referer": "https://hitomi.la/reader/$galleryId.html"
      };

      var res = await dio.get<ResponseBody>(url,
          options: Options(responseType: ResponseType.stream));
      final data = BytesBuilder(copy: false);
      yield* _receive(res, cachingFile, url, data);
      final ready = await _publish(cachingFile, url, data.takeBytes(), getExt(res));
      caching = null;
      yield ready;
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.badResponse) {
        var statusCode = e.response?.statusCode;
        if (statusCode != null && statusCode >= 400 && statusCode < 500) {
          throw BadRequestException(e.message.toString());
        }
      }
      rethrow;
    } finally {
      await caching?.cancel();
      loadingItems.remove(image.hash);
    }
  }

  ///获取禁漫图片, 如果缓存中没有, 则尝试下载
  Stream<DownloadProgress> getJmImage(String url, Map<String, String>? headers,
      {required String epsId,
      required String scrambleId,
      required String bookId}) async* {
    bookId = bookId.replaceAll(RegExp(r"\..+"), "");
    final urlWithoutParam = url.replaceAll(RegExp(r"\?.+"), "");
    await wait(urlWithoutParam);
    CachingFile? caching;

    try {
      final key = urlWithoutParam;
      var cache = await CacheManager().findCache(key);
      if (cache != null) {
        yield DownloadProgress(1, 1, url, cache);
        loadingItems.remove(url);
        return;
      }

      final cachingFile = await CacheManager().openWrite(key);
      caching = cachingFile;
      final savePath = cachingFile.file.path;
      yield DownloadProgress.receiving(0, 1, url, savePath);

      var dio = logDio();

      var received = BytesBuilder(copy: false);
      final res = await dio.get<ResponseBody>(url,
          options: Options(
              responseType: ResponseType.stream, headers: getImgHeaders()));
      // JM pages are rearranged before writing.
      yield* _receive(res, cachingFile, url, received, writeChunks: false);
      var bytes = received.takeBytes();
      final progress = DownloadProgress.receiving(
          bytes.length, (bytes.length / 0.75).toInt(), url, savePath);
      loadingItems[key] = progress;
      yield progress;
      if (url.split('.').last != "gif") {
        bytes = await JmRecombine.recombineImage(
            bytes, epsId, scrambleId, bookId);
      }
      await cachingFile.writeBytes(bytes);
      final ready = await _publish(cachingFile, url, bytes, getExt(res));
      caching = null;
      yield ready;
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.badResponse) {
        var statusCode = e.response?.statusCode;
        if (statusCode != null && statusCode >= 400 && statusCode < 500) {
          throw BadRequestException(e.message.toString());
        }
      }
      rethrow;
    } finally {
      await caching?.cancel();
      loadingItems.remove(urlWithoutParam);
    }
  }

  static String customImageKey(
          String sourceKey, String comicId, String epId, String url) =>
      jsonEncode([sourceKey, comicId, epId, url]);

  Stream<DownloadProgress> getCustomImage(
          String url, String comicId, String epId, String sourceKey) =>
      _customImage(url, sourceKey, page: (comicId, epId));

  Stream<DownloadProgress> getCustomThumbnail(
          String url, String sourceKey, [Map<String, String>? headers]) =>
      _customImage(url, sourceKey, headers: headers);

  Stream<DownloadProgress> _customImage(String url, String sourceKey,
      {(String, String)? page, Map<String, String>? headers}) async* {
    final cacheKey = page == null
        ? '$sourceKey$url'
        : customImageKey(sourceKey, page.$1, page.$2, url);
    await wait(cacheKey);
    CachingFile? caching;
    try {
      final cache = await CacheManager().findCache(cacheKey);
      if (cache != null) {
        yield DownloadProgress(1, 1, cacheKey, cache);
        return;
      }

      final source = ComicSource.find(sourceKey) ??
          (throw "Unknown Comic Source $sourceKey");
      final config = (page == null
              ? source.getThumbnailLoadingConfig?.call(url)
              : source.getImageLoadingConfig?.call(url, page.$1, page.$2)) ??
          {};
      final String target = config['url'] ?? url;
      final requestHeaders = _imageHeaders(target, config['headers'] ?? headers,
          original: config['headers'] == null ? null : url);
      caching = await CacheManager().openWrite(cacheKey);
      final res = await dio.request<ResponseBody>(target,
          data: config['data'],
          options: Options(
              method: config['method'] ?? 'GET',
              headers: requestHeaders.isEmpty ? {'user-agent': webUA} : requestHeaders,
              responseType: ResponseType.stream));

      final imageData = BytesBuilder(copy: false);
      final transform = config['onResponse'] as JSInvokable?;
      yield* _receive(res, caching, url, imageData, writeChunks: transform == null);
      var result = imageData.takeBytes();
      if (transform != null) {
        final data = transform(result);
        if (data is! Uint8List) {
          throw "Invalid Config: onImageLoad.onResponse return invalid type\n"
              "Expected: Uint8List(ArrayBuffer)\n"
              "Got: ${data.runtimeType}";
        }
        result = data;
        await caching.writeBytes(result);
      }
      final ready = await _publish(
          caching, url, result, page == null ? null : getExt(res));
      caching = null;
      yield ready;
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.badResponse) {
        var statusCode = e.response?.statusCode;
        if (statusCode != null && statusCode >= 400 && statusCode < 500) {
          throw BadRequestException(e.message.toString());
        }
      }
      rethrow;
    } finally {
      await caching?.cancel();
      loadingItems.remove(cacheKey);
    }
  }

  /// Wait until no other request is loading [cacheKey], then reserve it.
  ///
  /// The caller must remove the key from [loadingItems] when it is done.
  Future<void> wait(String cacheKey) async {
    // about 15 seconds
    for (int i = 0; i < 150 && loadingItems[cacheKey] != null; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    // Reserved without a gap, otherwise two waiting requests would both start.
    loadingItems[cacheKey] = DownloadProgress.receiving(0, 1, cacheKey, "");
  }

  Future<File?> getFile(String key) async {
    var cache = await CacheManager().findCache(key);
    if (cache != null) {
      return File(cache);
    }
    return null;
  }

  Future<void> clear() async {
    await CacheManager().clear();
  }

  Future<bool> find(String key) async {
    return await CacheManager().findCache(key) != null;
  }

  Future<void> delete(String key) async {
    await CacheManager().delete(key);
  }

  String? getExt(Response res) {
    String? ext;
    var url = res.realUri.toString();
    var contentType =
        (res.headers["Content-Type"] ?? res.headers["content-type"])?[0];
    if (contentType != null) {
      ext = switch (contentType) {
        "image/jpeg" => "jpg",
        "image/png" => "png",
        "image/gif" => "gif",
        "image/webp" => "webp",
        _ => null
      };
    }
    ext ??= url.split('.').last;
    if (!["jpg", "jpeg", "png", "gif", "webp"].contains(ext)) {
      ext = "jpg";
      LogManager.addLog(
          LogLevel.warning,
          "ImageManager",
          "Unknown image extension: \n"
              "Content-Type: $contentType\n"
              "URL: $url");
    }
    return ext;
  }
}

class DownloadProgress {
  final int currentBytes;
  final int expectedBytes;
  final String url;
  final String savePath;
  final Uint8List? data;
  final String? ext;
  final bool finished;

  /// A local file, a cache hit, or a response published by the cache.
  const DownloadProgress(
      this.currentBytes, this.expectedBytes, this.url, this.savePath,
      [this.data, this.ext])
      : assert(currentBytes == expectedBytes),
        finished = true;

  /// Content-Length is only an estimate. Keep the progress bar below its
  /// endpoint until the image is ready, even when the estimate is too small.
  const DownloadProgress.receiving(
      this.currentBytes, int? expected, this.url, this.savePath)
      : expectedBytes = expected != null && expected > currentBytes
            ? expected
            : currentBytes + 1,
        finished = false,
        data = null,
        ext = null;

  File getFile() => File(savePath);
}

class ImageExceedError extends Error {
  @override
  String toString() => "Maximum image loading limit reached.";
}
