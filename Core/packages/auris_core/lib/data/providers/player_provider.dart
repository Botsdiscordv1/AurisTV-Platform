import 'package:flutter/foundation.dart' show kIsWeb, debugPrint;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart';
import '../../auris_core.dart';

final animeDetailProvider =
    FutureProvider.family<AnimeDetail?, AnimeDetailParams>((ref, params) async {
  final repo = ref.watch(aurisRepositoryProvider);
  return repo.getAnimeDetail(
    title: params.title,
    malId: params.malId,
    metadataTitle: params.metadataTitle,
    year: params.year,
    season: params.season,
    kind: params.kind,
    url: params.url,
    type: params.type,
    imgSize: 'original', // Senior Fix: Calidad máxima para detalles
  );
});

final movieDetailProvider =
    FutureProvider.family<MovieDetail?, MovieDetailParams>((ref, params) async {
  final repo = ref.watch(aurisRepositoryProvider);
  return repo.getMovieDetail(
    title: params.title,
    year: params.year,
    metadataTitle: params.metadataTitle,
    url: params.url,
    type: params.type,
    category: params.category,
    server: params.server,
    kind: params.kind,
    imgSize: 'original', // Senior Fix: Calidad máxima para detalles
  );
});

/// Orquestador unificado de detalles. Decide si consultar el servidor de Anime
/// o el de Películas/Series basándose en metadatos y categorías.
final unifiedContentDetailProvider =
    FutureProvider.family<ContentDetailResponse?, UnifiedDetailParams>((ref, params) async {
  ref.keepAlive();

  if (params.source == 'ppv' || params.category == 'live' || params.kind == 'sports' || (params.url != null && params.url!.contains('/embed/'))) {
    Future.microtask(() {
      final context = ref.read(navigatorKeyProvider).currentContext;
      if (context != null && context.mounted) {
        final initialSource = params.initialSources?.firstOrNull;
        final channelsList = initialSource?.sources != null
            ? initialSource!.sources.map((s) => {'name': s.quality, 'url': s.url, 'source': s.source}).toList()
            : <Map<String, dynamic>>[];

        final sportsEvent = ContentSports(
          id: params.url ?? '',
          title: params.title,
          posterUrl: initialSource?.thumbnail ?? '',
          bannerUrl: initialSource?.banner ?? initialSource?.thumbnail ?? '',
          synopsis: initialSource?.synopsis,
          league: initialSource?.status,
          sportLabel: initialSource?.quality,
          channels: channelsList,
          source: params.source,
        );

        debugPrint('[unifiedContentDetailProvider] Intercepted sports event -> Opening ContentSportScreen for: "${sportsEvent.title}" (Channels: ${sportsEvent.channels.length})');
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => ContentSportScreen(event: sportsEvent),
          ),
        );
      }
    });
    return null;
  }

  final repo = ref.watch(aurisRepositoryProvider);

  // 1. Identificar el servidor de origen real basándose en la fuente (source)
  const metadataSourceHints = {'anilist', 'tmdb', 'trakt', 'mal', 'jikan'};
  final isMetadataSource = params.source.isNotEmpty &&
      metadataSourceHints.contains(params.source.toLowerCase());

  final String? sourceServer = (params.source.isNotEmpty && !isMetadataSource)
      ? ApiEndpoints.baseUrlForSource(params.source)
      : null;

  final bool isFromAnimeServer = sourceServer == ApiEndpoints.animeBaseUrl;
  final bool isFromMovieServer = sourceServer == ApiEndpoints.moviesSeriesBaseUrl || 
                                sourceServer == ApiEndpoints.kdramasBaseUrl;

  final String? rawKind = params.kind?.toLowerCase();
  final String? rawType = params.type?.toLowerCase();

  // Senior Decision: la FUENTE manda sobre el kind para elegir servidor.
  // El kind es ambiguo entre servidores (OnlyPelis marca animes con kind
  // 'anime' viviendo en movies); el source guardado es el dato fiel.
  final bool isExplicitAnimeKind = rawKind == 'anime' || rawKind == 'movie_anime' || rawKind == 'tv_anime';
  final bool isExplicitMovieSeriesKind = rawKind == 'movie' || rawKind == 'series' || rawKind == 'pelicula';
  final bool isExplicitKdramaKind = rawKind == 'kdrama' || rawKind == 'dorama' || rawKind == 'movie_dorama' || rawKind == 'dorama_movie' || rawKind == 'movie_kdrama';

  // 1. Determinar el servidor objetivo. Orden: hint explícito > nombre de
  // fuente (canónico) > kind. El kind solo no basta: OnlyPelis/Gnula sirven
  // series animadas en movies aunque su kind sea 'anime', y el historial
  // guarda el source real del visionado.
  String? effectiveBaseUrl;
  String technicalCategory = params.category.toLowerCase().trim();

  final String? hintedServer = (params.source.isNotEmpty && !isMetadataSource)
      ? ApiEndpoints.baseUrlForSourceOrNull(params.source)
      : null;

  if (hintedServer != null) {
    effectiveBaseUrl = hintedServer;
  } else if (isExplicitAnimeKind || rawType == 'anime' || rawType == 'movie_anime') {
    effectiveBaseUrl = ApiEndpoints.animeBaseUrl;
    technicalCategory = (rawKind == 'movie_anime' || rawType == 'movie_anime') ? 'movie_anime' : 'anime';
  } else if (isExplicitMovieSeriesKind || rawType == 'movie' || rawType == 'series') {
    effectiveBaseUrl = ApiEndpoints.moviesSeriesBaseUrl;
    technicalCategory = (rawKind == 'movie' || rawKind == 'pelicula' || rawType == 'movie') ? 'movie' : 'series';
  } else if (isExplicitKdramaKind) {
    effectiveBaseUrl = ApiEndpoints.kdramasBaseUrl;
    technicalCategory = (rawKind == 'movie_dorama' || rawKind == 'dorama_movie' || rawKind == 'movie_kdrama') ? 'movie_dorama' : 'kdrama';
  } else {
    // Fallback a source o categoría
    effectiveBaseUrl = sourceServer ?? ApiEndpoints.baseUrlForCategory(params.category);
  }

  AnimeDetail? anime;
  MovieDetail? movie;

  // 2. Determinar lógica de procesamiento (Anime vs Película/Serie)
  final bool isStrictAnime = effectiveBaseUrl == ApiEndpoints.animeBaseUrl;

  final bool isMovieFormat = rawKind == 'movie' || 
                             rawKind == 'pelicula' || 
                             rawKind == 'movie_anime' ||
                             rawKind == 'movie_dorama' ||
                             rawKind == 'dorama_movie' ||
                             rawKind == 'movie_kdrama' ||
                             rawType == 'movie_anime' ||
                             rawType == 'movie_dorama' ||
                             rawType == 'movie' ||
                             // La propia categoría 'movie_anime' o 'movie_dorama' basta para forzar
                             // getMovieDetail aunque el card traiga kind/type genérico
                             params.category.toLowerCase().trim() == 'movie_anime' ||
                             params.category.toLowerCase().trim() == 'movie_dorama';

  // Senior Fix: Extraer año explícito desde los parámetros o inferirlo del título ("Movie (2009)") o URL si es nulo
  int? effectiveYear = params.year;
  if (effectiveYear == null) {
    final titleMatch = RegExp(r'[\(\[]?((?:19|20)\d{2})[\)\]]?').firstMatch(params.title);
    if (titleMatch != null) {
      effectiveYear = int.tryParse(titleMatch.group(1)!);
    } else if (params.url != null) {
      final urlMatch = RegExp(r'-(19\d{2}|20\d{2})(?:/|$)').firstMatch(params.url!);
      if (urlMatch != null) {
        effectiveYear = int.tryParse(urlMatch.group(1)!);
      }
    }
  }

  // Senior Decision: Si el formato es una película (incluyendo movie_anime), 
  // debemos usar obligatoriamente getMovieDetail para mapear la estructura cinematográfica 
  // (runtime, cast, plataformas) en lugar de la estructura capitulada de series de anime.
  if (isMovieFormat) {
    // Si el servidor efectivo es el de anime (para movie_anime) o se resolvió pelis/series
    movie = await repo.getMovieDetail(
      title: cleanTitleForDisplay(stripSeasonSuffix(params.title)),
      year: effectiveYear,
      metadataTitle: params.metadataTitle != null ? cleanTitleForDisplay(stripSeasonSuffix(params.metadataTitle!)) : null,
      url: params.url,
      type: params.type,
      category: technicalCategory,
      server: effectiveBaseUrl,
      kind: params.kind ?? 'movie',
      imgSize: 'original',
    );
  } else if (isStrictAnime) {
    // Consulta al servidor de anime para series de TV
    anime = await repo.getAnimeDetail(
      title: cleanTitleForDisplay(stripSeasonSuffixKeepPart(params.title)),
      metadataTitle: params.metadataTitle != null ? cleanTitleForDisplay(stripSeasonSuffixKeepPart(params.metadataTitle!)) : null,
      year: effectiveYear,
      season: params.season,
      kind: params.kind ?? 'anime',
      url: params.url,
      type: params.type,
      server: effectiveBaseUrl,
      imgSize: 'original',
      
    );
  } else {
    movie = await repo.getMovieDetail(
      title: cleanTitleForDisplay(stripSeasonSuffix(params.title)),
      year: effectiveYear,
      metadataTitle: params.metadataTitle != null ? cleanTitleForDisplay(stripSeasonSuffix(params.metadataTitle!)) : null,
      url: params.url,
      type: params.type,
      category: technicalCategory,
      server: effectiveBaseUrl,
      kind: params.kind ?? (technicalCategory == 'movie' ? 'movie' : 'series'),
      imgSize: 'original',
    );
  }

  // Definición clara de la categoría efectiva y formato cinematográfico
  final bool isEffectiveMovie = isMovieFormat || 
                               (movie?.isMovie ?? false) || 
                               anime?.format?.toLowerCase() == 'movie' ||
                               anime?.kind?.toLowerCase() == 'movie';

  final String trueCategory = anime != null
      ? (isEffectiveMovie ? 'movie' : 'anime')
      : (movie != null
          ? (movie.isMovie ? 'movie' : 'series')
          : params.category);

  return ContentDetailResponse(
    anime: anime,
    movie: movie,
    isMovieish: isEffectiveMovie,
    effectiveCategory: trueCategory,
  );
});

