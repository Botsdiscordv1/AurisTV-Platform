import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:collection/collection.dart';
import '../models/playback_history.dart';
import '../models/favorite_item.dart';
import '../models/media_item.dart';
import '../models/server/search_result.dart';
import '../../core/utils/category_utils.dart';
import '../../core/api/api_endpoints.dart';
import '../../core/utils/content_logic.dart';
import '../../core/utils/string_utils.dart';
import '../../core/utils/source_utils.dart';
import 'playback_history_provider.dart';
import 'community_translation_provider.dart';

/// Lógica de Biblioteca centralizada (las 3 apps solo conectan UI).
///
/// - [contentHistoryProvider]: historial agrupado por CONTENIDO (una tarjeta
///   por obra: ver Dara-san ep7 guarda "Dara-san", no el episodio), ordenado
///   por último visionado. Incluye terminados (a diferencia de continuar viendo).
/// - Helpers puros de display (antes duplicados en Movil/TV/Web).
/// - [historyToSeed]: SearchResult seed para abrir el detalle desde historial
///   (antes duplicado 6× en los taps).
/// - [filterLibraryFavorites]: filtro por categoría de Mi Lista.

// ── Historial agrupado ──

/// Agrupa por contenido (contentId ya es por-obra; temporada/episodio van
/// aparte) quedándose con la entrada más reciente de cada obra.
List<PlaybackHistory> groupHistoryByContent(List<PlaybackHistory> histories) {
  final Map<String, PlaybackHistory> byContent = {};
  for (final h in histories) {
    final prev = byContent[h.contentId];
    if (prev == null || h.updatedAt.isAfter(prev.updatedAt)) {
      byContent[h.contentId] = h;
    }
  }
  final list = byContent.values.toList()
    ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  return list;
}

/// Todas las reproducciones agrupadas por contenido (incluye terminados).
final contentHistoryProvider =
    Provider<AsyncValue<List<PlaybackHistory>>>((ref) {
  return ref.watch(playbackHistoryStateProvider).whenData(groupHistoryByContent);
});

/// Entradas (por episodio) de un contenido dentro del historial completo.
List<PlaybackHistory> historyEntriesForContent(
    List<PlaybackHistory> histories, String contentId) {
  return histories.where((h) => h.contentId == contentId).toList();
}

// ── Display (antes inline en cada app) ──

bool libraryIsMovieish(PlaybackHistory h) =>
    isMovieLike(h.category, h.title, h.durationInMilliseconds);

/// Fuentes EXCLUSIVAMENTE de anime (nunca sirven series/películas): se usan
/// como último recurso para entradas antiguas del historial que no guardaron
/// `kind`/`type`. Ojo: no incluye hints genéricos como 'telegram', que
/// podrían clasificar como anime una serie ajena.
const List<String> _animeOnlySourceHints = [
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
  'veranime',
  'latinoyt',
];

/// Flags de categoría de una entrada del historial en minúsculas y sin vacíos.
List<String> _historyCategoryFlags(PlaybackHistory h) => [h.kind, h.type, h.category]
    .map((v) => (v ?? '').toLowerCase().trim())
    .where((v) => v.isNotEmpty)
    .toList();

/// true si la entrada pertenece a la familia anime (incluye 'movie_anime').
///
/// Cualquier flag que mencione anime manda sobre los demás: el `kind` lo pone
/// el servidor y es el más fiable cuando `category` quedó desalineada (una
/// obra abierta desde la pestaña "Series" o desde Inicio guarda
/// `category='series'` aunque su `kind` sea 'anime'). Sin flags, se apoya en
/// la fuente/URL, que en estos hints es exclusivamente anime.
bool historyIsAnime(PlaybackHistory h) {
  if (_historyCategoryFlags(h).any((t) => t.contains('anime'))) return true;
  final source = (h.source ?? '').toLowerCase();
  if (_animeOnlySourceHints.any(source.contains)) return true;
  final url = (h.url ?? '').toLowerCase();
  return url.contains('/anime/') || url.contains('jkanime');
}

bool _historyHasFlag(PlaybackHistory h, bool Function(String token) test) =>
    _historyCategoryFlags(h).any(test);

