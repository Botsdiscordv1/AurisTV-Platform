import 'dart:io' as io;
import 'package:flutter/foundation.dart';
import 'image_policy.dart';

/// Senior Config: Carga configuración sensible desde variables de entorno.
/// Para desarrollo local, cree un archivo .env con:
///   SUPABASE_URL=https://...supabase.co
///   SUPABASE_ANON_KEY=eyJ...
/// 
/// IMPORTANTE: Nunca commit el archivo .env al repositorio.
// ignore: avoid_classes_with_only_static_members
class ApiEndpoints {
  // ============================================
  // --- CONFIGURACIÓN SUPABASE (Segura) ---
  // ============================================
  
  /// URL del proyecto Supabase - cargado desde variable de entorno
  static String get supabaseUrl {
    // En web, usamos build-time env vars
    // En mobile/desktop, usamos platform environment
    if (kIsWeb) {
      return const String.fromEnvironment('SUPABASE_URL', 
        defaultValue: 'https://vrxuzquddfegpxjcffvf.supabase.co',
      );
    }
    // Para mobile/desktop, leemos del entorno del sistema
    try {
      // ignore: avoid_dynamic
      final Map<String, String> env = io.Platform.environment;
      return env['SUPABASE_URL'] ?? 
             const String.fromEnvironment('SUPABASE_URL', 
               defaultValue: 'https://vrxuzquddfegpxjcffvf.supabase.co');
    } catch (_) {
      return const String.fromEnvironment('SUPABASE_URL', 
        defaultValue: 'https://vrxuzquddfegpxjcffvf.supabase.co');
    }
  }
  
  /// Anon Key de Supabase - CRÍTICO: Mover a variable de entorno
  static String get supabaseAnonKey {
    if (kIsWeb) {
      return const String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
    }
    try {
      // ignore: avoid_dynamic
      final Map<String, String> env = io.Platform.environment;
      return env['SUPABASE_ANON_KEY'] ?? 
             const String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
    } catch (_) {
      return const String.fromEnvironment('SUPABASE_ANON_KEY', defaultValue: '');
    }
  }
  
  /// Verifica si las credenciales están configuradas correctamente
  static bool get isSupabaseConfigured {
    final key = supabaseAnonKey;
    // Verificamos que el key no sea el fallback conocido
    return key.isNotEmpty && 
           !key.contains('eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZyeHV6cXVkZGZlZ3B4amNmZnZmIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODU1MjkwNTcsImV4cCI6MjEwMTEwNTA1N30.YiJVKqtNM1D4aZbgBaVSGkMczNIHGpxj0tzDVj95MY8');
  }
  // ----------------------------------

  static const Map<String, String> _servers = {
    'anime':   'anime.auristv.dpdns.org',
    'movies_series':  'movies-series.auristv.dpdns.org',
    'kdramas': 'kdramas.auristv.dpdns.org',
    'sports': 'localhost',
  };

  static final Map<String, String> _serverOverride = {};

  static void useLocalServer(String ip) {
    _serverOverride['anime'] = ip;
    _serverOverride['movies_series'] = ip;
    _serverOverride['kdramas'] = ip;
  }

  static String _domainFor(String category) {
    final key = category.toLowerCase();
    return _serverOverride[key] ?? _servers[key] ?? _servers['anime']!;
  }

  static String get serverAddress => _domainFor('anime');

  static String get _defaultDomain => _domainFor('anime');

  static bool _isOurServer(String url) {
    final lower = url.toLowerCase();
    final all = <String>{..._servers.values, ..._serverOverride.values};
    return all.any((d) => lower.contains(d.toLowerCase())) || 
           lower.contains('auristv.dpdns.org') ||
           lower.contains('129.151.126.4');
  }

  static const String _animePort = '3000';
  static const String _moviesSeriesPort = '3001';
  static const String _sportsPort = '3003';
  static const String _kdramasPort = '3002';

  static String _categoryForPort(String port) {
    if (port == _sportsPort) return 'sports';
    if (port == _moviesSeriesPort) return 'movies_series';
    if (port == _kdramasPort) return 'kdramas';
    return 'anime';
  }