class ContentDetailResponse {
  final AnimeDetail? anime;
  final MovieDetail? movie;
  final bool isMovieish;
  final String effectiveCategory;

  ContentDetailResponse({
    this.anime,
    this.movie,
    required this.isMovieish,
    required this.effectiveCategory,
  });

  /// Devuelve el detalle "principal" basándose en la clasificación.
  dynamic get main => isMovieish ? (movie ?? anime) : (anime ?? movie);

  String? get releaseStatus => anime?.releaseStatus ?? movie?.releaseStatus;
  String? get releaseDate => anime?.releaseDate ?? movie?.releaseDate;
  String? get releaseTimestamp => anime?.releaseTimestamp ?? movie?.releaseTimestamp;
}

final activeContentSourcesProvider = StateProvider<List<SearchResult>>((ref) => []);

class ExtractParams {
  final String url;
  final String source;
  final String? category;
  final String? episode;
  const ExtractParams({required this.url, required this.source, this.category, this.episode});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExtractParams &&
          url == other.url &&
          source == other.source &&
          category == other.category &&
          episode == other.episode;

  @override
  int get hashCode => Object.hash(url, source, category, episode);
}

final extractStreamProvider =
    StreamProvider.autoDispose.family<ExtractResult, ExtractParams>((ref, params) {
  if (params.source == 'ppv' || params.source == 'sport' || params.source == 'live' ||
      params.url.contains('/embed/') ||
      params.source == 'YouTube' || params.url.contains('youtube.com') || params.url.contains('youtu.be') ||
      params.source == 'Themes' || params.url.contains('animethemes.moe')) {
    final Map<String, String> headers = params.url.contains('animethemes.moe')
        ? {'Referer': 'https://animethemes.moe/'}
        : const {};
    return Stream.value(ExtractResult(url: params.url, headers: headers));
  }

  // Senior Fix (SSE): NO cancelar el cancelToken al dispose del provider.
  // El provider se destruye y recrea durante rebuilds (p.ej. cuando el player
  // se inicializa con el 1er track), lo que mataba la conexión SSE y perdía
  // los streams restantes. El stream SSE se cierra solo cuando el servidor
  // envía el evento "done".
  final CancelToken cancelToken = CancelToken();

  final repo = ref.watch(aurisRepositoryProvider);
  final settings = ref.watch(settingsProvider);
  final String pref = settings.preferredLanguage.toLowerCase();
  final String targetLang = pref == 'latino' ? 'LAT' : (pref == 'castellano' ? 'CAST' : 'SUB');

  return repo.extractVideoStream(
    params.url,
    params.source,
    category: params.category,
    preferredLang: targetLang,
    direct: !kIsWeb,
    cancelToken: cancelToken,
  );
});

