import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:auris_core/data/models/content_sports.dart';
import '../../features/player/presentation/player_screen.dart';

/// Utilidades senior para URLs ultra-limpias, encriptadas, comprimidas y estilo Crunchyroll.
class UrlUtils {
  /// Señal global: cada apertura del player la incrementa. Las pantallas con
  /// tráiler inline (content) la escuchan para pausar aunque el player no
  /// abra por su propio _openPlayer (mini, control remoto, notificaciones).
  static final ValueNotifier<int> playerOpenedTick = ValueNotifier<int>(0);

  /// Guarda la última URI y el último `extra` de ficha de contenido visitada antes de entrar al reproductor.
  /// Permite que al dar atrás desde el reproductor (incluso habiendo navegado por
  /// múltiples episodios) se retorne de forma limpia y directa a la ficha conservando sus datos y fuentes.
  static String? lastContentUri;
  static Object? lastContentExtra;

  /// Abre el reproductor a pantalla completa en la ruta `/watch/:token/:slug`.
  ///
  /// No es un diálogo: la URL refleja que hay algo reproduciéndose (se puede
  /// compartir y refrescar) y el botón atrás del navegador cierra el player.
  /// El [PlayerScreen] viaja como `extra`, así que el router lo recibe y lo
  /// transforma en [WatchScreen] con layout adaptativo.
  static Future<T?> openPlayer<T>(BuildContext context, PlayerScreen player) async {
    playerOpenedTick.value++;
    
    // Guardar la URI actual (la ficha de contenido) y su extra para poder retornar a ella al salir del player
    final currentUri = GoRouterState.of(context).uri.toString();
    if (!currentUri.startsWith('/watch')) {
      lastContentUri = currentUri;
      lastContentExtra = GoRouterState.of(context).extra;
    }
    final slug = (player.title ?? '')
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s-_]'), '')
        .replaceAll(RegExp(r'\s+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');

    final String effectiveSlug = slug.isNotEmpty ? slug : 'media';

    // Generar token auto-contenido: lleva TODO (fuente, URL, metadatos y
    // datos de reproducción) para que la query quede mínima y legible.
    final episodeLabel = player.episode ?? '1';
    final bool isTheme = episodeLabel == 'OP' || episodeLabel == 'ED';

    final token = encodeShareableToken(
      title: player.title ?? '',
      source: player.source,
      url: player.sourceUrl,
      category: player.category,
      season: player.season,
      year: player.year,
      episode: episodeLabel,
      serverName: player.serverName,
      episodeTitle: player.episodeTitle,
      posterUrl: player.posterUrl,
      bannerUrl: player.bannerUrl,
      logoUrl: player.logoUrl,
      video720: player.video720,
      video1080: player.video1080,
      totalEpisodes: player.totalEpisodes,
      certification: player.certification,
      contentId: player.contentId,
      skipResume: player.skipResume,
      isLive: player.isLive,
    );

    // Query mínima: `episode` (o `themes` para OP/ED). El resto viaja en el token.
    final queryParams = <String, String>{
      if (isTheme)
        'themes': episodeLabel
      else
        'episode': episodeLabel,
    };

    try {
      // Usar el nombre de la ruta 'watch' y pasar token y slug como pathParameters
      // y queryParameters para que el router siempre reconstruya con los datos exactos del nuevo episodio.
      //
      // `push` (en lugar de `go`) conserva la ficha de contenido en el stack: al
      // cerrar el player se vuelve a ella con su estado y el historial sigue
      // intacto. Con `go` la pila se reemplazaba por `/watch`, y el back
      // posterior caía en fallbacks `go(...)` hasta quedar atrapado en la ficha.
      final router = GoRouter.of(context);
      final pathParams = {'token': token, 'slug': effectiveSlug};
      if (currentUri.startsWith('/watch')) {
        // Ya estamos en el player (mini player, control remoto): reemplazamos
        // el episodio actual en vez de apilar otro player encima.
        router.goNamed(
          'watch',
          pathParameters: pathParams,
          queryParameters: queryParams,
          extra: player,
        );
      } else {
        router.pushNamed(
          'watch',
          pathParameters: pathParams,
          queryParameters: queryParams,
          extra: player,
        );
      }
      // La navegación es síncrona; el Future se completa con null.
      return null;
    } catch (_) {
      // Sin GoRouter por encima (contexto de diálogo): camino antiguo.
      return showGeneralDialog<T>(
        context: context,
        barrierDismissible: false,
        barrierColor: Colors.black,
        transitionDuration: const Duration(milliseconds: 300),
        pageBuilder: (context, animation, secondaryAnimation) => player,
      );
    }
  }

