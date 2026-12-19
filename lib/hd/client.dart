import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart';

const mib = 1024 * 1024;

class HdCancel {
  bool stopped = false;
  SecureSocket? socket;
  void cancel() {
    stopped = true;
    socket?.destroy();
  }

  void check() {
    if (stopped) throw const HdError('已取消');
  }
}

class HdError implements Exception {
  final String message;
  const HdError(this.message);
  @override
  String toString() => message;
}

Future<Digest> hashBytes(Uint8List data) =>
    Isolate.run(() => sha256.convert(data));

class HdClient {
  final InternetAddress address;
  final int port;
  final Uint8List ticket;
  HdClient._(this.address, this.port, this.ticket);

  factory HdClient.parse(String text) {
    final parts = text.trim().split(':');
    if (parts.length != 3 ||
        !RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(parts.last)) {
      throw const HdError('配对码格式不正确');
    }
    final ip = InternetAddress.tryParse(parts.first);
    final port = int.tryParse(parts[1]) ?? 0;
    if (ip == null || ip.address != parts.first || port < 1 || port > 65535) {
      throw const HdError('地址无效');
    }
    final allowed = switch (ip.rawAddress) {
      [10, _, _, _] ||
      [192, 168, _, _] ||
      [172, >= 16 && <= 31, _, _] ||
      [127, 0, 0, 1] =>
        true,
      _ => false,
    };
    if (!allowed) throw const HdError('仅允许局域网 IPv4 地址');
    return HdClient._(ip, port, base64Url.decode('${parts.last}='));
  }

  bool _pinned(X509Certificate cert) {
    final hash = sha256.convert(cert.der).bytes;
    for (int i = 0; i < 16; i++) {
      if (hash[i] != ticket[i]) return false;
    }
    return true;
  }

  Future<void> ping(HdCancel cancel) async {
    await exchange(Uint8List(0), cancel);
  }

  Future<Uint8List> exchange(Uint8List png, HdCancel cancel) async {
    cancel.check();
    if (png.length > 24 * mib) throw const HdError('单页超过 24 MiB');
    final digest = await hashBytes(png);
    cancel.check();
    final socket = await SecureSocket.connect(address, port,
        context: SecurityContext(withTrustedRoots: false),
        onBadCertificate: _pinned,
        timeout: const Duration(seconds: 5));
    cancel.socket = socket;
    final timer = Timer(const Duration(seconds: 65), socket.destroy);
    try {
      cancel.check();
      if (socket.peerCertificate == null || !_pinned(socket.peerCertificate!)) {
        throw const HdError('电脑证书不匹配');
      }
      final header = Uint8List(56)
        ..setAll(0, ascii.encode('PHD1'))
        ..setRange(4, 20, ticket, 16)
        ..setAll(24, digest.bytes);
      ByteData.sublistView(header).setUint32(20, png.length);
      socket.add(header);
      if (png.isNotEmpty) socket.add(png);
      await socket.flush();
      final response = Uint8List(36);
      int count = 0, received = 0;
      Uint8List? output;
      await for (final chunk in socket) {
        cancel.check();
        final n = (36 - count).clamp(0, chunk.length);
        response.setRange(count, count + n, chunk);
        count += n;
        if (count < 36) continue;
        if (output == null) {
          final size = ByteData.sublistView(response).getUint32(0);
          if (size > 96 * mib || (size == 0) != png.isEmpty) {
            throw const HdError('回传长度异常');
          }
          output = Uint8List(size);
        }
        if (received + chunk.length - n > output.length) {
          throw const HdError('回传过长');
        }
        output.setRange(received, received + chunk.length - n, chunk, n);
        received += chunk.length - n;
        if (received == output.length) break;
      }
      if (output == null || received != output.length) {
        throw const HdError('配对失败或回传中断');
      }
      if (await hashBytes(output) != Digest(response.sublist(4))) {
        throw const HdError('回传校验失败');
      }
      cancel.check();
      return output;
    } finally {
      timer.cancel();
      socket.destroy();
      cancel.socket = null;
    }
  }

  Future<Uint8List> enhance(Uint8List original, HdCancel cancel) async {
    if (original.length > 24 * mib) throw const HdError('单页超过 24 MiB');
    final buffer = await ui.ImmutableBuffer.fromUint8List(original);
    late int w, h;
    late Uint8List bytes;
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        w = descriptor.width;
        h = descriptor.height;
        if (w > 4096 || h > 4096 || w * h > 6000000) {
          throw const HdError('单页超过 600 万像素或单边 4096');
        }
        final codec = await descriptor.instantiateCodec();
        try {
          if (codec.frameCount != 1) throw const HdError('仅支持静态图');
          final image = (await codec.getNextFrame()).image;
          try {
            bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!
                .buffer
                .asUint8List();
          } finally {
            image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } on HdError {
      rethrow;
    } catch (_) {
      throw const HdError('图片损坏或解码失败');
    } finally {
      buffer.dispose();
    }
    final result = await exchange(bytes, cancel);
    final returned = await ui.ImmutableBuffer.fromUint8List(result);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(returned);
      try {
        if (descriptor.width != w * 2 || descriptor.height != h * 2) {
          throw const HdError('回传尺寸不符');
        }
        final codec = await descriptor.instantiateCodec(targetWidth: 32);
        try {
          (await codec.getNextFrame()).image.dispose();
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      returned.dispose();
    }
    return result;
  }
}