final extractProvider =
    FutureProvider.autoDispose.family<ExtractResult, ExtractParams>((ref, params) async {
  if (params.source == 'ppv' || params.source == 'sport' || params.source == 'live' ||
      params.url.contains('/embed/') ||
      params.source == 'YouTube' || params.url.contains('youtube.com') || params.url.contains('youtu.be') ||
      params.source == 'Themes' || params.url.contains('animethemes.moe')) {
    final Map<String, String> headers = params.url.contains('animethemes.moe')
        ? {'Referer': 'https://animethemes.moe/'}
        : const {};
    return ExtractResult(url: params.url, headers: headers);
  }
  final CancelToken cancelToken = CancelToken();
  ref.onDispose(() => cancelToken.cancel('Provider disposed'));
  
  final repo = ref.watch(aurisRepositoryProvider);
  final result = await repo.extractVideo(
    params.url, 
    params.source, 
    category: params.category, 
    direct: !kIsWeb,
    cancelToken: cancelToken,
  );
  // Preferir el stream directo sobre los embeds y respetar el idioma: sin
  // esto el primer embed que llega quedaba fijado en `result.url` y TV/Web
  // terminaban abriendo la página del embed.
  final settings = ref.watch(settingsProvider);
  final String pref = settings.preferredLanguage.toLowerCase();
  final String targetLang = pref == 'latino' ? 'LAT' : (pref == 'castellano' ? 'CAST' : 'SUB');
  return rankExtractResult(result, preferredLang: targetLang);
});

