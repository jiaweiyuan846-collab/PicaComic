import 'dart:async' show Future;
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:pica_comic/network/download.dart';

class FileImageProvider extends ImageProvider<FileImageProvider> {

  /// Image provider for downloaded comic
  const FileImageProvider(this.id, this.ep, this.index, {this.fallback});

  final String id;

  final int ep;

  final int index;

  final Future<Uint8List> Function()? fallback;

  @override
  Future<FileImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<FileImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(FileImageProvider key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode: decode),
      scale: 1.0,
      debugLabel: key.toString(),
    );
  }

  Future<Codec> _loadAsync(
      FileImageProvider key, {
        required ImageDecoderCallback decode,
      }) async {
    Object? localError;
    StackTrace? localStack;
    try {
      final candidate = await DownloadManager().getImageAsync(id, ep, index);
      final int lengthInBytes = await candidate.length();
      if (lengthInBytes > 0) {
        final buffer = await ImmutableBuffer.fromFilePath(candidate.path);
        return await decode(buffer);
      }
      localError =
          StateError('$candidate is empty and cannot be loaded as an image.');
    } catch (e, s) {
      localError = e;
      localStack = s;
    }
    if (fallback != null) {
      try {
        final bytes = await fallback!();
        return await decode(await ImmutableBuffer.fromUint8List(bytes));
      } catch (_) {
        PaintingBinding.instance.imageCache.evict(key);
        rethrow;
      }
    }
    PaintingBinding.instance.imageCache.evict(key);
    if (localStack != null) {
      Error.throwWithStackTrace(localError, localStack);
    }
    throw localError;
  }

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) {
      return false;
    }
    return other is FileImageProvider
        && other.id == id
        && other.ep == ep
        && other.index == index;
  }

  @override
  int get hashCode => Object.hash("FileImageProvider", id, ep, index);

  @override
  String toString() => 'FileImageProvider $id $ep $index';
}