/// Filtro de Continuar Viendo por pestaña de Home (UI).
/// Centralizado en Core para que Movil/TV/Web_Desktop compartan la misma lógica.
/// - animes: familia anime ('anime', 'movie_anime' — las películas de anime
///   viven en esta pestaña).
/// - películas: movie-like SIN anime (movie_anime no se cuela aquí).
/// - series: contiene 'serie' o 'tv' SIN anime (una tarjeta con kind 'anime'
///   no debe colarse en Series aunque su category diga 'series').
/// - kdrama: contiene 'kdrama' o 'dorama' SIN anime.
/// - inicio u otro: sin filtro (muestra todo).
bool continueWatchingMatchesCategory(PlaybackHistory h, String uiCategory) {
  final bool isAnime = historyIsAnime(h);
  switch (uiCategory) {
    case 'animes':
      return isAnime;
    case 'películas':
      return !isAnime &&
          _historyHasFlag(h, (t) =>
              t.contains('movie') || t.contains('pelicula') || t.contains('película'));
    case 'series':
      return !isAnime && _historyHasFlag(h, (t) => t.contains('serie') || t.contains('tv'));
    case 'kdrama':
      return !isAnime && _historyHasFlag(h, (t) => t.contains('kdrama') || t.contains('dorama'));
    default:
      return true;
  }
}

String _firstNonEmptyTitle(List<String?> values) {
  for (final value in values) {
    final text = (value ?? '').trim();
    if (text.isNotEmpty) return text;
  }
  return '';
}

/// Título para tarjeta: limpia "Ep N •" en pelis. En series NO se antepone
/// "Ep X" (ya va en el subtítulo "T1:E7 · Título" o "T2 E7 • ...").
/// Si el historial no guardó `title` (p. ej. el player abrió sin él), cae a
/// `metadataTitle`/`episodeTitle`/`contentId` antes que al genérico "Contenido".
String libraryDisplayTitle(PlaybackHistory h) {
  final sourceTitle = h.alternativeSources
      ?.map((s) => s.title)
      .firstWhere((t) => t.trim().isNotEmpty, orElse: () => '');
  final rawTitle = _firstNonEmptyTitle([h.title, h.metadataTitle, h.episodeTitle, sourceTitle]);
  final idFallback = h.contentId.trim();
  final displayTitle = rawTitle.isNotEmpty
      ? rawTitle
      : ((idFallback.isNotEmpty && idFallback != 'unknown' && !idFallback.startsWith('http'))
          ? idFallback
          : 'Contenido');
  if (libraryIsMovieish(h)) {
    final cleaned = displayTitle
        .replaceAll(RegExp(r'^[Ee]p\s*\d+\s*[\.\-\•]\s*'), '')
        .trim();
    return cleaned.isNotEmpty ? cleaned : displayTitle;
  }
  return displayTitle;
}

/// "Quedan X" o '' si no queda nada. Con [colon] → "Quedan: X"
/// (formato de la 2ª línea de Continuar Viendo).
String libraryRemainingText(PlaybackHistory h, {bool colon = false}) {
  final remainingMs = h.durationInMilliseconds - h.positionInMilliseconds;
  if (remainingMs <= 0) return '';
  final prefix = colon ? 'Quedan: ' : 'Quedan ';
  return '$prefix${AurisStringUtils.formatRemainingTime(remainingMs)}';
}

/// Subtítulo para la sección Historial: contexto del último visionado
/// (ej. "T2 E7 • Completado", "T2 E7 • Quedan 12 min", "Completado").
String libraryHistorySubtitle(PlaybackHistory h) {
  final parts = <String>[];
  if (!libraryIsMovieish(h) && h.episode != null && h.episode!.isNotEmpty) {
    final seasonPart =
        (h.season != null && h.season! > 1) ? 'T${h.season} ' : '';
    parts.add('$seasonPart E${h.episode}');
  }
  if (h.isCompleted) {
    parts.add('Completado');
    return parts.join(' • ');
  }
  final remaining = libraryRemainingText(h);
  if (remaining.isNotEmpty) {
    parts.add(remaining);
  } else if (parts.isEmpty) {
    parts.add('Vista');
  }
  return parts.join(' • ');
}

/// Imagen para tarjeta wide (backdrop con fallback a poster).
String libraryCardImage(PlaybackHistory h) =>
    h.bannerUrl ?? h.posterUrl ?? '';

/// Imagen para la tarjeta de "Continuar Viendo": SIEMPRE 16:9.
///
/// A diferencia de [libraryCardImage] (URL cruda), esta pide al proxy el
/// recorte exacto a 16:9 (`w` + `h` + `fit=cover`), de modo que el asset que
/// llega a la tarjeta es horizontal aunque la fuente sea un póster vertical
/// (2:3). Cadena única para Movil/TV/Web: banner (thumb de episodio o
/// backdrop) si existe, si no el póster recortado.
///
/// Nota: las URLs de TMDB van directas al CDN (sin recorte en el proxy); ya
/// son16:9 los backdrops y, si fuera un póster, el propio recorte del widget
/// (BoxFit.cover en un marco 16:9) lo mantiene horizontal.
String continueCardImage(PlaybackHistory h, {required int width}) {
  final String? raw = h.bannerUrl ?? h.posterUrl;
  if (raw == null || raw.isEmpty) return '';
  return ApiEndpoints.proxyImage(
    raw,
    width: width,
    height: (width * 9 / 16).round(),
  );
}