/// Senior Cache: Almacena la extracción del siguiente episodio para carga instantánea.
final nextEpisodePreloadProvider = StateProvider<ExtractResult?>((ref) => null);

/// Para qué (url de página + episodio) es el preload vigente. Sin esto, un
/// preload stale se consumía como válido: precargó E6, el usuario saltó a E8
/// y el popup "siguiente" (E9) reproducía E6.
final nextEpisodePreloadTargetProvider =
    StateProvider<({String url, int episode})?>((ref) => null);

/// Senior Prefetch Logic: Gestiona la extracción proactiva del siguiente contenido.
final playerPreloadControllerProvider = Provider((ref) => PlayerPreloadController(ref));

class PlayerPreloadController {
  final Ref ref;
  PlayerPreloadController(this.ref);

  bool _isPreloading = false;
  String? _lastPreloadedUrl;

  /// Dispara la extracción del siguiente episodio si aún no se ha hecho.
  Future<void> triggerNextPreload({
    required String currentSource,
    required String? currentEpisode,
    required int? totalEpisodes,
    required String currentSourceUrl,
    String? category,
  }) async {
    if (_isPreloading || currentEpisode == null) return;
    
    final int? currentNum = int.tryParse(currentEpisode);
    if (currentNum == null) return;
    
    final int nextNum = currentNum + 1;
    if (totalEpisodes != null && nextNum > totalEpisodes) return;

    final sources = ref.read(activeContentSourcesProvider);
    final baseSource = findSourceByName(sources, currentSource);
    
    if (baseSource != null) {
      final nextUrl = buildEpisodeUrl(baseSource.url, baseSource.source, nextNum);
      if (nextUrl == _lastPreloadedUrl) return;

      // Senior Fix (Issue #8): Validar URL antes de intentar extract
      if (nextUrl.isEmpty || !nextUrl.startsWith('http')) {
        debugPrint('[PlayerPreload] Invalid URL for next episode: $nextUrl');
        return;
      }

      _isPreloading = true;
      try {
        final repo = ref.read(aurisRepositoryProvider);
        final extract = await repo.extractVideo(
          nextUrl, 
          baseSource.source, 
          category: category, 
          direct: !kIsWeb
        );
        // Igual que en extractProvider: si el preload llega con el embed
        // primero, al consumirlo se reproduciría el embed en vez del directo.
        final settings = ref.read(settingsProvider);
        final String pref = settings.preferredLanguage.toLowerCase();
        final String targetLang = pref == 'latino' ? 'LAT' : (pref == 'castellano' ? 'CAST' : 'SUB');
        ref.read(nextEpisodePreloadProvider.notifier).state =
            rankExtractResult(extract, preferredLang: targetLang);
        ref.read(nextEpisodePreloadTargetProvider.notifier).state =
            (url: nextUrl, episode: nextNum);
        _lastPreloadedUrl = nextUrl;
      } catch (e) {
        debugPrint('[PlayerPreload] Error pre-fetching next episode: $e');
      } finally {
        _isPreloading = false;
      }
    }
  }

  void clearPreload() {
    ref.read(nextEpisodePreloadProvider.notifier).state = null;
    ref.read(nextEpisodePreloadTargetProvider.notifier).state = null;
    _lastPreloadedUrl = null;
    _isPreloading = false;
  }
}
