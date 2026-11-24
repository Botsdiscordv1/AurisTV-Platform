import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'package:auris_core/auris_core.dart';

import 'lacancha_stream_resolver.dart';

const String _kBrowserUa =
    'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

/// Implementación de [sportsChannelLauncherProvider] para Android (Móvil).
///
/// - Evento lacancha (`embed_url`): resuelve el m3u8 con un WebView oculto y
///   lo abre en el watch embebido (`isLive`, headers con el Referer del embed).
/// - Evento con stream directo (backend 3003, `url` ya jugable): lo abre
///   directo en el watch.
/// - Si el embed no se puede resolver, se abre **dentro de la app** en
///   `LiveEmbedScreen` (WebView con el HTML del embed), en vez de mandar al
///   navegador externo: el embed del watch solo reproduce streams
///   (`<video>`/HLS), no páginas HTML.
void launchSportsChannel(BuildContext context, ContentSports event, Map<String, dynamic> channel) {
  final embedUrl = channel['embed_url']?.toString().trim() ?? '';
  final directUrl = channel['url']?.toString().trim() ?? '';
  final referer = channel['referer']?.toString().trim() ?? '';

  if (embedUrl.isNotEmpty) {
    _playResolved(context, event, embedUrl, referer: referer);
    return;
  }
  if (directUrl.isNotEmpty) {
    _openWatch(context, event, url: directUrl, headers: null);
    return;
  }
  debugPrint('[sportsLauncher] canal sin URL reproducible: ${channel['name']}');
}

Future<void> _playResolved(
  BuildContext context,
  ContentSports event,
  String embedUrl, {
  String referer = '',
}) async {
  final resolved = await resolveLacanchaStream(context, embedUrl);
  if (!context.mounted) return;
  if (resolved != null) {
    _openWatch(
      context,
      event,
      url: resolved.m3u8,
      headers: {'Referer': resolved.referer, 'User-Agent': _kBrowserUa},
      variants: resolved.variants,
      canSeek: resolved.canSeek,
    );
    return;
  }
  if (!context.mounted) return;
  // Sin m3u8 el HTML del embed se reproduce igualmente dentro de la app.
  debugPrint('[sportsLauncher] sin m3u8, abriendo embed in-app: $embedUrl');
  final uri = Uri(
    path: '/live-embed',
    queryParameters: {
      'url': embedUrl,
      if (event.title.isNotEmpty) 'title': event.title,
      if (referer.isNotEmpty) 'referer': referer,
    },
  );
  context.push(uri.toString());
}

void _openWatch(
  BuildContext context,
  ContentSports event, {
  required String url,
  required Map<String, String>? headers,
  List<LacanchaVariant> variants = const <LacanchaVariant>[],
  bool canSeek = false,
}) {
  final contentId = M3uParser.stableId(url);
  final uri = Uri(
    path: '/watch/$contentId',
    queryParameters: {
      // Rama direct-play del extractor: la URL llega tal cual al motor.
      'source': 'live',
      'url': url,
      'category': 'movie',
      'title': event.title,
      'isLive': '1',
      'skipResume': '1',
      if (event.posterUrl.isNotEmpty) 'posterUrl': event.posterUrl,
      if (event.bannerUrl.isNotEmpty) 'bannerUrl': event.bannerUrl,
      if (headers != null) 'headers': jsonEncode(headers),
      // Variantes del manifiesto maestro ya extraídas por el resolvedor: el
      // menú de calidad del watch las usa tal cual (sin volver a descargarlas).
      if (variants.isNotEmpty)
        'variants': jsonEncode([
          for (final v in variants)
            {
              'key': v.label,
              'label': v.label,
              'url': v.uri,
              'height': v.height,
              'bandwidth': v.bandwidth,
            },
        ]),
      // Solo si la playlist guarda segmentos detrás del directo.
      'seekable': canSeek ? '1' : '0',
    },
  );
  context.push(uri.toString());
}
