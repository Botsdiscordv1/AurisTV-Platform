import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/net/doh_resolver.dart';
import '../../core/net/doh_transport.dart';
import '../models/content_sports.dart';

/// Fuente de eventos deportivos en vivo de **lacancha.tv**.
///
/// La app de lacancha (`lacancha-1.0.2.apk`) es un shell WebView que carga el
/// sitio `https://lacancha.tv`. Los eventos en vivo NO viven en el APK: se
/// sirven desde el HTML público del home (`/es/en-vivo`), que embebe el
/// catálogo como tarjetas (`hub-card`) renderizadas por Next.js. No requiere
/// clave, login ni servidor propio.
///
/// Cada tarjeta aporta: id (ruta `/es/ver/<id>`), nombre, liga, deporte,
/// miniatura, estado EN VIVO y número de servidores. Los streams concretos
/// (embeds) se resuelven aparte en la fase de reproducción (ver Fase 2).
class LacanchaEventsSource {
  LacanchaEventsSource([Dio? dio])
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
              headers: const {
                'User-Agent':
                    'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
                'Accept-Language': 'es-MX,es;q=0.9',
              },
            ));

  static const String baseUrl = 'https://lacancha.tv';

  /// Home del sitio: es el único que trae las secciones "En vivo ahora" y
  /// "Próximos". La variante `/es/en-vivo` solo lista lo que está en emisión
  /// (y a veces nada), así que se dejó de usar.
  static const String _livePath = '/es';

  final Dio _dio;

  /// Descarga el home de eventos en vivo y los convierte en [ContentSports].
  ///
  /// Devuelve la lista tal cual la sirve lacancha (solo EN VIVO). Si la
  /// petición falla o el HTML cambia de estructura, devuelve lista vacía en
  /// vez de lanzar, para no tumbar el Home.
  Future<List<ContentSports>> fetchLiveEvents() async =>
      (await fetchLiveCatalog()).events;

  /// Igual que [fetchLiveEvents] pero con el estado del intento, para que la UI
  /// pueda distinguir "no hay eventos ahora" de "falló la red" o "el HTML de
  /// lacancha cambió" en vez de mostrar siempre una lista vacía.
  Future<LacanchaLiveCatalog> fetchLiveCatalog() async {
    final fetch = await _getHtml('$baseUrl$_livePath');
    if (fetch.html.isEmpty) {
      return LacanchaLiveCatalog(
        events: const [],
        status: fetch.blocked
            ? LacanchaCatalogStatus.blocked
            : LacanchaCatalogStatus.network,
        viaDoh: fetch.viaDoh,
      );
    }

    final events = parseLiveEventsHtml(fetch.html);
    final dom = _stripScripts(fetch.html);
    // `hub-empty` es la marca explícita del sitio para "no hay eventos en vivo
    // en este momento". Si tampoco hay `hub-card`, cambió el HTML.
    final explicitEmpty = dom.contains('hub-empty');
    final looksLikeCatalog = dom.contains('hub-card');
    final status = events.isNotEmpty
        ? LacanchaCatalogStatus.ok
        : (explicitEmpty || looksLikeCatalog
            ? LacanchaCatalogStatus.empty
            : LacanchaCatalogStatus.htmlChanged);

    return LacanchaLiveCatalog(
      events: events,
      status: status,
      viaDoh: fetch.viaDoh,
    );
  }

  /// GET de una página de lacancha con caída a DoH.
  ///
  /// El DNS del ISP devuelve *Query refused* para los dominios de los embeds en
  /// algunas redes, así que cuando el GET normal falla se resuelve el host por
  /// DoH y se descarga por IP manteniendo SNI/Host (ver `DohTransport`). Solo si
  /// tampoco por ahí hay respuesta se da el intento por fallido.
  Future<_HtmlFetch> _getHtml(
    String url, {
    Map<String, String> headers = const {},
  }) async {
    final uri = Uri.parse(url);
    try {
      final res = await _dio.get<String>(url);
      return _HtmlFetch(html: res.data ?? '');
    } catch (e) {
      debugPrint('[LacanchaEvents] GET $url error: $e');
    }

    final viaDoh = await DohTransport.fetchText(uri, headers: headers);
    if (viaDoh != null && viaDoh.isNotEmpty) {
      debugPrint('[LacanchaEvents] GET $url resuelto por DoH');
      return _HtmlFetch(html: viaDoh, viaDoh: true);
    }

    final blocked = await DohResolver.isBlockedLocally(uri.host);
    return _HtmlFetch(html: '', blocked: blocked);
  }

  /// Parsea el HTML del home de lacancha a [ContentSports].
  ///
  /// Es una función pura (sin red) para poder testearla con un HTML fijo.
  /// Cada tarjeta `hub-card` enlaza a `/es/ver/<id>` y trae su metadata.
  ///
  /// Se recorre por **secciones** (encabezados `hub-sub-title`: "En vivo
  /// ahora", "Próximos", "Canales 24/7") en vez de recortar el documento en
  /// una marca de texto: la posición de "Canales 24/7" cambia entre variantes
  /// del sitio y el recorte se comía los eventos. Los canales 24/7 se
  /// descartan además por dato (su `hub-league` es "24/7 …"), porque algunos
  /// enlazan a `/es/ver/<id>` igual que los eventos.
  static List<ContentSports> parseLiveEventsHtml(String html) {
    // El payload RSC de Next.js (`<script>self.__next_f.push…`) repite estos
    // mismos textos escapados; se quita antes de buscar posiciones.
    final dom = _stripScripts(html);
    final headings = _subHeadings(dom);
    final hasEventSections = headings
        .any((h) => _isLiveHeading(h.title) || _isUpcomingHeading(h.title));

    // Segmentar por posición de cada tarjeta: desde cada `hub-card` que
    // enlaza a `/es/ver/<id>` hasta la siguiente.
    final cards = RegExp(r'class="hub-card"\s+href="/es/ver/(\d+)"')
        .allMatches(dom)
        .toList();

    final events = <ContentSports>[];
    final seen = <String>{};

    for (var i = 0; i < cards.length; i++) {
      final card = cards[i];
      final section = _sectionFor(headings, card.start);

      // Con secciones de eventos solo cuentan "En vivo ahora" y "Próximos"
      // (el hero y la tira de canales quedan fuera). En variantes sin esos
      // encabezados se acepta el documento entero menos la tira de canales.
      if (hasEventSections) {
        if (!_isLiveHeading(section) && !_isUpcomingHeading(section)) continue;
      } else if (_isChannelsHeading(section)) {
        continue;
      }

      final nextStart = i + 1 < cards.length ? cards[i + 1].start : dom.length;
      final block =
          card.end < nextStart ? dom.substring(card.end, nextStart) : '';

      final id = card.group(1)!;
      final title = _firstMatch(block, r'class="hub-name"[^>]*>([^<]+)<');
      if (title == null || title.trim().isEmpty) continue;

      final league = _firstMatch(block, r'class="hub-league"[^>]*>([^<]+)<');
      final leagueText = league != null ? _cleanText(league) : null;
      if (_isAlwaysOnLeague(leagueText)) continue;

      // El mismo evento puede repetirse entre secciones: gana el primero.
      if (!seen.add(id)) continue;

      final sportLabel = _extractSport(block);
      final thumb = _firstMatch(
          block, r'background-image:url\(&quot;(https://[^&]+)&quot;\)');
      final serversText = _firstMatch(block, r'class="hub-servers"[^>]*>([^<]+)');
      final isLive =
          _isLiveHeading(section) || block.contains('class="hub-live"');
      final servers = _parseInt(serversText);

      // Colores de acento del gradiente del fondo (equipo/home-away).
      final colors = _extractColors(block);

      final teams = _splitTeams(title);

      events.add(ContentSports(
        id: id,
        title: _cleanText(title),
        sport: _sportKey(sportLabel),
        sportLabel: sportLabel,
        league: leagueText,
        teams: teams,
        // Los streams concretos se resuelven en la fase de reproducción; aquí
        // dejamos un canal marcador con el id para saber cuántos hay.
        channels: List.generate(
          servers ?? 0,
          (i) => <String, dynamic>{'name': 'Servidor ${i + 1}', 'url': ''},
        ),
        posterUrl: thumb ?? '',
        bannerUrl: thumb ?? '',
        colors: colors,
        viewers: 0,
        isLive: isLive,
        alwaysLive: false,
        status: isLive ? 'EN VIVO' : 'PRÓXIMO',
        source: 'ppv',
      ));
    }

    return events;
  }

  // ---------------------------------------------------------------------------
  // Secciones del home (`hub-sub-title`) y descarte de canales 24/7
  // ---------------------------------------------------------------------------

  /// Quita los `<script>` (payload RSC) para buscar solo en el DOM.
  static String _stripScripts(String html) =>
      html.replaceAll(RegExp(r'<script[^>]*>[\s\S]*?</script>'), '');

  /// Encabezados de sección con la posición donde empieza su contenido.
  static List<_HubHeading> _subHeadings(String dom) => RegExp(
        r'class="hub-sub-title"[^>]*>([^<]{0,80})',
      )
          .allMatches(dom)
          .map((m) => _HubHeading(m.end, _cleanText(m.group(1) ?? '')))
          .toList();

  /// Título de la sección que contiene [offset], o `null` antes de la primera.
  static String? _sectionFor(List<_HubHeading> headings, int offset) {
    String? title;
    for (final heading in headings) {
      if (heading.start > offset) break;
      title = heading.title;
    }
    return title;
  }

  static bool _isLiveHeading(String? title) =>
      title != null && title.toLowerCase().startsWith('en vivo');

  static bool _isUpcomingHeading(String? title) =>
      title != null && title.toLowerCase().contains('ximo');

  static bool _isChannelsHeading(String? title) =>
      title != null && title.toLowerCase().contains('24/7');

  /// Canales siempre activos: su liga es "24/7" o "24/7 channel".
  static bool _isAlwaysOnLeague(String? league) =>
      league != null && league.toLowerCase().contains('24/7');

  // ---------------------------------------------------------------------------
  // Detalle de evento (`/es/ver/<id>`): servidores reales (embed_url)
  // ---------------------------------------------------------------------------

  /// Descarga la página de detalle de un evento y extrae sus servidores.
  ///
  /// La página `/es/ver/<id>` embebe en el payload RSC de Next.js el objeto
  /// del partido con `streams[]` (cada uno con `embed_url`, el iframe del
  /// stream de terceros). Devuelve el [ContentSports] con `channels` reales,
  /// o `null` si falla la red o el HTML no tiene el objeto.
  Future<ContentSports?> fetchEventDetail(String id) async {
    final fetch = await _getHtml('$baseUrl/es/ver/$id');
    if (fetch.html.isEmpty) return null;
    return parseEventDetailHtml(fetch.html, id);
  }

  /// Extrae el objeto de evento del payload RSC de la página de detalle.
  ///
  /// Función pura (sin red) para testear con HTML fijo. El objeto se ancla en
  /// `{"match":…}` (props del componente del partido) y de ahí salen `title`,
  /// `league`, `match.home_team/away_team/kickoff_at/status` y `streams[]`.
  static ContentSports? parseEventDetailHtml(String html, String id) {
    final flight = _concatFlightStrings(html);
    final props = _extractEventProps(flight);
    if (props == null) return null;

    final match = props['match'] is Map
        ? Map<String, dynamic>.from(props['match'] as Map)
        : <String, dynamic>{};
    final rawStreams = props['streams'];
    final streams = rawStreams is List ? rawStreams.whereType<Map>().toList() : <Map>[];

    // Servidores reales: embed_url + el origen del embed (Referer necesario
    // para que el CDN del m3u8 acepte la petición del reproductor). Algunos
    // servidores "extra" no tienen embed y publican el HLS directo en
    // `hlsUrl`: ese manifiesto se reproduce tal cual (y suele traer varias
    // calidades), así que se usa como `url` cuando no hay embed.
    final channels = streams.map((s) {
      final embedUrl = s['embed_url']?.toString() ?? '';
      final hlsUrl = s['hlsUrl']?.toString() ?? '';
      final directUrl = embedUrl.isNotEmpty ? embedUrl : hlsUrl;
      return <String, dynamic>{
        'name': s['embed_name']?.toString() ??
            s['channel']?['name']?.toString() ??
            'Servidor',
        'url': directUrl,
        'embed_url': embedUrl,
        'hls_url': hlsUrl,
        'referer': _originOf(embedUrl),
      };
    }).toList();

    final homeTeam = match['home_team']?.toString();
    final awayTeam = match['away_team']?.toString();
    final title = props['title']?.toString() ??
        ((homeTeam != null && awayTeam != null) ? '$homeTeam vs. $awayTeam' : null);
    final league = props['league']?.toString() ?? match['competition']?.toString();
    final isLive = match['status']?.toString() == 'live';

    return ContentSports(
      id: id,
      title: title ?? 'Evento deportivo',
      sportLabel: league,
      league: league,
      teams: [
        if (homeTeam != null) homeTeam,
        if (awayTeam != null) awayTeam,
      ],
      channels: channels,
      posterUrl: '',
      bannerUrl: '',
      viewers: 0,
      isLive: isLive,
      alwaysLive: false,
      status: isLive ? 'EN VIVO' : 'PRÓXIMO',
      startsAt: match['kickoff_at']?.toString(),
      source: 'ppv',
    );
  }

  /// Concatena los strings del flight data de Next.js (`self.__next_f.push`)
  /// en un solo texto, des escapando los caracteres de cadena JS.
  static String _concatFlightStrings(String html) {
    const marker = 'self.__next_f.push([1,"';
    final out = StringBuffer();
    var idx = html.indexOf(marker);
    while (idx != -1) {
      var i = idx + marker.length;
      final chunk = StringBuffer();
      while (i < html.length) {
        final c = html[i];
        if (c == '\\' && i + 1 < html.length) {
          chunk.write(c);
          chunk.write(html[i + 1]);
          i += 2;
          continue;
        }
        if (c == '"') break; // fin del string JS
        chunk.write(c);
        i++;
      }
      out.write(_unescapeJs(chunk.toString()));
      idx = html.indexOf(marker, i);
    }
    return out.toString();
  }

  /// Des-escapa un string JS (`\"`, `\\`, `\n`, `\u00xx`, …) una sola vez.
  static String _unescapeJs(String s) {
    final b = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (c != '\\' || i + 1 >= s.length) {
        b.write(c);
        continue;
      }
      final n = s[++i];
      switch (n) {
        case 'n':
          b.write('\n');
          break;
        case 'r':
          b.write('\r');
          break;
        case 't':
          b.write('\t');
          break;
        case 'b':
          b.write('\b');
          break;
        case 'f':
          b.write('\f');
          break;
        case 'u':
          if (i + 4 < s.length) {
            final code = int.tryParse(s.substring(i + 1, i + 5), radix: 16);
            if (code != null) {
              b.writeCharCode(code);
              i += 4;
              break;
            }
          }
          b.write(n);
          break;
        default:
          b.write(n); // \" \\ \/ etc.
      }
    }
    return b.toString();
  }

  /// Localiza el objeto `{"match":…}` en el flight data y lo devuelve parseado.
  static Map<String, dynamic>? _extractEventProps(String flight) {
    const anchor = '{"match":';
    final start = flight.indexOf(anchor);
    if (start < 0) return null;
    final obj = _balancedSubstring(flight, start, '{', '}');
    if (obj == null) return null;
    try {
      final decoded = jsonDecode(obj);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Subcadena balanceada respetando strings y escapes desde `start`.
  static String? _balancedSubstring(String s, int start, String open, String close) {
    var depth = 0;
    var inStr = false;
    var esc = false;
    for (var i = start; i < s.length; i++) {
      final c = s[i];
      if (inStr) {
        if (esc) {
          esc = false;
        } else if (c == '\\') {
          esc = true;
        } else if (c == '"') {
          inStr = false;
        }
        continue;
      }
      if (c == '"') {
        inStr = true;
      } else if (c == open) {
        depth++;
      } else if (c == close) {
        depth--;
        if (depth == 0) return s.substring(start, i + 1);
      }
    }
    return null;
  }

  /// Origen (esquema+host[+puerto]) de una URL, para usar como Referer.
  static String _originOf(String url) {
    try {
      final u = Uri.parse(url);
      return u.origin;
    } catch (_) {
      return '';
    }
  }

  static String? _firstMatch(String input, String pattern) {
    final m = RegExp(pattern).firstMatch(input);
    return m?.group(1);
  }

  /// El bloque `hub-sport` contiene un `<svg>…</svg>` seguido del label.
  static String? _extractSport(String block) {
    final m = RegExp(r'class="hub-sport"[^>]*>(.*?)</span>', dotAll: true)
        .firstMatch(block);
    if (m == null) return null;
    final inner = m.group(1)!;
    // Quitar el SVG y quedarse con el texto final.
    final text = inner.replaceAll(RegExp(r'<svg.*?</svg>', dotAll: true), '');
    final cleaned = _cleanText(text);
    return cleaned.isEmpty ? null : cleaned;
  }

  /// Extrae los colores `#rrggbb` del gradiente de fondo de la tarjeta.
  static List<String>? _extractColors(String block) {
    final matches =
        RegExp(r'linear-gradient\(135deg,\s*(#[0-9a-fA-F]{6}),\s*(#[0-9a-fA-F]{6})\)')
            .firstMatch(block);
    if (matches == null) return null;
    return [matches.group(1)!, matches.group(2)!];
  }

  /// "A vs. B" -> ["A", "B"]. Si no hay "vs", devuelve lista vacía.
  static List<String> _splitTeams(String title) {
    final parts = title.split(RegExp(r'\s+vs\.?\s+', caseSensitive: false));
    if (parts.length >= 2) {
      return [parts[0].trim(), parts.sublist(1).join(' vs ').trim()];
    }
    return const [];
  }

  /// Etiqueta visible -> key normalizada ('futbol', 'basket', …).
  static String? _sportKey(String? label) {
    if (label == null) return null;
    final l = label.toLowerCase();
    if (l.contains('futbol') || l.contains('fútbol') || l.contains('soccer')) {
      return 'futbol';
    }
    if (l.contains('basket')) return 'basket';
    if (l.contains('nfl') || l.contains('fútbol am') || l.contains('american')) {
      return 'nfl';
    }
    if (l.contains('beisbol') || l.contains('béisbol') || l.contains('mlb')) {
      return 'beisbol';
    }
    if (l.contains('hockey') || l.contains('nhl')) return 'hockey';
    if (l.contains('tenis')) return 'tenis';
    return l;
  }

  static int? _parseInt(String? raw) {
    if (raw == null) return null;
    final m = RegExp(r'(\d+)').firstMatch(raw);
    return m != null ? int.tryParse(m.group(1)!) : null;
  }

  /// Normaliza entidades HTML, comentarios y espacios sobrantes del texto.
  static String _cleanText(String s) {
    return s
        .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '')
        .replaceAll('&quot;', '"')
        .replaceAll('&#x27;', "'")
        .replaceAll('&amp;', '&')
        .replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
}

/// Encabezado de sección del home de lacancha y posición de su contenido.
class _HubHeading {
  const _HubHeading(this.start, this.title);

  /// Índice (en el HTML sin `<script>`) donde empieza el contenido.
  final int start;

  /// Texto visible del encabezado ("En vivo ahora", "Próximos", …).
  final String title;
}

/// Resultado interno de una descarga de lacancha.
class _HtmlFetch {
  const _HtmlFetch({
    required this.html,
    this.viaDoh = false,
    this.blocked = false,
  });

  final String html;

  /// La descarga solo salió adelante resolviendo el host por DoH.
  final bool viaDoh;

  /// El DNS del sistema falla pero DoH sí resuelve: bloqueo del ISP.
  final bool blocked;
}

/// Estado del catálogo de eventos en vivo.
enum LacanchaCatalogStatus {
  /// Catálogo con eventos.
  ok,

  /// Página correcta, pero sin eventos ahora mismo.
  empty,

  /// La página llegó pero ya no tiene la estructura esperada (`hub-card`).
  htmlChanged,

  /// El DNS del ISP no resuelve lacancha, aunque por DoH sí existe.
  blocked,

  /// Sin red / error de transporte.
  network,
}

/// Catálogo + estado del intento, para que el Home pueda avisar en vez de
/// mostrar una lista vacía sin explicación.
class LacanchaLiveCatalog {
  const LacanchaLiveCatalog({
    required this.events,
    required this.status,
    this.viaDoh = false,
  });

  const LacanchaLiveCatalog.empty()
      : events = const [],
        status = LacanchaCatalogStatus.empty,
        viaDoh = false;

  final List<ContentSports> events;
  final LacanchaCatalogStatus status;

  /// La última descarga necesitó DoH (el DNS del ISP estaba bloqueando).
  final bool viaDoh;

  bool get isEmpty => events.isEmpty;

  /// Mensaje para la UI; `null` cuando no hay nada que avisar.
  String? get notice {
    switch (status) {
      case LacanchaCatalogStatus.ok:
        return null;
      case LacanchaCatalogStatus.empty:
        return 'No hay eventos en vivo ahora mismo.';
      case LacanchaCatalogStatus.htmlChanged:
        return 'El catálogo de lacancha cambió de formato: no se pudieron leer los eventos.';
      case LacanchaCatalogStatus.blocked:
        return 'Tu proveedor de internet está bloqueando lacancha.tv (DNS). Se intentó por DNS seguro sin éxito.';
      case LacanchaCatalogStatus.network:
        return 'No se pudo conectar con lacancha.tv. Revisa la conexión y reintenta.';
    }
  }

  /// Aviso solo para los casos que requieren acción del usuario/equipo
  /// (`empty` se muestra como texto informativo, sin botón de reintento).
  bool get isProblem =>
      status == LacanchaCatalogStatus.htmlChanged ||
      status == LacanchaCatalogStatus.blocked ||
      status == LacanchaCatalogStatus.network;
}