// ── Navegación (seed centralizado) ──

/// Seed para abrir el detalle desde una entrada del historial.
/// Retorna null si no hay URL http real (el llamador abre sin seed y el
/// discovery reconstruye las fuentes; sembrar un título rompería /episodes).
SearchResult? historyToSeed(PlaybackHistory h) {
  final p = h.toUnifiedDetailParams();
  final rawSeedUrl = p.url ?? h.url ?? h.contentId;
  if (!isHttpUrl(rawSeedUrl)) return null;

  String seedUrl = cleanSeriesUrl(rawSeedUrl);
  // Sanación idéntica a toUnifiedDetailParams: descarta streams ya resueltos
  // (proxy HLS) y URLs de episodio en favor de la página real de la serie.
  if (isEpisodeUrl(seedUrl) || isResolvedStreamUrl(seedUrl)) {
    final altSeries = h.alternativeSources?.firstWhereOrNull((s) =>
        !isEpisodeUrl(s.url) && !isResolvedStreamUrl(s.url) && isHttpUrl(s.url));
    if (altSeries != null) {
      seedUrl = altSeries.url;
    }
  }

  return SearchResult(
    title: h.title ?? p.title,
    url: seedUrl,
    quality: '',
    thumbnail: h.posterUrl ?? '',
    source: h.source ?? p.source,
    kind: p.kind,
    type: p.type,
    year: h.year ?? p.year,
    metadataTitle: h.metadataTitle ?? p.metadataTitle,
    season: h.season ?? p.season,
  );
}

/// Subtítulo de Continuar Viendo en 2 líneas (no-películas):
/// line1 = "T1:E7 · Título del episodio" (o "T1:E7" sin título / genérico),
/// line2 = "Quedan X" (o null). Películas y sin episodio → (remaining, null).
/// Entrada sintética de estreno próximo → line1 "T1:E8", line2 "Estreno: ...".
({String line1, String? line2}) continueCardSubtitle(PlaybackHistory h) {
  final upcoming = h.upcomingAiringAt;
  if (upcoming != null) {
    final season = h.season ?? 1;
    final ep = h.episode ?? '';
    return (
      line1: ep.isNotEmpty ? 'T$season:E$ep' : '',
      line2: 'Estreno: ${formatAiringLabel(upcoming)}',
    );
  }
  final remaining = libraryRemainingText(h);
  if (libraryIsMovieish(h)) return (line1: remaining, line2: null);
  if (h.episode == null || h.episode!.isEmpty) {
    return (line1: remaining, line2: null);
  }
  final season = h.season ?? 1;
  final ep = h.episode!;
  final rawTitle = (h.episodeTitle ?? '').trim();
  // Un genérico guardado ("Episodio 1") equivale a sin título.
  final epTitle = CommunityTranslationManager.isGenericTitle(rawTitle) ? '' : rawTitle;
  final line1 =
      epTitle.isNotEmpty ? 'T$season:E$ep · $epTitle' : 'T$season:E$ep';
  final remaining2 = libraryRemainingText(h, colon: true);
  return (line1: line1, line2: remaining2.isNotEmpty ? remaining2 : null);
}

/// "hoy 21:30", "mañana 21:30" o "jue 16 oct · 21:30" en hora local.
String formatAiringLabel(int airingAtSeconds, {DateTime? now}) {
  final air = DateTime.fromMillisecondsSinceEpoch(airingAtSeconds * 1000);
  final current = now ?? DateTime.now();
  final time =
      '${air.hour.toString().padLeft(2, '0')}:${air.minute.toString().padLeft(2, '0')}';
  bool sameDay(DateTime d) =>
      d.year == air.year && d.month == air.month && d.day == air.day;
  if (sameDay(current)) return 'Hoy $time';
  if (sameDay(current.add(const Duration(days: 1)))) return 'Mañana $time';
  const weekdays = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];
  const months = [
    'ene', 'feb', 'mar', 'abr', 'may', 'jun',
    'jul', 'ago', 'sep', 'oct', 'nov', 'dic'
  ];
  return '${weekdays[air.weekday - 1]} ${air.day} ${months[air.month - 1]} · $time';
}

