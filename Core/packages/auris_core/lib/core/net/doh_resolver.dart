import 'dart:async';

import 'package:dio/dio.dart';

/// Resolución DNS por HTTPS (DoH) para hosts que el DNS del ISP bloquea.
///
/// Algunos proveedores (y routers domésticos) devuelven *Query refused* para los
/// dominios de los embeds deportivos, así que el host deja de resolver aunque
/// el sitio esté vivo. Antes de dar un canal por caído se consulta DoH a
/// Cloudflare/Google: si ahí resuelve, el problema es del DNS local y se puede
/// intentar la descarga por IP (ver `DohTransport`).
///
/// Solo depende de `dio`, así que funciona igual en móvil, TV y Web (en Web la
/// consulta puede quedar bloqueada por CORS; se trata como "sin datos").
class DohResolver {
  DohResolver._();

  static const Duration _cacheTtl = Duration(minutes: 10);
  static const Duration _timeout = Duration(seconds: 4);

  static const List<String> _endpoints = [
    'https://cloudflare-dns.com/dns-query',
    'https://dns.google/resolve',
  ];

  static final Map<String, _CacheEntry> _cache = {};
  static final Dio _dio = Dio(BaseOptions(
    connectTimeout: _timeout,
    receiveTimeout: _timeout,
    // Las respuestas JSON de DoH no necesitan seguir redirecciones raras.
    followRedirects: true,
  ));

  /// IPs públicas de [host] según DoH, o `null` si no resuelve / no hay red.
  ///
  /// El resultado se cachea: el resolutor se consulta una vez por host y TTL.
  static Future<List<String>?> resolve(String host) async {
    if (host.isEmpty) return null;
    final cached = _cache[host];
    if (cached != null && !cached.isExpired) return cached.ips;

    for (final endpoint in _endpoints) {
      final ips = await _query(endpoint, host);
      if (ips != null && ips.isNotEmpty) {
        _cache[host] = _CacheEntry(ips);
        return ips;
      }
    }
    return null;
  }

  /// `true` si el host resuelve por DoH pero no por el DNS del sistema, que es
  /// el patrón de un bloqueo del proveedor. Sin datos devuelve `false` para no
  /// culpar al ISP sin pruebas.
  static Future<bool> isBlockedLocally(String host) async {
    final ips = await resolve(host);
    return ips != null && ips.isNotEmpty;
  }

  static Future<List<String>?> _query(String endpoint, String host) async {
    try {
      final res = await _dio
          .get<dynamic>(
            endpoint,
            queryParameters: {'name': host, 'type': 'A'},
            options: Options(headers: {'accept': 'application/dns-json'}),
          )
          .timeout(_timeout);
      final data = res.data;
      if (data is! Map) return null;
      final answers = data['Answer'];
      if (answers is! List) return null;
      final ips = <String>[];
      for (final answer in answers) {
        if (answer is! Map) continue;
        if (answer['type'] != 1) continue;
        final ip = answer['data']?.toString() ?? '';
        if (ip.isNotEmpty && !ips.contains(ip)) ips.add(ip);
      }
      return ips;
    } catch (_) {
      return null;
    }
  }

  /// Solo para tests: vacía la caché.
  static void clearCache() => _cache.clear();
}

class _CacheEntry {
  _CacheEntry(this.ips) : _at = DateTime.now();

  final List<String> ips;
  final DateTime _at;

  bool get isExpired => DateTime.now().difference(_at) > DohResolver._cacheTtl;
}