  /// Cache en memoria de acceso ultrarrápido (0 ms) para IDs cortos y slugs
  static final Map<String, Map<String, dynamic>> _memoryCache = {};

  /// Límite de Hive para claves `String` (255 chars). Un token completo con
  /// datos de reproducción mide ~440 chars, así que no puede usarse como clave
  /// de Hive: esas entradas solo viven en [_memoryCache]. No es un problema,
  /// porque el token es auto-contenido y se descifra en cada arranque; la caché
  /// persistida es una optimización para Short IDs (9 chars) y slugs.
  static const int _maxHiveKeyLength = 255;

  /// Guarda en memoria y en Hive ('media_slug_cache') para persistir tras F5
  static void _saveToCache(
      String shortId, String slug, Map<String, dynamic> data) {
    _memoryCache[shortId] = data;
    if (slug.isNotEmpty) _memoryCache[slug] = data;
    try {
      if (Hive.isBoxOpen('media_slug_cache')) {
        final box = Hive.box('media_slug_cache');
        // Cada clave se valida por separado: aunque el token sea demasiado
        // largo, el slug (corto) sí debe persistirse.
        if (shortId.length <= _maxHiveKeyLength) box.put(shortId, data);
        if (slug.isNotEmpty && slug.length <= _maxHiveKeyLength) {
          box.put(slug, data);
        }
      }
    } catch (e) {
      debugPrint('[UrlUtils] Error guardando en media_slug_cache: $e');
    }
  }

  /// Recupera parámetros guardados por shortId o por slug
  static Map<String, dynamic>? _getFromCache(String key) {
    if (_memoryCache.containsKey(key)) {
      return _memoryCache[key];
    }
    // Hive rechaza claves >255 chars (lanzaría HiveError en la lectura).
    if (key.length > _maxHiveKeyLength) return null;
    try {
      if (Hive.isBoxOpen('media_slug_cache')) {
        final box = Hive.box('media_slug_cache');
        final dynamic val = box.get(key);
        if (val is Map) {
          final mapped = Map<String, dynamic>.from(val);
          _memoryCache[key] = mapped;
          return mapped;
        }
      }
    } catch (e) {
      debugPrint('[UrlUtils] Error leyendo de media_slug_cache: $e');
    }
    return null;
  }

  /// Mapeo de fuentes con sus dominios base para comprimir URLs originales
  static const Map<String, String> _sourceConfig = {
    'JKAnime': 'ja|https://jkanime.net/',
    'AnimeAV1': 'av|https://animeav1.com/media/',
    'AnimeJara': 'aj|https://animejara.com/anime/',
    'Aniyae': 'an|https://aniyae.com/anime/',
    'AnimeLatino': 'al|https://animelatinohd.com/anime/',
    'FiuziDragon': 'fd|https://fiuzidragon.com/anime/',
    'AnimeD23': 'ad|https://animed23.com/anime/',
    'KatAnime': 'ka|https://katanime.com/anime/',
    'AnimeGratis': 'ag|https://animegratis.net/anime/',
    'GnulaHD': 'gh|https://ww3.gnulahd.nu/',
    'TuDorama': 'td|https://tudorama.net/dorama/',
    'DoramasYT': 'dy|https://doramasyt.com/dorama/',
    'DoramasMP4': 'dm|https://doramasmp4.com/dorama/',
    'Pandrama': 'pd|https://pandrama.com/dorama/',
    'OnlyPelis': 'op|https://onlypelis.net/',
    'PelisPedia': 'pp|https://www.pelispedia.li/',
    'RePelisHD': 'rh|https://repelishd.pics/',
    'Cliver': 'cv|https://cliver.mom/',
    'TMDB': 'tm|tmdb://',
    'AniList': 'ai|anilist://',
  };