// ── Mi Lista ──

/// Aplana SearchResults (con `sources` anidadas o simples) a SourceItems
/// únicos. Para guardar en favoritos lo que search/home ya traían.
List<SourceItem> flattenSources(List<SearchResult> results) {
  final out = <SourceItem>[];
  final seen = <String>{};
  for (final r in results) {
    final items = r.sources.isNotEmpty
        ? r.sources
        : [
            SourceItem(
                source: r.source,
                url: r.url,
                quality: r.quality,
                slug: r.slug,
                type: r.type)
          ];
    for (final s in items) {
      if (s.source.isEmpty || s.url.isEmpty) continue;
      if (seen.add('${s.source}|${s.url}')) out.add(s);
    }
  }
  return out;
}

/// Constructor centralizado de FavoriteItem (antes copiado en cada detalle).
FavoriteItem buildFavoriteItem({
  required String id,
  required String title,
  String posterUrl = '',
  String bannerUrl = '',
  String category = '',
  String source = '',
  String url = '',
  String? kind,
  int? year,
  String? type,
  int? season,
  List<SourceItem> sources = const [],
  required String profileId,
}) =>
    FavoriteItem(
      id: id,
      title: title,
      posterUrl: posterUrl,
      bannerUrl: bannerUrl,
      category: category,
      source: source,
      url: url,
      addedAt: DateTime.now(),
      profileId: profileId,
      kind: kind,
      year: year,
      type: type,
      season: season,
      sources: sources,
    );

/// FavoriteItem desde una entrada del historial.
FavoriteItem favoriteFromHistory(PlaybackHistory h, String profileId) =>
    buildFavoriteItem(
      id: h.contentId,
      title: h.title ?? 'Contenido',
      posterUrl: h.posterUrl ?? '',
      bannerUrl: h.bannerUrl ?? '',
      category: h.category ?? '',
      source: h.source ?? '',
      url: h.url ?? h.contentId,
      kind: h.kind,
      year: h.year,
      type: h.type,
      season: h.season,
      sources: flattenSources(h.alternativeSources ?? const []),
      profileId: profileId,
    );

/// FavoriteItem desde un MediaItem (top10, secciones, etc.).
FavoriteItem favoriteFromMedia(MediaItem m, String profileId) =>
    buildFavoriteItem(
      id: m.id,
      title: m.title,
      posterUrl: m.posterUrl,
      bannerUrl: m.bannerUrl ?? '',
      category: m.type.name,
      source: m.source,
      url: m.detailUrl ?? m.id,
      kind: m.card?.kind ?? m.type.name,
      year: m.year,
      type: m.card?.type ?? m.type.name,
      sources: m.card != null ? flattenSources([m.card!]) : const [],
      profileId: profileId,
    );

/// Seed para abrir el detalle desde un favorito (null si no hay URL http).
/// Lleva la lista completa guardada → paridad con abrir desde search/home.
SearchResult? seedFromFavorite(FavoriteItem f) {
  if (!isHttpUrl(f.url)) return null;
  return SearchResult(
    title: f.title,
    url: f.url,
    quality: '',
    thumbnail: f.posterUrl,
    source: f.source,
    kind: f.kind,
    type: f.type,
    year: f.year,
    season: f.season,
    sources: f.sources,
  );
}

/// Filtro por categoría de favoritos (hints antes duplicados por app).
List<FavoriteItem> filterLibraryFavorites(
    List<FavoriteItem> favorites, String filter) {
  if (filter == 'todos') return favorites;
  const kdramaHints = ['tudorama', 'doramasyt', 'doramasmp4', 'pandrama', 'doramashoy'];
  const animeHints = [
    'jkanime',
    'animeav1',
    'aniyae',
    'animelatino',
    'fiuzidragon',
    'animed23',
    'animejara',
    'katanime',
    'animegratis'
  ];
  const movieHints = ['gnula', 'gnulahd'];
  return favorites.where((f) {
    final source = f.source.toLowerCase();
    final cat = f.category.toLowerCase();
    if (filter == 'kdrama') return kdramaHints.any(source.contains);
    if (filter == 'anime') {
      return animeHints.any(source.contains) ||
          (movieHints.any(source.contains) && cat.contains('anime'));
    }
    if (filter == 'peliculas') {
      return (cat.contains('movie') ||
              cat.contains('pelicula') ||
              movieHints.any(source.contains)) &&
          !cat.contains('anime');
    }
    if (filter == 'series') return cat.contains('serie') || cat.contains('tv');
    return false;
  }).toList();
}