  static String _baseUrlForDomain(String domain, String port) {
    final bool isLocal = domain == 'localhost' ||
        domain == '127.0.0.1' ||
        domain.startsWith('192.168.') ||
        domain.startsWith('10.');
    if (isLocal) return 'http://$domain:$port';
    
    final bool isIP = RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(domain);
    if (isIP) return 'https://$domain:$port';

    return 'https://$domain';
  }

  static String _baseUrlForCategory(String category, String port) {
    return _baseUrlForDomain(_domainFor(category), port);
  }

  // --- TIMEOUTS DE UX (Sincronizados entre plataformas) ---
  static const Duration detailRevealTimeout = Duration(seconds: 30);
  static const Duration pageLoadTimeout = Duration(seconds: 20);
  // -------------------------------------------------------

  static String baseUrlForPort(String port) {
    return _baseUrlForCategory(_categoryForPort(port), port);
  }

  static String get baseUrl => baseUrlForPort(_animePort);
  static String get animeBaseUrl => baseUrlForPort(_animePort);
  static String get moviesSeriesBaseUrl => baseUrlForPort(_moviesSeriesPort);
  static String get sportsBaseUrl => baseUrlForPort(_sportsPort);
  static String get kdramasBaseUrl => baseUrlForPort(_kdramasPort);

  /// Resuelve una URL relativa del servidor Sports contra `sportsBaseUrl`.
  ///
  /// ⚠️ Usar SIEMPRE para rutas relativas que vienen del backend deportivo
  /// (`/api/channel-logos/…`, `/api/img/espn/…`, `logo`, etc.). NO usar
  /// `fixUrl()`, que prepone `baseUrl` (anime:3000) y mandaría la petición al
  /// servidor equivocado.
  static String sportsUrl(String? path) {
    if (path == null || path.isEmpty) return '';
    if (path.startsWith('http')) return path;   // ya absoluta
    if (path.startsWith('/')) return '$sportsBaseUrl$path';
    return '$sportsBaseUrl/$path';
  }

  /// Listas canónicas de hints por servidor (un solo lugar: el discovery,
  /// los filtros y el routing las comparten).
  static const List<String> kdramaSourceHints = [
    'tudorama',
    'doramasyt',
    'doramasmp4',
    'pandrama',
    'doramaslatinox',
    'doramashoy',
  ];
  static const List<String> animeSourceHints = [
    'jkanime',
    'animeav1',
    'animed23',
    'animejara',
    'aniyae',
    'animelatino',
    'fiuzidragon',
    'tioanime',
    'katanime',
    'animegratis',
    'animeflv',
    'telegram',
    'veranime',
    'latinoyt',
  ];
  static const List<String> movieSourceHints = [
    'gnula',
    'gnulahd',
    'onlypelis',
    'pelispedia',
    'lamovie',
    'repelishd',
    'cuevana',
    'cinehdplus',
    'cinehd',
    'cliver',
  ];

  /// Servidor por nombre de fuente, o null si no hay hint conocido (el
  /// llamador aplica su fallback, p. ej. por kind). Nunca adivinar: una
  /// fuente anime desconocida NO debe caer a movies por defecto aquí.
  static String? baseUrlForSourceOrNull(String source) {
    final s = source.toLowerCase();
    if (kdramaSourceHints.any(s.contains)) return kdramasBaseUrl;
    if (movieSourceHints.any(s.contains)) return moviesSeriesBaseUrl;
    if (animeSourceHints.any(s.contains)) return animeBaseUrl;
    if (s.contains('ppv') || s.contains('sport') || s.contains('live')) return sportsBaseUrl;
    return null;
  }

  static String baseUrlForCategory(String category) {
    final c = category.toLowerCase().trim();
    if (c == 'kdrama' || c == 'kdramas' || c == 'dorama' || c == 'doramas' ||
        c == 'movie_dorama' || c == 'dorama_movie' || c == 'movie_kdrama' || c == 'kdrama_movie') return kdramasBaseUrl;
    if (c == 'anime' || c == 'animes' || c == 'animé' ||
        c == 'anime-seasonal' || c == 'anime-movies' ||
        c == 'movie_anime') return animeBaseUrl;
    // Senior Fix: Mapeo explícito de tipos genéricos al servidor de películas/series
    if (c == 'movie' || c == 'series' || c == 'tv' || c == 'movie_western' || c == 'series_western') return moviesSeriesBaseUrl;
    // Live events use the sports server
    if (c == 'live') return sportsBaseUrl;
    return moviesSeriesBaseUrl;
  }