  /// Mapeo inverso: código corto -> 'NombreFuente|BaseUrl'
  static final Map<String, ({String name, String base})> _codeToSource = () {
    final map = <String, ({String name, String base})>{};
    for (final entry in _sourceConfig.entries) {
      final parts = entry.value.split('|');
      if (parts.length >= 2) {
        map[parts[0]] = (name: entry.key, base: parts[1]);
      }
    }
    return map;
  }();

  /// Semilla de cifrado interna para generar tokens opacos seguros (estilo Crunchyroll)
  static const List<int> _cipherKey = [
    0x41,
    0x75,
    0x72,
    0x69,
    0x73,
    0x54,
    0x56,
    0x5F,
    0x45,
    0x6E,
    0x63,
    0x72,
    0x79,
    0x70,
    0x74,
    0x65,
    0x64,
    0x5F,
    0x53,
    0x6F,
    0x75,
    0x72,
    0x63,
    0x65,
    0x5F,
    0x32,
    0x30,
    0x32,
    0x36,
    0x21,
    0x24,
    0x2A
  ];

  /// Genera un ID corto y elegante de 9 caracteres alfanuméricos (idéntico a Crunchyroll: G4PH0WXVJ)
  /// utilizando el charset Crockford Base32.
  static String generateShortId(String source, String url, String title) {
    final raw = '$source|$url|$title';
    var hash1 = 0x811c9dc5;
    for (var i = 0; i < raw.length; i++) {
      hash1 ^= raw.codeUnitAt(i);
      hash1 = (hash1 * 0x01000193) & 0xFFFFFFFF;
    }

    var hash2 = 0x27d4eb2f;
    for (var i = raw.length - 1; i >= 0; i--) {
      hash2 ^= raw.codeUnitAt(i);
      hash2 = (hash2 * 0x1000193) & 0xFFFFFFFF;
    }

    const chars = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
    var v1 = hash1;
    var v2 = hash2;
    final sb = StringBuffer();
    for (var i = 0; i < 5; i++) {
      sb.write(chars[v1 % chars.length]);
      v1 = v1 ~/ chars.length;
    }
    for (var i = 0; i < 4; i++) {
      sb.write(chars[v2 % chars.length]);
      v2 = v2 ~/ chars.length;
    }
    return sb.toString();
  }

  /// Slugify estándar mejorado para preservar caracteres unicode (acentos, etc)
  static String slugify(String text) {
    return text
        .toLowerCase()
        .trim()
        .replaceAll(RegExp(r'[^\p{L}\p{N}\s-]', unicode: true),
            '') // Mantiene letras unicode, números y espacios
        .replaceAll(RegExp(r'\s+'), '-'); // Convierte espacios a guiones
  }

  /// Normaliza el prefijo de ruta según el [kind]:
  /// - 'anime' -> 'anime'
  /// - 'movie', 'movie_anime', 'movie_kdrama' -> 'movie'
  /// - 'kdrama', 'series' y demás -> 'serie'
  static String determineRoutePrefix(
      {String? kind, String? category, String? type}) {
    final k = (kind ?? category ?? type ?? '').toLowerCase().trim();
    if (k == 'anime') {
      return 'anime';
    }
    if (k == 'movie' ||
        k == 'movie_anime' ||
        k == 'movie_kdrama' ||
        k.startsWith('movie')) {
      return 'movie';
    }
    return 'serie';
  }

  /// Delimitador interno para empaquetado ultra-compacto (ASCII Unit Separator 0x1F)
  static const String _delimiter = '\x1F';

