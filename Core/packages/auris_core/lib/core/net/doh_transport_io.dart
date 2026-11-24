import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';

import 'doh_resolver.dart';

/// Descarga por IP resuelta vía DoH cuando el DNS del sistema falla.
///
/// Se conecta al IP que devuelve [DohResolver] y hace el handshake TLS con el
/// hostname real (`SecureSocket.secure(host:)`), así el certificado y el SNI
/// siguen siendo válidos aunque el DNS local esté bloqueado.
class DohTransport {
  DohTransport._();

  static Future<String?> fetchText(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (uri.scheme != 'https') return null;
    final ips = await DohResolver.resolve(uri.host);
    if (ips == null || ips.isEmpty) return null;

    final port = uri.hasPort ? uri.port : 443;
    for (final ip in ips) {
      Socket? raw;
      SecureSocket? secure;
      try {
        raw = await Socket.connect(ip, port, timeout: timeout);
        secure = await SecureSocket.secure(raw, host: uri.host);
        final path = uri.path.isEmpty ? '/' : uri.path;
        final target = uri.hasQuery ? '$path?${uri.query}' : path;
        final req = StringBuffer()
          ..write('GET $target HTTP/1.1\r\n')
          ..write('Host: ${uri.host}\r\n')
          ..write('Connection: close\r\n')
          ..write('Accept-Encoding: gzip\r\n');
        headers.forEach((k, v) => req.write('$k: $v\r\n'));
        req.write('\r\n');
        secure.write(req.toString());

        final bytes = <int>[];
        await for (final chunk in secure.timeout(timeout)) {
          bytes.addAll(chunk);
        }
        final text = _decode(bytes);
        if (text != null) return text;
      } catch (_) {
        // Prueba el siguiente IP; si no hay más, se devuelve null.
      } finally {
        try {
          secure?.destroy();
        } catch (_) {}
        try {
          raw?.destroy();
        } catch (_) {}
      }
    }
    return null;
  }

  static String? _decode(List<int> bytes) {
    if (bytes.isEmpty) return null;
    final headerEnd = _indexOf(bytes, const [13, 10, 13, 10]);
    if (headerEnd < 0) return null;
    final head = latin1.decode(bytes.sublist(0, headerEnd));
    final body = bytes.sublist(headerEnd + 4);
    final lines = head.split('\r\n');
    if (lines.isEmpty) return null;
    final status = int.tryParse(lines.first.split(' ').elementAtOrNull(1) ?? '');
    if (status == null || status < 200 || status >= 400) return null;

    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final i = line.indexOf(':');
      if (i <= 0) continue;
      headers[line.substring(0, i).trim().toLowerCase()] =
          line.substring(i + 1).trim();
    }

    var payload = body;
    if ((headers['transfer-encoding'] ?? '').toLowerCase().contains('chunked')) {
      final dechunked = _dechunk(body);
      if (dechunked == null) return null;
      payload = dechunked;
    }
    if ((headers['content-encoding'] ?? '').toLowerCase().contains('gzip')) {
      try {
        payload = gzip.decode(payload);
      } catch (_) {
        return null;
      }
    }
    return utf8.decode(payload, allowMalformed: true);
  }

  static List<int>? _dechunk(List<int> body) {
    final out = <int>[];
    var i = 0;
    while (i < body.length) {
      var lineEnd = _indexOf(body, const [13, 10], start: i);
      if (lineEnd < 0) return null;
      final sizeText = latin1
          .decode(body.sublist(i, lineEnd))
          .split(';')
          .first
          .trim();
      final size = int.tryParse(sizeText, radix: 16);
      if (size == null) return null;
      i = lineEnd + 2;
      if (size == 0) return out;
      if (i + size > body.length) return null;
      out.addAll(body.sublist(i, i + size));
      i += size + 2; // CRLF del chunk
    }
    return out;
  }

  static int _indexOf(List<int> data, List<int> pattern, {int start = 0}) {
    if (pattern.isEmpty) return -1;
    for (var i = start; i + pattern.length <= data.length; i++) {
      var match = true;
      for (var j = 0; j < pattern.length; j++) {
        if (data[i + j] != pattern[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }
}