  static String baseUrlForSource(String source, [String? category]) {
    final hint = baseUrlForSourceOrNull(source);
    if (hint != null) return hint;
    if (category != null && category.isNotEmpty) {
      return baseUrlForCategory(category);
    }
    return moviesSeriesBaseUrl;
  }

  static String fixUrl(String? url) {
    if (url == null || url.isEmpty) return '';
    if (url.startsWith('/')) return '$baseUrl$url';
    
    final lower = url.toLowerCase();
    
    if (kIsWeb) {
      String fixed = url;
      // En Web, si la URL tiene la IP de nuestro servidor, la cambiamos por el dominio
      // para evitar errores de certificado SSL (Mixed Content / Cert Mismatch).
      if (lower.contains('129.151.126.4')) {
        fixed = fixed.replaceAll('129.151.126.4', _defaultDomain);
        fixed = fixed.replaceAll(':3000', '');
        fixed = fixed.replaceAll(':3001', '');
        fixed = fixed.replaceAll(':3002', '');
      }
      
      if ((lower.contains('localhost') || lower.contains('127.0.0.1')) &&
          _defaultDomain != 'localhost' && _defaultDomain != '127.0.0.1') {
        fixed = fixed.replaceAll('localhost', _defaultDomain).replaceAll('127.0.0.1', _defaultDomain);
        fixed = fixed.replaceAll(':3000', '');
        fixed = fixed.replaceAll(':3001', '');
        fixed = fixed.replaceAll(':3002', '');
      }
      return fixed;
    }

    // Guard para evitar crash en Web al acceder a Platform
    if (io.Platform.isAndroid && (lower.contains('127.0.0.1') || lower.contains('localhost'))) {
      return url.replaceAll('127.0.0.1', _defaultDomain).replaceAll('localhost', _defaultDomain);
    }
    
    return url;
  }