  /// Encripta y comprime los metadatos y la fuente en un token opaco y URL-safe auto-contenido (estilo Prime Video).
  ///
  /// Formato del paquete (campos separados por [_delimiter]):
  /// - `[0..6]`  source, url, kind, year, season, title, category
  ///             → posición fija: los tokens antiguos (7 campos) siguen leyéndose.
  /// - `[7..19]` episode, serverName, episodeTitle, posterUrl, bannerUrl, logoUrl,
  ///             video720, video1080, totalEpisodes, certification, contentId,
  ///             skipResume, isLive
  ///             → opcionales; si están vacíos se recortan del final.
  static String encodeShareableToken({
    required String title,
    required String source,
    required String url,
    String? category,
    int? year,
    String? quality,
    String? type,
    String? kind,
    String? metadataTitle,
    int? season,
    String? sectionId,
    String? from,
    String? episode,
    String? serverName,
    String? episodeTitle,
    String? posterUrl,
    String? bannerUrl,
    String? logoUrl,
    String? video720,
    String? video1080,
    int? totalEpisodes,
    String? certification,
    String? contentId,
    bool skipResume = false,
    bool isLive = false,
  }) {
    // 1. Comprimir fuente y URL usando el diccionario si existe
    String compressedSource = source;
    String compressedUrl = url;

    final config = _sourceConfig[source];
    if (config != null) {
      final parts = config.split('|');
      if (parts.length >= 2) {
        final code = parts[0];
        final base = parts[1];
        compressedSource = code;
        if (url.startsWith(base)) {
          compressedUrl = url.substring(base.length);
        }
      }
    }

    // Limpieza: ningún valor puede contener el delimitador interno.
    String clean(String? v) => (v ?? '').replaceAll(_delimiter, ' ').trim();

    // 2. Empaquetar campos de forma ultra-compacta (ver doc del método).
    final effectiveKind = kind ?? category ?? type ?? '';
    final effectiveYear = (year != null && year > 0) ? year.toString() : '';
    final effectiveSeason =
        (season != null && season > 0) ? season.toString() : '';
    final effectiveCat = category ?? '';

    final packed = <String>[
      clean(compressedSource),
      clean(compressedUrl),
      clean(effectiveKind),
      clean(effectiveYear),
      clean(effectiveSeason),
      clean(title),
      clean(effectiveCat),
      // --- Extensión de reproducción (se recorta si todo está vacío) ---
      clean(episode),
      clean(serverName),
      clean(episodeTitle),
      clean(posterUrl),
      clean(bannerUrl),
      clean(logoUrl),
      clean(video720),
      clean(video1080),
      clean(totalEpisodes?.toString()),
      clean(certification),
      clean(contentId),
      skipResume ? '1' : '',
      isLive ? '1' : '',
    ];

    // Recortar campos vacíos finales: un link de ficha (sin datos de player)
    // genera exactamente el mismo token de siempre.
    while (packed.isNotEmpty && packed.last.isEmpty) {
      packed.removeLast();
    }

    final rawBytes = utf8.encode(packed.join(_delimiter));

    // 3. Encriptación XOR determinística y reversible contra la clave interna
    final encrypted = List<int>.filled(rawBytes.length, 0);
    for (var i = 0; i < rawBytes.length; i++) {
      final keyByte = _cipherKey[i % _cipherKey.length];
      encrypted[i] = rawBytes[i] ^ keyByte;
    }

    return base64Url.encode(encrypted).replaceAll('=', '');
  }

