import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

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
/// - Si el embed no se puede resolver, se abre en el navegador: el embed del
///   watch solo reproduce streams (`<video>`/HLS), no páginas HTML.
void launchSportsChannel(BuildContext context, ContentSports event, Map<String, dynamic> channel) {
  final embedUrl = channel['embed_url']?.toString().trim() ?? '';
  final directUrl = channel['url']?.toString().trim() ?? '';

  if (embedUrl.isNotEmpty) {
    _playResolved(context, event, embedUrl);
    return;
  }
  if (directUrl.isNotEmpty) {
    _openWatch(context, event, url: directUrl, headers: null);
    return;
  }
  debugPrint('[sportsLauncher] canal sin URL reproducible: ${channel['name']}');
}

Future<void> _playResolved(BuildContext context, ContentSports event, String embedUrl) async {
  final resolved = await resolveLacanchaStream(context, embedUrl);
  if (resolved != null) {
    _openWatch(
      context,
      event,
      url: resolved.m3u8,
      headers: {'Referer': resolved.referer, 'User-Agent': _kBrowserUa},
    );
    return;
  }
  // Sin m3u8 no hay stream para el embed: el HTML se abre fuera de la app.
  final uri = Uri.tryParse(embedUrl);
  if (uri == null) {
    debugPrint('[sportsLauncher] embed inválido: $embedUrl');
    return;
  }
  debugPrint('[sportsLauncher] resolución fallida, abriendo embed externo: $embedUrl');
  launchUrl(uri, mode: LaunchMode.externalApplication).catchError((e) {
    debugPrint('[sportsLauncher] no se pudo abrir $embedUrl: $e');
    return false;
  });
}

void _openWatch(
  BuildContext context,
  ContentSports event, {
  required String url,
  required Map<String, String>? headers,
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
    },
  );
  context.push(uri.toString());
}