  /// Pasa una imagen por el proxy del servidor si es necesario.
  /// Implementación Senior: Idempotente, Anti-Recursiva y con soporte de Weserv CDN.
  /// [width] y [height] - Dimensiones deseadas para optimizar RAM y red.
  /// [highQuality] - Si es true, usa parámetros de máxima fidelidad (ideal para 4K/Backdrops).
  /// [policy] - Política de redimensionamiento predefinida (opcional).
  /// [category] / [source] - Hint para elegir el VPS correcto en fallback (evita que películas usen 3000).
  static String proxyImage(String? url, {
    int? width, 
    int? height, 
    bool highQuality = false, 
    String? fallbackUrl,
    ImageSize? policy,
    String? category,
    String? source,
  }) {
    if (url == null || url.isEmpty) return '';

    // Si la imagen ya viene proxieda por nuestro servidor backend (/api/proxy/image),
    // se respeta directamente sin desenvolver ni reproxiar por weserv.nl para evitar retrasos masivos.
    if (url.contains('/api/proxy/image')) {
      return fixUrl(url);
    }

    String workingUrl = url;
    
    // Si hay una política, ella manda sobre los parámetros manuales
    int? targetWidth = width;
    int targetQuality = highQuality ? 100 : 82;

    if (policy != null) {
      targetWidth = policy.width;
      targetQuality = AurisImagePolicy.getQuality(policy);
    }

    // ... (resto de la lógica de limpieza)
    while (workingUrl.contains('url=http') || workingUrl.contains('/api/proxy/image') || workingUrl.contains('weserv.nl')) {
       if (workingUrl.contains('url=http')) {
         final int index = workingUrl.lastIndexOf('url=http');
         workingUrl = workingUrl.substring(index + 4);
       } else if (workingUrl.contains('/api/proxy/image')) {
         // URLs ya proxiedas por el server (nested SIEMPRE va encoded):
         // extraer la original para re-enrutarla (directa/weserv) en vez de
         // pagar doble proxy en el VPS. Sin 'url' válida, se deja como está.
         try {
           final uri = Uri.parse(workingUrl);
           final nested = uri.queryParameters['url'];
           if (nested != null && nested.isNotEmpty) {
             workingUrl = nested;
           } else break;
         } catch (_) { break; }
       } else if (workingUrl.contains('weserv.nl')) {
         try {
           final uri = Uri.parse(workingUrl);
           final nested = uri.queryParameters['url'];
           if (nested != null) workingUrl = nested; else break;
         } catch (_) { break; }
       } else break; 
       
       try {
         workingUrl = Uri.decodeFull(workingUrl);
         if (workingUrl.contains('&output=')) workingUrl = workingUrl.split('&output=')[0];
         if (workingUrl.contains('?output=')) workingUrl = workingUrl.split('?output=')[0];
       } catch (_) {}
    }

    final String lowerUrl = workingUrl.toLowerCase();

    // TMDB directo: Cloudflare Enterprise CDN con presencia edge global y CORS nativo.
    // Evita la latencia transatlántica de weserv y elimina peticiones de rebote al VPS.
    if (lowerUrl.contains('image.tmdb.org')) {
      if (targetWidth != null && targetWidth > 0) {
        String bucket;
        if (targetWidth <= 300) {
          bucket = 'w300';
        } else if (targetWidth <= 500) {
          bucket = 'w500';
        } else if (targetWidth <= 780) {
          bucket = 'w780';
        } else if (targetWidth <= 1280) {
          bucket = 'w1280';
        } else {
          bucket = 'original';
        }
        return fixUrl(workingUrl.replaceFirst(RegExp(r'/t/p/(w\d+|original)/'), '/t/p/$bucket/'));
      }
      return fixUrl(workingUrl);
    }

    if (lowerUrl.contains('ppvservices.st') || lowerUrl.contains('ppvservices')) {
      return fixUrl(workingUrl);
    }

    if (_isOurServer(workingUrl) || workingUrl.startsWith('/') || 
        lowerUrl.contains('localhost') || lowerUrl.contains('127.0.0.1')) {
      return fixUrl(workingUrl);
    }

    // Resolver VPS correcto para fallback (category/source aware)
    String _fallbackBase() {
      if (category != null && category.isNotEmpty) return baseUrlForCategory(category);
      if (source != null && source.isNotEmpty) return baseUrlForSource(source, category);
      if (lowerUrl.contains('ppvservices') || lowerUrl.contains('ppv')) return sportsBaseUrl;
      // Auto-inferir desde la URL si no se pasó hint (gnulahd/onlypelis -> 3001, anime hosts -> 3000, doramas -> 3002)
      if (lowerUrl.contains('gnulahd') || lowerUrl.contains('onlypelis') || lowerUrl.contains('pelispedia') || lowerUrl.contains('lamovie') || lowerUrl.contains('repelishd') || lowerUrl.contains('cinehdplus') || lowerUrl.contains('nu/') ) {
        // wp.com/nu es ambiguo, pero si la URL original es gnulahd, ya se detectó vía source; fallback conservador a movies
        if (lowerUrl.contains('gnulahd') || lowerUrl.contains('onlypelis') || lowerUrl.contains('lamovie') || lowerUrl.contains('repelishd') || lowerUrl.contains('cinehdplus')) return moviesSeriesBaseUrl;
      }
      if (lowerUrl.contains('jkanime') || lowerUrl.contains('animeav1') || lowerUrl.contains('animed23') || lowerUrl.contains('animejara') || lowerUrl.contains('veranime') || lowerUrl.contains('latinoyt')) return animeBaseUrl;
      if (lowerUrl.contains('tudorama') || lowerUrl.contains('doramas')) return kdramasBaseUrl;
      return baseUrl;
    }

    const sensitiveCDNs = ['anilist.co', 'wp.com', 'animed23.com'];
    if (sensitiveCDNs.any((k) => lowerUrl.contains(k))) {
      if (kIsWeb) return '${_fallbackBase()}/api/proxy/image?url=${Uri.encodeComponent(workingUrl)}&output=webp';
      return workingUrl;
    }

    // Hosts que bloquean a images.weserv.nl (responde 302 a errorredirect y
    // la app no sigue ese redirect): ir directo al proxy del VPS, que sí los
    // sirve (doramasyt responde 200 al server). Sin este bypass, esas
    // imágenes nunca cargan en la app aunque existan.
    const weservBlockedHosts = ['doramasyt.com', 'ppvservices.st', 'static.ppvservices.st'];
    if (weservBlockedHosts.any((k) => lowerUrl.contains(k))) {
      return '${_fallbackBase()}/api/proxy/image?url=${Uri.encodeComponent(workingUrl)}&output=webp';
    }

    if (workingUrl.startsWith('http')) {
      // Fallback por defecto: el proxy del VPS con la imagen ORIGINAL.
      // Si weserv falla (dominio bloqueado, caída), redirige ahí y la imagen
      // igual carga. Un fallbackUrl explícito (otra imagen) tiene prioridad.
      final String effectiveFallback = (fallbackUrl != null && fallbackUrl.isNotEmpty)
          ? fallbackUrl
          : '${_fallbackBase()}/api/proxy/image?url=${Uri.encodeComponent(workingUrl)}&output=webp';
      final String fallbackParam = '&errorredirect=${Uri.encodeComponent(effectiveFallback)}';
      
      String params = '&output=webp&q=$targetQuality';
      if (highQuality && policy == null) {
        params += '&il';
      }
      
      if (targetWidth != null) params += '&w=$targetWidth';
      if (height != null) params += '&h=$height';
      if (targetWidth != null || height != null) params += '&fit=cover';
          
      return 'https://images.weserv.nl/?url=${Uri.encodeComponent(workingUrl)}$params$fallbackParam';
    }

    return workingUrl;
  }