  /// Desencripta un token de URL auto-contenido o lo recupera por su Short ID / Slug desde la caché.
  static Map<String, dynamic>? decodeShareableToken(String token,
      {String? slug}) {
    try {
      if (token.isEmpty && (slug == null || slug.isEmpty)) return null;

      // 1. Intento rápido: buscar en cache por Token / ID (clave exacta: seguro)
      if (token.isNotEmpty) {
        final cachedById = _getFromCache(token);
        if (cachedById != null) return cachedById;
      }

      // 2. Desencriptar token auto-contenido si vino en la URL.
      //    El token manda sobre la caché por slug: el slug es compartido entre
      //    la ficha (detalles) y el reproductor, así que una entrada vieja del
      //    slug devolvería la URL del episodio en vez del OP/ED.
      if (token.isNotEmpty) {
        try {
          var normalized = token;
          final pad = normalized.length % 4;
          if (pad == 2) {
            normalized += '==';
          } else if (pad == 3) {
            normalized += '=';
          }

          final bytes = base64Url.decode(normalized);
          if (bytes.isNotEmpty) {
            // Intentar descifrado XOR directo
            final decrypted = List<int>.filled(bytes.length, 0);
            for (var i = 0; i < decrypted.length; i++) {
              final keyByte = _cipherKey[i % _cipherKey.length];
              decrypted[i] = bytes[i] ^ keyByte;
            }

            final decodedStr = utf8.decode(decrypted, allowMalformed: true);

            // Caso A: Formato compacto delimitado por Unit Separator (\x1F)
            if (decodedStr.contains(_delimiter)) {
              final parts = decodedStr.split(_delimiter);
              if (parts.length >= 2) {
                // Lectura posicional tolerante: los tokens antiguos solo tienen
                // 7 campos; los nuevos añaden los de reproducción a partir del 7.
                String at(int i) =>
                    (parts.length > i && parts[i].isNotEmpty) ? parts[i] : '';

                var rawSource = parts[0];
                var rawUrl = parts[1];
                final kind = at(2);
                final year = int.tryParse(at(3));
                final season = int.tryParse(at(4));
                final title =
                    at(5).isNotEmpty ? at(5) : _titleFromSlug(slug);
                final category =
                    at(6).isNotEmpty ? at(6) : (kind.isNotEmpty ? kind : 'all');

                final mapped = _codeToSource[rawSource];
                if (mapped != null) {
                  rawSource = mapped.name;
                  if (!rawUrl.startsWith('http://') &&
                      !rawUrl.startsWith('https://') &&
                      !rawUrl.startsWith('tmdb://') &&
                      !rawUrl.startsWith('anilist://')) {
                    rawUrl = '${mapped.base}$rawUrl';
                  }
                }

                final result = <String, dynamic>{
                  'title': title,
                  'source': rawSource,
                  'url': rawUrl,
                  'category': category,
                  'year': year,
                  'season': season,
                  'kind': kind.isNotEmpty ? kind : null,
                  'type': kind.isNotEmpty ? kind : null,
                  'metadataTitle': title,
                  // --- Extensión de reproducción (opcional) ---
                  if (at(7).isNotEmpty) 'episode': at(7),
                  if (at(8).isNotEmpty) 'serverName': at(8),
                  if (at(9).isNotEmpty) 'episodeTitle': at(9),
                  if (at(10).isNotEmpty) 'posterUrl': at(10),
                  if (at(11).isNotEmpty) 'bannerUrl': at(11),
                  if (at(12).isNotEmpty) 'logoUrl': at(12),
                  if (at(13).isNotEmpty) 'video720': at(13),
                  if (at(14).isNotEmpty) 'video1080': at(14),
                  if (at(15).isNotEmpty) 'totalEpisodes': at(15),
                  if (at(16).isNotEmpty) 'certification': at(16),
                  if (at(17).isNotEmpty) 'contentId': at(17),
                  if (at(18) == '1') 'skipResume': true,
                  if (at(19) == '1') 'isLive': true,
                };

                _saveToCache(token, slug ?? '', result);
                return result;
              }
            }

            // Caso B: Formato JSON de retrocompatibilidad
            if (decodedStr.startsWith('{') && decodedStr.endsWith('}')) {
              final dynamic parsed = jsonDecode(decodedStr);
              if (parsed is Map<String, dynamic>) {
                var rawSource = (parsed['s'] as String?) ?? '';
                var rawUrl = (parsed['u'] as String?) ?? '';

                final mapped = _codeToSource[rawSource];
                if (mapped != null) {
                  rawSource = mapped.name;
                  if (!rawUrl.startsWith('http://') &&
                      !rawUrl.startsWith('https://') &&
                      !rawUrl.startsWith('tmdb://') &&
                      !rawUrl.startsWith('anilist://')) {
                    rawUrl = '${mapped.base}$rawUrl';
                  }
                }

                final result = <String, dynamic>{
                  'title': (parsed['t'] as String?) ?? _titleFromSlug(slug),
                  'source': rawSource,
                  'url': rawUrl,
                  'category': (parsed['c'] as String?) ?? 'all',
                  'year': parsed['y'] is int
                      ? parsed['y'] as int
                      : int.tryParse(parsed['y']?.toString() ?? ''),
                  'quality': parsed['q'] as String?,
                  'type': parsed['ty'] as String?,
                  'kind': parsed['k'] as String?,
                  'metadataTitle': parsed['mt'] as String?,
                  'season': parsed['se'] is int
                      ? parsed['se'] as int
                      : int.tryParse(parsed['se']?.toString() ?? ''),
                  'sectionId': parsed['sec'] as String?,
                  'from': parsed['f'] as String?,
                };

                _saveToCache(token, slug ?? '', result);
                return result;
              }
            }
          }
        } catch (e) {
          debugPrint('[UrlUtils] Falló desencriptado directo: $e');
        }
      }

      // 3. Caché por slug: solo si el token venía vacío o no era descifrable
      //    (p. ej. Short IDs de 9 caracteres).
      if (slug != null && slug.isNotEmpty) {
        final cachedBySlug = _getFromCache(slug);
        if (cachedBySlug != null) return cachedBySlug;
      }

      // 4. Salvavidas final: Reconstruir a partir del slug para que la app NUNCA quede en blanco
      if (slug != null && slug.isNotEmpty) {
        final fallbackTitle = _titleFromSlug(slug);
        return {
          'title': fallbackTitle,
          'metadataTitle': fallbackTitle,
          'source': '',
          'url': '',
          'category': 'all',
        };
      }

      return null;
    } catch (e) {
      debugPrint('[UrlUtils] Error decodificando token shareable: $e');
      return null;
    }
  }

