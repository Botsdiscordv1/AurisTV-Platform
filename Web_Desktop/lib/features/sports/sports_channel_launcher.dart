import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'package:auris_core/auris_core.dart';

/// Implementación de [sportsChannelLauncherProvider] para Web / Desktop.
///
/// En navegador no se puede inyectar JS en un iframe de otro origen (política
/// mismo-origen), así que el resolvedor de m3u8 no puede ejecutarse. Antes el
/// embed se abría en una pestaña nueva; ahora se monta **dentro de la app** en
/// `/live-embed` (un `<iframe>` real en Web). En escritorio, donde no hay
/// iframe, esa pantalla ofrece abrirlo fuera.
void launchSportsChannel(
    BuildContext context, ContentSports event, Map<String, dynamic> channel) {
  final embedUrl = channel['embed_url']?.toString().trim() ?? '';
  final directUrl = channel['url']?.toString().trim() ?? '';
  final url = embedUrl.isNotEmpty ? embedUrl : directUrl;

  if (url.isEmpty) {
    debugPrint(
        '[sportsLauncher] canal sin URL reproducible: ${channel['name']}');
    return;
  }

  final uri = Uri.tryParse(url);
  if (uri == null) {
    debugPrint('[sportsLauncher] URL inválida: $url');
    return;
  }

  // Un m3u8/directo se puede abrir en el watch; una página de embed va al
  // reproductor de iframe in-app.
  final isEmbedPage = embedUrl.isNotEmpty;
  if (!isEmbedPage) {
    context.push(
      Uri(
        path: '/watch',
        queryParameters: {
          'url': url,
          'source': 'live',
          'category': 'movie',
          'title': event.title,
          'isLive': '1',
          'skipResume': '1',
        },
      ).toString(),
    );
    return;
  }

  context.push(
    Uri(
      path: '/live-embed',
      queryParameters: {
        'url': url,
        if (event.title.isNotEmpty) 'title': event.title,
      },
    ).toString(),
  );
}