  static const String search = '/api/search';
  static String searchByCategory(String category) {
    final c = category.toLowerCase();
    // Senior Fix: El servidor de anime no reconoce 'peliculas' o 'series' en el path.
    // Siempre usamos el endpoint genérico /api/search/anime para búsquedas en el puerto 3000.
    if (c == 'anime' || c == 'movie_anime') return '/api/search/anime';
    return '/api/search/$c';
  }
  static const String searchAnimeVariants = '/api/search/anime/variants';
  static const String detailAnime = '/api/detail/anime';
  static const String animeThemes = '/api/themes'; // OP/ED aparte del detail (no bloquean la ficha)
  static const String detailMovie = '/api/detail/movie';
  static const String filter = '/api/filter';
  static const String homeHero = '/api/home/hero'; // Senior Fix: Nuevo endpoint dedicado para HeroBanner
  static const String homeEditorial = '/api/home/editorial';
  static const String homeVersion = '/api/home/version'; // Senior Fix: Endpoint de sincronización ligera
  static String homeRecent(int limit) => '/api/home/recent?limit=$limit';
  static String homeTop(int limit) => '/api/home/top?limit=$limit';
  static const String schedule = '/api/schedule';
  static const String schedulePremierePing = '/api/schedule/premiere-ping';
  static const String sources = '/api/sources';
  static String subscriptions(String userId) => '/api/subscriptions/$userId';
  static const String titlesAnime = '/api/titles/anime';
  static const String titlesMovie = '/api/titles/movie';
  static const String catalogSources = '/api/catalog/sources';
  static const String extract = '/api/extract';
  static const String extractStream = '/api/extract/stream';
  static const String episodes = '/api/episodes';
  static const String cast = '/api/cast';
  static const String relations = '/api/relations';
  static const String resolveEpisode = '/api/resolve-episode';
  static const String omdbSeason = '/api/omdb/season';
  static const String omdbEpisode = '/api/omdb/episode';
  static const String health = '/api/health';
  static const String gallery = '/api/gallery';
  static const String castCredits = '/api/cast-credits';

  static String galleryUrl({int? tmdbId, String kind = 'tv', String? title, int? year}) {
    final q = <String, String>{};
    if (tmdbId != null) q['tmdbId'] = tmdbId.toString();
    q['kind'] = kind;
    if (title != null && title.isNotEmpty) q['title'] = title;
    if (year != null) q['year'] = year.toString();
    return '$gallery?${Uri(queryParameters: q).query}';
  }
}