  /// Convierte un slug de URL a título capitalizado legible
  static String _titleFromSlug(String? slug) {
    if (slug == null || slug.isEmpty) return 'Contenido';
    final unencoded = Uri.decodeComponent(slug).replaceAll('-', ' ').trim();
    return unencoded.split(' ').map((word) {
      if (word.isEmpty) return '';
      return '${word[0].toUpperCase()}${word.substring(1)}';
    }).join(' ');
  }

  /// Crea un link de detalles limpio, auto-contenido y estilo Prime Video / Crunchyroll:
  /// Ej: /series/KxRtAwY-Iys2G04ZGBkHAApyJxlqEw0MMlcvAAYTFDV/jujutsu-kaisen
  /// Ej: /movie/MxZ182-Y90LaA294PqZlm08Z/venom-el-ultimo-baile
  static String buildShareableUri({
    required String title,
    required String source,
    required String url,
    String? category,
    int? year,
    String? quality,
    String? type,
    String? kind,
    String? metadataTitle,
    int? season,
    String? sectionId,
    String? from,
  }) {
    final prefix =
        determineRoutePrefix(kind: kind, category: category, type: type);
    final slug = slugify(title.isNotEmpty ? title : 'media');

    // Generar token auto-contenido
    final token = encodeShareableToken(
      title: title,
      source: source,
      url: url,
      category: category,
      year: year,
      quality: quality,
      type: type,
      kind: kind,
      metadataTitle: metadataTitle,
      season: season,
      sectionId: sectionId,
      from: from,
    );

    final payload = <String, dynamic>{
      'title': title,
      'source': source,
      'url': url,
      if (category != null && category.isNotEmpty) 'category': category,
      if (year != null && year > 0) 'year': year,
      if (quality != null && quality.isNotEmpty) 'quality': quality,
      if (type != null && type.isNotEmpty) 'type': type,
      if (kind != null && kind.isNotEmpty) 'kind': kind,
      if (metadataTitle != null && metadataTitle.isNotEmpty)
        'metadataTitle': metadataTitle,
      if (season != null && season > 0) 'season': season,
      if (sectionId != null && sectionId.isNotEmpty) 'sectionId': sectionId,
      if (from != null && from.isNotEmpty) 'from': from,
    };

    // Guardar en Hive y RAM para resolución instantánea (0 ms)
    _saveToCache(token, slug, payload);

    return '/$prefix/$token/$slug';
  }

