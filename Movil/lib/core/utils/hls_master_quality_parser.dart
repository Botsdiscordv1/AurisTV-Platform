import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:auris_core/auris_core.dart';

/// Parsea cualquier manifiesto HLS maestro (`#EXT-X-STREAM-INF`) y devuelve
/// la lista de calidades disponibles como [QualityOption] ordenadas de mayor a
/// menor bitrate.
class HlsMasterQualityParser {
  static final Map<String, List<QualityOption>> _cache = {};

  static Future<List<QualityOption>> parse(
    String masterUrl, {
    Map<String, String> headers = const {},
  }) async {
    if (masterUrl.isEmpty || !masterUrl.toLowerCase().contains('.m3u8')) {
      return const [];
    }
    final cached = _cache[masterUrl];
    if (cached != null) return cached;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final uri = Uri.parse(masterUrl);
      final req = await client.getUrl(uri);
      headers.forEach((k, v) {
        if (v.isNotEmpty) req.headers.set(k, v);
      });
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        debugPrint('[HlsMasterParser] HTTP ${res.statusCode} for $masterUrl');
        return const [];
      }

      final body = await res.transform(utf8.decoder).join();
      if (!body.contains('#EXT-X-STREAM-INF')) {
        debugPrint('[HlsMasterParser] No #EXT-X-STREAM-INF in $masterUrl (len=${body.length})');
        return const [];
      }

      final lines = body
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();

      final options = <QualityOption>[];
      final seenKeys = <String>{};

      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
        if (i + 1 >= lines.length) break;
        final nextLine = lines[i + 1];
        if (nextLine.startsWith('#')) continue;

        final bwMatch = RegExp(r'BANDWIDTH=(\d+)', caseSensitive: false).firstMatch(line);
        final resMatch = RegExp(r'RESOLUTION=(\d+)x(\d+)', caseSensitive: false).firstMatch(line);

        final bandwidth = bwMatch != null ? int.tryParse(bwMatch.group(1)!) : null;
        final height = resMatch != null ? int.tryParse(resMatch.group(2)!) : null;

        final label = height != null
            ? '${height}p'
            : (bandwidth != null ? '${(bandwidth / 1000).round()}k' : 'Auto');
        var key = height != null ? '${height}p' : 'bw_${bandwidth ?? i}';
        if (!seenKeys.add(key)) key = '${key}_$i';

        final resolvedUrl = uri.resolve(nextLine).toString();
        options.add(QualityOption(
          key: key,
          label: label,
          url: resolvedUrl,
          headers: headers,
          bandwidth: bandwidth,
        ));
      }

      options.sort((a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0));
      if (options.length > 1) {
        _cache[masterUrl] = options;
      }
      return options;
    } catch (_) {
      return const [];
    } finally {
      client.close(force: true);
    }
  }
}