  /// Genera una URL de reproductor con token y slug para URLs compartibles
  static String buildPlayerUri({
    required String title,
    required String contentId,
    required String episode,
    required String source,
    required String url,
    int? season,
    String? serverName,
    String? language,
    String? category,
    int? totalEpisodes,
    String? posterUrl,
    String? bannerUrl,
    String? logoUrl,
    String? episodeTitle,
    String? certification,
    int? year,
    String? video720,
    String? video1080,
    bool skipResume = false,
    bool isLive = false,
  }) {
    // Slug amigable para URL: título normalizado (lowercase, sin símbolos especiales)
    final slug = title
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s-_]'), '')
        .replaceAll(RegExp(r'\s+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');

    // Token auto-contenido: lleva TODO (fuente, URL, metadatos y datos de
    // reproducción) para que la query quede mínima y legible.
    final bool isTheme = episode == 'OP' || episode == 'ED';

    final token = encodeShareableToken(
      title: title,
      source: source,
      url: url,
      category: category,
      season: season,
      year: year,
      episode: episode,
      serverName: serverName,
      episodeTitle: episodeTitle,
      posterUrl: posterUrl,
      bannerUrl: bannerUrl,
      logoUrl: logoUrl,
      totalEpisodes: totalEpisodes,
      certification: certification,
      contentId: contentId,
      video720: video720,
      video1080: video1080,
      skipResume: skipResume,
      isLive: isLive,
    );

    // Query mínima: `episode` (o `themes` para OP/ED).
    final queryParams = <String, String>{
      if (isTheme)
        'themes': episode
      else
        'episode': episode,
    };

    final path = slug.isNotEmpty ? '/watch/$token/$slug' : '/watch/$token';
    return Uri(path: path, queryParameters: queryParams).toString();
  }

  /// URL limpia de la ficha de un evento deportivo: `/sports/<id>`.
  ///
  /// Solo lleva en la query lo necesario para pintar la pantalla si el
  /// enlace se abre "en frío" (F5 o compartido); el detalle de los canales
  /// lo completa la propia pantalla.
  static String buildSportsUri(ContentSports event) {
    final query = <String, String>{
      if (event.title.isNotEmpty) 'title': event.title,
      if (event.sport != null && event.sport!.isNotEmpty) 'sport': event.sport!,
      if (event.sportLabel != null && event.sportLabel!.isNotEmpty)
        'sportLabel': event.sportLabel!,
      if (event.league != null && event.league!.isNotEmpty)
        'league': event.league!,
      if (event.teams.isNotEmpty) 'teams': event.teams.join(','),
      if (event.posterUrl.isNotEmpty) 'poster': event.posterUrl,
      if (event.bannerUrl.isNotEmpty) 'banner': event.bannerUrl,
      if (event.synopsis != null && event.synopsis!.isNotEmpty)
        'synopsis': event.synopsis!,
      if (event.startsAt != null && event.startsAt!.isNotEmpty)
        'startsAt': event.startsAt!,
      if (event.effectiveIsLive) 'live': '1',
      if (event.status != null && event.status!.isNotEmpty)
        'status': event.status!,
    };

    final rawId = event.id.isNotEmpty ? event.id : event.title;
    final id = Uri.encodeComponent(rawId.isEmpty ? 'evento' : rawId);
    return Uri(path: '/sports/$id', queryParameters: query).toString();
  }
}
