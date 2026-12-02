import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:collection/collection.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';

import '../models/server/anime_detail.dart';
import '../models/server/movie_detail.dart';
import '../models/server/search_result.dart';
import '../models/server/detail_params.dart';
import '../models/server/episodes_response.dart';
import '../models/server/shared_models.dart';
import '../models/unified_content_state.dart';
import '../providers/content_providers.dart';
import '../providers/community_translation_provider.dart';
import '../providers/player_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/playback_history_provider.dart';
import '../../core/api/providers.dart';
import '../../core/api/api_endpoints.dart';
import '../../core/utils/content_logic.dart';
import '../../core/utils/category_utils.dart';
import '../../core/utils/source_utils.dart';

/// Gestiona la entrada del usuario de forma ultra-estable.
class _UnifiedContentInput {
  final int season;
  final String? manualKey;
  final String? frozenKey;

  _UnifiedContentInput({required this.season, this.manualKey, this.frozenKey});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _UnifiedContentInput &&
          season == other.season &&
          manualKey == other.manualKey &&
          frozenKey == other.frozenKey;

  @override
  int get hashCode => Object.hash(season, manualKey, frozenKey);

  _UnifiedContentInput copyWith({int? season, String? manualKey, String? frozenKey}) {
    return _UnifiedContentInput(
      season: season ?? this.season,
      manualKey: manualKey ?? this.manualKey,
      frozenKey: frozenKey ?? this.frozenKey,
    );
  }
}

class _UnifiedContentInputNotifier extends StateNotifier<_UnifiedContentInput> {
  _UnifiedContentInputNotifier(int initialSeason, String? initialKey)
      : super(_UnifiedContentInput(season: initialSeason, frozenKey: initialKey));

  void setSeason(int season, String? resetFrozen) {
    if (state.season == season) return;
    state = _UnifiedContentInput(season: season, frozenKey: resetFrozen);
  }

  void setSource(SearchResult source) {
    state = state.copyWith(manualKey: '${source.source}|${source.url}');
  }

  void freeze(SearchResult source) {
    if (state.frozenKey != null) return;
    state = state.copyWith(frozenKey: '${source.source}|${source.url}');
  }
}

final _inputProvider = StateNotifierProvider.autoDispose
    .family<_UnifiedContentInputNotifier, _UnifiedContentInput, UnifiedDetailParams>((ref, params) {
  // La temporada solo se infiere de la URL (es lo que el server respeta). El
  // título NO manda: "Part 2"/"Act II" en el nombre hacía pedir una temporada
  // que el server re-resolvía sustituyendo la URL del cour por la temporada
  // completa. En corts (URL "-part-N") tampoco se infiere del título.
  final initialSeason = params.season ??
      seasonFromUrl(params.url) ??
      (urlIsCourPage(params.url) ? null : extractSeason(params.title)) ??
      1;
  String? seedKey;
  if (params.initialSources?.isNotEmpty ?? false) {
    seedKey = '${params.initialSources!.first.source}|${params.initialSources!.first.url}';
  }
  return _UnifiedContentInputNotifier(initialSeason, seedKey);
});

/// --- PROVEEDOR DE OP/ED (fuera del detail: no bloquean la ficha) ---
class AnimeThemesParams {
  final String title;
  final String? english;
  final String? nativeTitle;

  const AnimeThemesParams({required this.title, this.english, this.nativeTitle});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AnimeThemesParams &&
          title == other.title &&
          english == other.english &&
          nativeTitle == other.nativeTitle;

  @override
  int get hashCode => Object.hash(title, english, nativeTitle);
}

/// OP/ED vía /api/themes (cache 7d en el server). Nunca bloquea el detail:
/// si AnimeThemes está caído devuelve vacío y reintenta la próxima vez.
final animeThemesProvider = FutureProvider.autoDispose
    .family<AnimeThemesData, AnimeThemesParams>((ref, p) async {
  final repo = ref.read(aurisRepositoryProvider);
  return repo.getAnimeThemes(
    title: p.title,
    english: p.english,
    native_: p.nativeTitle,
  );
});

/// --- RELATIONS MULTI-FUENTE (PROGRESIVAS) ---
/// Clave de dedupe: título normalizado (sin "(Serie)", sin acentos/puntuación).
String _relationDedupeKey(RelatedInfo rel) => rel.title
    .replaceAll(RegExp(r'\s*\([Ss]erie\)'), '')
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]'), '');

/// Clasifica relaciones crudas en el mapa de UI (franchise/similar/recommended).
UnifiedRelationsMap classifyUnifiedRelations(Iterable<RelatedInfo> relations) {
  final Map<String, RelatedInfo> franchiseMap = {};
  final Map<String, RelatedInfo> similarMap = {};
  final Map<String, RelatedInfo> recommendedMap = {};
  for (var rel in relations) {
    final key = _relationDedupeKey(rel);
    final type = rel.relation.toLowerCase();
    final bool isStrictFranchise = rel.category == 'franquicia' ||
        type.contains('precuela') ||
        type.contains('secuela') ||
        type.contains('historia paralela') ||
        type.contains('ova') ||
        type.contains('ona') ||
        type.contains('spin-off');
    final bool isSimilar = rel.category == 'relacionado' ||
        type.contains('similar') ||
        type.contains('género');
    if (isStrictFranchise) {
      franchiseMap[key] = rel;
    } else if (isSimilar) {
      similarMap[key] = rel;
    } else {
      recommendedMap[key] = rel;
    }
  }
  return {
    'franchise': franchiseMap.values.toList(),
    'similar': similarMap.values.toList(),
    'recommended': recommendedMap.values.toList(),
  };
}

/// Notifier multi-fuente: lanza `getRelations` para cada fuente del detalle
/// EN PARALELO y fusiona progresivamente (dedupe first-wins por título
/// normalizado) conforme llega cada respuesta. No espera a que terminen todas.
/// Idempotente: `updateSources` solo lanza fuentes cuya clave `source|url`
/// no se haya lanzado aún.
class _MultiSourceRelationsNotifier
    extends StateNotifier<AsyncValue<UnifiedRelationsMap>> {
  final Ref ref;
  final Map<String, RelatedInfo> _all = {};
  final Set<String> _launched = {};
  int _pending = 0;
  bool _emittedFirst = false;

  _MultiSourceRelationsNotifier(this.ref) : super(const AsyncValue.loading());

  void updateSources(List<SearchResult> sources,
      {required String category, required bool isAnimeCategory}) {
    if (!mounted) return;
    final repo = ref.read(aurisRepositoryProvider);
    for (final src in sources) {
      if (src.url.isEmpty) continue;
      final key = '${src.source}|${src.url}';
      if (!_launched.add(key)) continue;
      _pending++;
      repo
          .getRelations(
            src.url,
            source: isAnimeCategory ? src.source : null,
            category: category,
          )
          .timeout(const Duration(seconds: 10))
          .then((relList) {
            if (!mounted) return;
            _pending--;
            if (relList.isNotEmpty) {
              for (var rel
                  in relList.map((r) => r.copyWith(source: src.source))) {
                _all.putIfAbsent(_relationDedupeKey(rel), () => rel);
              }
              _emittedFirst = true;
              state = AsyncValue.data(classifyUnifiedRelations(_all.values));
            } else if (!_emittedFirst && _pending == 0) {
              _emittedFirst = true;
              state = const AsyncValue.data({});
            }
          })
          .catchError((_) {
            if (!mounted) return;
            _pending--;
            if (!_emittedFirst && _pending == 0) {
              _emittedFirst = true;
              state = const AsyncValue.data({});
            }
          });
    }
    // Ninguna fuente válida lanzada → estado vacío (no quedarse en loading).
    if (_pending == 0 && !_emittedFirst && _launched.isEmpty) {
      state = const AsyncValue.data({});
    }
  }
}

/// Relations multi-fuente progresivas (todas las fuentes en paralelo, fusión
/// conforme llega cada una). Compartido por las 3 apps vía unifiedContentProvider.
final multiSourceRelationsProvider = StateNotifierProvider.autoDispose<
    _MultiSourceRelationsNotifier, AsyncValue<UnifiedRelationsMap>>((ref) {
  return _MultiSourceRelationsNotifier(ref);
});

/// Notifier multi-fuente de temporadas: sondea livianamente (`fast=1`) el total
/// de temporadas de todas las fuentes descubiertas en paralelo para detectar
/// reactivamente si alguna fuente suplementaria (ej. VerAnime) trae `totalSeasons > 1`.
class _MultiSourceSeasonsNotifier extends StateNotifier<int> {
  final Ref ref;
  final Set<String> _launched = {};
  int _maxSeasons = 1;

  _MultiSourceSeasonsNotifier(this.ref) : super(1);

  void updateSources(List<SearchResult> sources, {
    required String category,
    required String title,
    String? fullTitle,
    int? year,
  }) {
    if (!mounted) return;
    final repo = ref.read(aurisRepositoryProvider);
    for (final src in sources) {
      if (src.url.isEmpty) continue;
      final key = '${src.source}|${src.url}';
      if (!_launched.add(key)) continue;

      repo.getEpisodes(
        src.url,
        src.source,
        category: category,
        title: title,
        fullTitle: fullTitle,
        year: year,
        fast: true,
      ).timeout(const Duration(seconds: 10)).then((epRes) {
        if (!mounted) return;
        final epSeasonsCount = epRes.seasons.isNotEmpty
            ? epRes.seasons.map((s) => s.number).fold(epRes.seasons.length, max)
            : (epRes.totalSeasons ?? 1);
        final discoveredSeasons = max(epRes.totalSeasons ?? 1, epSeasonsCount);
        if (discoveredSeasons > _maxSeasons) {
          _maxSeasons = discoveredSeasons;
          state = _maxSeasons;
        }
      }).catchError((_) {});
    }
  }
}

final multiSourceSeasonsProvider = StateNotifierProvider.autoDispose<
    _MultiSourceSeasonsNotifier, int>((ref) {
  return _MultiSourceSeasonsNotifier(ref);
});

/// --- PROVEEDOR MAESTRO UNIFICADO (V14 - SELECTION LOCK) ---
final unifiedContentProvider = Provider.autoDispose
    .family<UnifiedContentState, UnifiedDetailParams>((ref, params) {
  
  final input = ref.watch(_inputProvider(params));
  final inputNotifier = ref.read(_inputProvider(params).notifier);

  // 1. Metadatos
  final detailAsync = ref.watch(unifiedContentDetailProvider(params.copyWith(season: input.season)));

  // 2. Fuentes suplementarias
  final sourcesParams = DiscoveredSourcesParams(
    title: stripSeasonSuffix(params.title),
    metadataTitle: params.metadataTitle != null ? stripSeasonSuffix(params.metadataTitle!) : null,
    category: params.category,
    kind: params.kind,
    year: params.year,
    season: input.season,
    source: params.source,
    url: params.url ?? '',
    type: params.type,
    initialSources: params.initialSources,
  );
  final discovered = ref.watch(discoveredSourcesProvider(sourcesParams));

  // 3. Mezcla Determinística
  final List<SearchResult> allSources = [];
  final Set<String> seen = {};

  void add(SearchResult s) {
    // Fuente no reproducible: rutas relativas de API (/api/detail/movie?title=…)
    // o títulos guardados en `url` no pasan la validación de seguridad del extract
    // ("[SECURITY] URL con esquema no permitido") y nunca van a poder sonar.
    // Fuera de la lista: si hay fuentes reales (búsqueda/tarjeta) se usan esas.
    if (!isHttpUrl(s.url)) return;
    final key = '${s.source}|${s.url}';
    if (seen.add(key)) {
      if (isSeasonUnified(s.source)) {
        final base = s.url.split('#')[0];
        allSources.add(s.copyWith(url: '$base#season-${input.season}'));
      } else {
        allSources.add(s);
      }
    }
  }

  // Expandir fuentes curadas: cada SearchResult trae sus `sources` anidadas
  // (calendario). Hay que desplegarlas en chips individuales; si no, solo
  // queda 1 chip (la fuente primaria).
  if (params.initialSources != null) {
    for (final r in params.initialSources!) {
      final items = r.sources.isNotEmpty
          ? r.sources
          : [SourceItem(source: r.source, url: r.url, quality: r.quality, slug: r.slug, type: r.type)];
      for (final s in items) {
        if (s.source.isEmpty || s.source.toUpperCase() == 'TMDB' || s.source.toUpperCase() == 'ANILIST' || s.source.toUpperCase() == 'TRAKT') continue;
        if (s.url.isEmpty || RegExp(r'^\d+$').hasMatch(s.url.trim())) continue;
        add(r.copyWith(source: s.source, url: s.url, quality: s.quality, slug: s.slug, type: s.type));
      }
      // Senior Safety Guard: si r.source y r.url son válidos y r.sources no contenía
      // la fuente primaria de r, asegurar que se agregue para no perder la fuente original.
      if (r.source.isNotEmpty && r.url.isNotEmpty &&
          !items.any((s) => s.source == r.source && s.url == r.url) &&
          r.source.toUpperCase() != 'TMDB' && r.source.toUpperCase() != 'ANILIST' && r.source.toUpperCase() != 'TRAKT' &&
          !RegExp(r'^\d+$').hasMatch(r.url.trim())) {
        add(r);
      }
    }
  }
  for (final s in discovered) {
    if (s.source.isEmpty || s.url.isEmpty || RegExp(r'^\d+$').hasMatch(s.url.trim())) continue;
    add(s);
  }
  allSources.sort((a, b) => sourceDisplayRank(a.source).compareTo(sourceDisplayRank(b.source)));

  // Auto-enriquecer el historial de reproducción con todas las fuentes completas del detalle
  if (allSources.isNotEmpty) {
    Future.microtask(() {
      try {
        final contentId = params.url ?? params.title;
        ref.read(playbackHistoryStateProvider.notifier).updateSourcesForContent(contentId, params.title, allSources);
      } catch (_) {}
    });
  }

  // 4. Bloqueo de Selección (Freeze)
  if (input.frozenKey == null && allSources.isNotEmpty) {
    Future.microtask(() => inputNotifier.freeze(allSources.first));
  }

  // 5. Selección Inmutable (Manual > Congelada > Primera)
  final effectiveKey = input.manualKey ?? input.frozenKey;
  final selected = (effectiveKey != null) 
      ? (allSources.firstWhereOrNull((s) => '${s.source}|${s.url}' == effectiveKey) ?? (allSources.isNotEmpty ? allSources.first : null))
      : (allSources.isNotEmpty ? allSources.first : null);

  // 6. Carga Progresiva (Paso 1: Fast -> Paso 2: Full + Cast -> Paso 3: Merge)
  // Relations: multi-fuente progresivas (todas las fuentes en paralelo,
  // fusión conforme llega cada una). No dependen de la fuente activa.
  AsyncValue<GroupedEpisodesResult?> episodesAsync = const AsyncValue.loading();
  AsyncValue<List<CastInfo>> castAsync = const AsyncValue.loading();
  final AsyncValue<UnifiedRelationsMap> relationsAsync =
      ref.watch(multiSourceRelationsProvider);
  final int discoveredMaxSeasons =
      ref.watch(multiSourceSeasonsProvider);

  final isAnimeCat = params.category.toLowerCase().contains('anime') ||
      params.category.toLowerCase().contains('movie_anime');
  if (allSources.isNotEmpty) {
    Future.microtask(() {
      try {
        ref.read(multiSourceRelationsProvider.notifier).updateSources(
              allSources,
              category: params.category,
              isAnimeCategory: isAnimeCat,
            );
        ref.read(multiSourceSeasonsProvider.notifier).updateSources(
              allSources,
              category: params.category,
              title: params.title,
              fullTitle: params.metadataTitle ?? params.title,
              year: params.year,
            );
      } catch (_) {}
    });
  }

  // Si params.kind/type dicen explícitamente 'series'/'tv', es serie sin importar
  // lo que devuelva TMDB (puede confundir un título de serie con una película homónima).
  final paramsForceSeries = params.kind?.toLowerCase() == 'series' ||
      params.kind?.toLowerCase() == 'tv' ||
      params.type?.toLowerCase() == 'series' ||
      params.type?.toLowerCase() == 'tv';

  if (selected != null) {
    final detailData = detailAsync.valueOrNull;
    final isMovieish = paramsForceSeries
        ? false
        : (detailData?.isMovieish ?? (params.category.contains('movie') ||
              params.kind?.toLowerCase().contains('movie') == true ||
              params.kind?.toLowerCase().contains('pelicula') == true ||
              params.type?.toLowerCase().contains('movie') == true));

    // Buscar URL de JKAnime en las fuentes disponibles (aunque no sea la activa).
    // Se limpia el hash de temporada (#season-N) para obtener la URL canónica.
    final jkSource = allSources.firstWhereOrNull(
      (s) => s.source.toLowerCase().contains('jkanime'),
    );
    final String? jkUrl = (jkSource != null && !selected.source.toLowerCase().contains('jkanime'))
        ? jkSource.url.split('#')[0]
        : null;

    final progParams = ProgressiveParams(
      url: selected.url,
      source: selected.source,
      category: params.category,
      // Título tal cual (sin stripSeasonSuffix/seasonTitleFor): el server
      // normaliza su propio titleKey y así el nombre real viaja entero.
      title: params.title,
      metadataTitle: params.metadataTitle ?? params.title,
      season: input.season,
      year: params.year,
      tmdbId: detailData?.anime?.tmdbId ?? int.tryParse(detailData?.movie?.tmdbId ?? ''),
      isMovieish: isMovieish,
      jkUrl: jkUrl,
    );

    final progState = ref.watch(progressiveContentProvider(progParams));

    episodesAsync = progState.episodes;
    castAsync = progState.cast;
  }

  // OP/ED aparte del detail: no bloquean la ficha (AnimeThemes podía colgar
  // 5-6s dentro del frío). Llegan cuando llegan; vacío si la API está caída.
  AsyncValue<AnimeThemesData> themesAsync = const AsyncValue.loading();
  final animeForThemes = detailAsync.valueOrNull?.anime;
  if (animeForThemes != null && animeForThemes.title.isNotEmpty) {
    themesAsync = ref.watch(animeThemesProvider(AnimeThemesParams(
      title: animeForThemes.title,
      english: animeForThemes.titleEnglish,
      nativeTitle: animeForThemes.titleJapanese,
    )));
  }

  final detailData = detailAsync.valueOrNull;
  int resolvedTotalSeasons = 1;

  // 1. Temporadas reportadas por la fuente activa (/api/episodes).
  int activeSourceSeasons = 1;
  final epData = episodesAsync.valueOrNull?.response;
  if (epData != null) {
    if ((epData.totalSeasons != null && epData.totalSeasons! > 0) || epData.seasons.isNotEmpty) {
      final epSeasonsCount = epData.seasons.isNotEmpty
          ? epData.seasons.map((s) => s.number).fold(epData.seasons.length, max)
          : (epData.totalSeasons ?? 1);
      activeSourceSeasons = max(epData.totalSeasons ?? 1, epSeasonsCount);
    }
  }

  // 2. Si alguna de las otras fuentes (allSources) tiene totalSeasons > 1, lo tomamos en cuenta
  // para que el usuario pueda ver el SeasonSelector y cambiar de temporada/fuente.
  // Se lee:
  // - Sondeo multi-fuente en background (/api/episodes).
  // - Relaciones de franquicia/secuela de las fuentes (p. ej. LatinoYT reporta sus temporadas en /api/relations).
  // - totalSeasons explícito > s.season > extractSeason(title/url).
  final relationsMaxSeasons = relationsAsync.valueOrNull?['franchise']
          ?.where((r) => isTitleCompatible(params.title, r.title, metadataTitle: params.metadataTitle))
          .map((r) => [
                extractSeason(r.title) ?? 1,
                extractSeason(r.url) ?? 1,
              ].fold<int>(1, max))
          .fold<int>(1, max) ??
      1;

  final sourcesMaxSeasons = [
    discoveredMaxSeasons,
    relationsMaxSeasons,
    ...allSources.map((s) => [
          s.totalSeasons ?? 1,
          s.season ?? 1,
          extractSeason(s.title) ?? 1,
          extractSeason(s.url) ?? 1,
        ].fold<int>(1, max)),
  ].fold<int>(1, max);

  resolvedTotalSeasons = max(activeSourceSeasons, sourcesMaxSeasons);

  // 3. Fallback de inicio: si aún no cargan episodios y params.season vino explícito (> 1)
  if (epData == null && params.season != null && params.season! > 1) {
    resolvedTotalSeasons = max(resolvedTotalSeasons, params.season!);
  }

  // Ajustar input.season si excede las temporadas reales descubiertas
  int effectiveCurrentSeason = input.season;
  if (input.season > resolvedTotalSeasons) {
    if (epData != null) {
      effectiveCurrentSeason = resolvedTotalSeasons;
      Future.microtask(() => inputNotifier.setSeason(resolvedTotalSeasons, null));
    } else {
      resolvedTotalSeasons = input.season;
    }
  }

  return UnifiedContentState(
    detail: detailAsync,
    allSources: allSources,
    selectedSource: selected,
    currentSeason: effectiveCurrentSeason,
    totalSeasons: resolvedTotalSeasons,
    episodes: episodesAsync,
    cast: castAsync,
    relations: relationsAsync,
    themes: themesAsync,
    isMovieish: paramsForceSeries
        ? false
        : (detailData?.isMovieish ?? (params.category.contains('movie') ||
              params.kind?.toLowerCase().contains('movie') == true ||
              params.kind?.toLowerCase().contains('pelicula') == true ||
              params.type?.toLowerCase().contains('movie') == true)),
    seasonTitle: input.season > 1 ? seasonTitleFor(stripSeasonSuffix(params.title), input.season) : null,
  );
});

/// Tracker de personalización para la vista de detalle.
/// Se dispara una única vez cuando el detalle de un anime es cargado y visualizado.
final detailViewTrackerProvider = Provider.autoDispose.family<void, UnifiedDetailParams>((ref, params) {
  ref.listen<UnifiedContentState>(unifiedContentProvider(params), (prev, next) {
    final animeId = next.detail.valueOrNull?.anime?.id;
    if (animeId != null) {
      final auth = ref.read(authProvider);
      ref.read(userEventTrackerProvider).record(
        userId: auth?.activeProfileId ?? auth?.id,
        animeId: animeId,
        event: 'detail_view',
        sectionId: params.sectionId,
      );
    }

    // Sincronizar el póster vertical real del detalle con el historial local
    final detailData = next.detail.valueOrNull;
    if (detailData != null) {
      final poster = detailData.anime?.poster ?? detailData.movie?.poster;
      final banner = detailData.anime?.backdrop ?? detailData.movie?.backdrop;
      final logo = detailData.anime?.logo ?? detailData.movie?.logo;
      final title = detailData.anime?.title ?? detailData.movie?.title ?? params.title;
      if (poster != null && poster.isNotEmpty) {
        ref.read(playbackHistoryStateProvider.notifier).updatePosterForContent(
          contentId: params.url ?? params.title,
          title: title,
          posterUrl: poster,
          bannerUrl: banner,
          logoUrl: logo,
        );
      }
    }
  }, fireImmediately: true);
});

extension UnifiedContentActions on WidgetRef {
  void setSeason(UnifiedDetailParams params, int season) {
    final seedKey = params.initialSources?.isNotEmpty == true ? '${params.initialSources!.first.source}|${params.initialSources!.first.url}' : null;
    read(_inputProvider(params).notifier).setSeason(season, seedKey);
  }
  void setSource(UnifiedDetailParams params, SearchResult source) {
    read(_inputProvider(params).notifier).setSource(source);
  }
}

extension UnifiedDetailParamsExt on UnifiedDetailParams {
  UnifiedDetailParams copyWith({int? season}) {
    return UnifiedDetailParams(
      title: title, metadataTitle: metadataTitle, category: category,
      kind: kind, year: year, season: season ?? this.season,
      source: source, url: url, type: type, sectionId: sectionId,
      initialSources: initialSources,
    );
  }
}

class ProgressiveParams {
  final String url;
  final String source;
  final String category;
  final String title;
  final String? metadataTitle;
  final int season;
  final int? year;
  final int? tmdbId;
  final bool isMovieish;
  /// URL canónica de JKAnime si está disponible como fuente alternativa.
  /// Permite enriquecer el cast con personajes de JKAnime aunque no sea
  /// la fuente activa (source 1 = otro proveedor).
  final String? jkUrl;

  const ProgressiveParams({
    required this.url,
    required this.source,
    required this.category,
    required this.title,
    this.metadataTitle,
    required this.season,
    this.year,
    this.tmdbId,
    this.isMovieish = false,
    this.jkUrl,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProgressiveParams &&
          url == other.url &&
          source == other.source &&
          category == other.category &&
          title == other.title &&
          metadataTitle == other.metadataTitle &&
          season == other.season &&
          year == other.year &&
          tmdbId == other.tmdbId &&
          isMovieish == other.isMovieish &&
          jkUrl == other.jkUrl;

  @override
  int get hashCode => Object.hash(
        url,
        source,
        category,
        title,
        metadataTitle,
        season,
        year,
        tmdbId,
        isMovieish,
        jkUrl,
      );
}

class ProgressiveContentState {
  final AsyncValue<GroupedEpisodesResult?> episodes;
  final AsyncValue<List<CastInfo>> cast;

  const ProgressiveContentState({
    this.episodes = const AsyncValue.loading(),
    this.cast = const AsyncValue.loading(),
  });

  ProgressiveContentState copyWith({
    AsyncValue<GroupedEpisodesResult?>? episodes,
    AsyncValue<List<CastInfo>>? cast,
  }) {
    return ProgressiveContentState(
      episodes: episodes ?? this.episodes,
      cast: cast ?? this.cast,
    );
  }
}

class ProgressiveContentNotifier extends StateNotifier<ProgressiveContentState> {
  static final Map<String, Map<int, EpisodeInfo>> _seriesMetadataCache = {};
  static final Map<String, EpisodesResponse> _seriesEpisodesResponseCache = {};

  String _getSeriesKey() {
    final title = (_params.metadataTitle ?? _params.title).trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    return '$title:s${_params.season}';
  }

  bool _hasValue(String? str) => str != null && str.trim().isNotEmpty;

  bool _isGenericTitle(String? str) {
    if (str == null || str.trim().isEmpty) return true;
    final lower = str.trim().toLowerCase();
    return lower.startsWith('episodio ') || lower == 'episodio';
  }

  List<EpisodeInfo> _applyMetadataInheritance(List<EpisodeInfo> episodes) {
    final key = _getSeriesKey();
    final cachedMap = _seriesMetadataCache[key];
    if (cachedMap == null || cachedMap.isEmpty) return episodes;

    return episodes.map((ep) {
      final cached = cachedMap[ep.number];
      if (cached == null) return ep;

      final epTitle = ep.title;
      final cachedTitle = cached.title;
      final title = (!_isGenericTitle(epTitle))
          ? epTitle
          : (!_isGenericTitle(cachedTitle) ? cachedTitle : epTitle);

      final thumbnail = _hasValue(ep.thumbnail) ? ep.thumbnail : cached.thumbnail;
      // La promo del scraper nunca pisa una sinopsis real ya cacheada.
      final epDescIsUseful =
          _hasValue(ep.description) && !CommunityTranslationManager.isScraperPromo(ep.description);
      final cachedDescIsUseful = _hasValue(cached.description) &&
          !CommunityTranslationManager.isScraperPromo(cached.description);
      final description = epDescIsUseful
          ? ep.description
          : (cachedDescIsUseful ? cached.description : ep.description);
      final airDate = ep.airDate ?? cached.airDate;
      final duration = ep.duration ?? cached.duration;
      final runtime = ep.runtime ?? cached.runtime;

      return EpisodeInfo(
        number: ep.number,
        id: ep.id,
        url: ep.url,
        title: title,
        thumbnail: thumbnail,
        description: description,
        airDate: airDate,
        duration: duration,
        runtime: runtime,
        quality: ep.quality,
        episodeType: ep.episodeType,
        tmdbSpecialNumber: ep.tmdbSpecialNumber,
        needsTranslation: ep.needsTranslation,
      );
    }).toList();
  }

  void _saveMetadataToCache(List<EpisodeInfo> episodes) {
    if (episodes.isEmpty) return;
    final key = _getSeriesKey();
    _seriesMetadataCache.putIfAbsent(key, () => {});
    final map = _seriesMetadataCache[key]!;

    for (final ep in episodes) {
      final existing = map[ep.number];
      if (existing == null) {
        map[ep.number] = ep;
      } else {
        final epTitle = ep.title;
        final existingTitle = existing.title;
        final title = (!_isGenericTitle(epTitle)) ? epTitle : existingTitle;
        // No degradar una sinopsis real a la promo del scraper.
        final incomingDescIsPromo =
            CommunityTranslationManager.isScraperPromo(ep.description);
        final existingDescIsUseful = _hasValue(existing.description) &&
            !CommunityTranslationManager.isScraperPromo(existing.description);
        final description = incomingDescIsPromo && existingDescIsUseful
            ? existing.description
            : (_hasValue(ep.description) ? ep.description : existing.description);

        map[ep.number] = EpisodeInfo(
          number: ep.number,
          id: ep.id != 0 ? ep.id : existing.id,
          url: _hasValue(ep.url) ? ep.url : existing.url,
          title: title,
          thumbnail: _hasValue(ep.thumbnail) ? ep.thumbnail : existing.thumbnail,
          description: description,
          airDate: ep.airDate ?? existing.airDate,
          duration: ep.duration ?? existing.duration,
          runtime: ep.runtime ?? existing.runtime,
          quality: ep.quality,
          episodeType: ep.episodeType,
          tmdbSpecialNumber: ep.tmdbSpecialNumber,
          needsTranslation: ep.needsTranslation,
        );
      }
    }
  }
  /// Clave de [_seriesMetadataCache] reconstruida desde fuera (p. ej. el
  /// player). Replica EXACTO la construcción de títulos de ProgressiveParams
  /// (título tal cual, sin stripSeasonSuffix/seasonTitleFor) y la preferencia
  /// de _getSeriesKey (metadataTitle sobre title). Solo lectura: no altera el
  /// comportamiento de la ficha.
  static String seriesKeyFor({String? title, String? metadataTitle, required int season}) {
    final t0 = (title ?? '').trim();
    final m0 = (metadataTitle ?? '').trim().isNotEmpty ? metadataTitle!.trim() : t0;
    final norm = (m0.isNotEmpty ? m0 : t0).toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    return '$norm:s$season';
  }

  /// Lee el caché de metadata de serie poblado por la ficha (títulos ES,
  /// thumbnails TMDB). Null si la ficha no se visitó en esta sesión
  /// (deep link / Continuar Viendo directo). Prueba con y sin metadataTitle
  /// porque el player no siempre lo recibe en la ruta.
  static Map<int, EpisodeInfo>? lookupSeriesMetadata({String? title, String? metadataTitle, required int season}) {
    final hit = _seriesMetadataCache[seriesKeyFor(title: title, metadataTitle: metadataTitle, season: season)];
    if (hit != null) return hit;
    if ((metadataTitle ?? '').trim().isNotEmpty) {
      return _seriesMetadataCache[seriesKeyFor(title: title, season: season)];
    }
    return null;
  }

  /// Lee la respuesta de episodios completa cacheada en memoria por la ficha.
  /// Permite a [WatchScreen] reutilizar directamente los episodios cargados
  /// en [ContentScreen] sin volver a disparar peticiones de red redundantes.
  static EpisodesResponse? lookupCachedEpisodesResponse({String? title, String? metadataTitle, required int season}) {
    final hit = _seriesEpisodesResponseCache[seriesKeyFor(title: title, metadataTitle: metadataTitle, season: season)];
    if (hit != null) return hit;
    if ((metadataTitle ?? '').trim().isNotEmpty) {
      return _seriesEpisodesResponseCache[seriesKeyFor(title: title, season: season)];
    }
    return null;
  }

  /// Fusiona la lista cruda del backend con la metadata enriquecida del
  /// caché. Reglas espejo de _applyMetadataInheritance: el título crudo solo
  /// gana si es real (no genérico "Episodio N" ni pendiente de traducción);
  /// el resto de campos se rellenan por huecos. Nunca inventa datos: sin
  /// caché devuelve la lista intacta.
  static List<EpisodeInfo> enrichWithSeriesMetadata({
    String? title,
    String? metadataTitle,
    required int season,
    required List<EpisodeInfo> episodes,
  }) {
    if (episodes.isEmpty) return episodes;
    final cached = lookupSeriesMetadata(title: title, metadataTitle: metadataTitle, season: season);
    if (cached == null || cached.isEmpty) return episodes;
    bool hasValue(String? s) => s != null && s.trim().isNotEmpty;
    return episodes.map((ep) {
      final c = cached[ep.number];
      if (c == null) return ep;
      final rawTitle = ep.title;
      final rawIsReal = hasValue(rawTitle) &&
          !CommunityTranslationManager.isGenericTitle(rawTitle) &&
          !ep.needsTranslation;
      final cachedTitle = c.title;
      final cachedIsReal = hasValue(cachedTitle) &&
          !CommunityTranslationManager.isGenericTitle(cachedTitle);
      final mergedTitle = rawIsReal ? rawTitle : (cachedIsReal ? cachedTitle : rawTitle);
      // Thumbnail: manda el caché (still TMDB ya verificado en la ficha).
      // El fetch del player usa la URL del episodio y suele traer thumbs
      // no vacíos pero rotos/duplicados; con prioridad al crudo tapaban al
      // bueno y el carrusel quedaba sin imágenes.
      final mergedThumb = hasValue(c.thumbnail) ? c.thumbnail : ep.thumbnail;
      return EpisodeInfo(
        number: ep.number,
        id: ep.id != 0 ? ep.id : c.id,
        url: hasValue(ep.url) ? ep.url : c.url,
        title: mergedTitle,
        thumbnail: mergedThumb,
        description: hasValue(ep.description) ? ep.description : c.description,
        airDate: ep.airDate ?? c.airDate,
        duration: ep.duration ?? c.duration,
        runtime: ep.runtime ?? c.runtime,
        quality: ep.quality ?? c.quality,
        episodeType: ep.episodeType ?? c.episodeType,
        tmdbSpecialNumber: ep.tmdbSpecialNumber ?? c.tmdbSpecialNumber,
        needsTranslation: mergedTitle == rawTitle ? ep.needsTranslation : false,
      );
    }).toList();
  }

  final Ref _ref;
  final ProgressiveParams _params;

  ProgressiveContentNotifier(this._ref, this._params)
      : super(const ProgressiveContentState()) {
    _startFlow();
  }

  Future<void> _startFlow() async {
    // Si el contenido es película, no tiene episodios: evitar llamada al endpoint /api/episodes
    if (_params.isMovieish || isMovieLike(_params.category, _params.title)) {
      if (!mounted) return;
      state = state.copyWith(
        episodes: AsyncValue.data(GroupedEpisodesResult(
          response: EpisodesResponse(episodes: const [], source: _params.source, url: _params.url, slug: '', total: 0),
          sources: const [],
        )),
        cast: const AsyncValue.data([]),
      );
      return;
    }

    final repo = _ref.read(aurisRepositoryProvider);

    // Paso 1 — Carga instantánea (bloqueante, solo esto)
    // GET /api/episodes?url={fichaUrl}&source={S}&title={T}&fullTitle={FT}&season={N}&fast=1
    // title/fullTitle van también en el fast: sin ellos el server no puede
    // resolver la URL de la temporada pedida cuando la ficha quedó en otra
    // (p. ej. cambiar a S1 con la URL de S2 en el selector de temporadas).
    EpisodesResponse? fastRes;
    try {
      fastRes = await repo.getEpisodes(
        _params.url,
        _params.source,
        category: _params.category,
        title: _params.title,
        fullTitle: _params.metadataTitle,
        season: _params.season,
        year: _params.year,
        tmdbId: _params.tmdbId,
        fast: true,
      );
    } catch (e) {
      debugPrint('[ProgressiveContent] Fast load failed, retrying full: $e');
      try {
        fastRes = await repo.getEpisodes(
          _params.url,
          _params.source,
          category: _params.category,
          title: _params.title,
          fullTitle: _params.metadataTitle,
          season: _params.season,
          year: _params.year,
          tmdbId: _params.tmdbId,
          fast: false,
        );
      } catch (err, st) {
        if (!mounted) return;
        state = state.copyWith(
          episodes: AsyncValue.error(err, st),
          cast: const AsyncValue.data([]),
        );
        return;
      }
    }

    if (!mounted) return;

    final rawInitialEpisodes = fastRes.episodes.map((ep) {
      // Sin fabricar "Episodio N": un título genérico inventado aquí bloquea
      // el gap-fill desde full en el merge (cuenta como "título en ES") y el
      // real nunca aparece. El display ya pone fallback (rows, subtítulos).
      return EpisodeInfo(
        number: ep.number,
        id: ep.id,
        url: ep.url,
        title: ep.title,
        thumbnail: ep.thumbnail,
        description: ep.description,
        airDate: ep.airDate,
        duration: ep.duration,
        runtime: ep.runtime,
        quality: ep.quality,
        episodeType: ep.episodeType,
        tmdbSpecialNumber: ep.tmdbSpecialNumber,
        needsTranslation: ep.needsTranslation,
      );
    }).toList();

    final initialEpisodes = _applyMetadataInheritance(rawInitialEpisodes);
    _saveMetadataToCache(initialEpisodes);

    final selected = SearchResult(
      title: _params.title,
      url: _params.url,
      source: _params.source,
      quality: 'HD',
      thumbnail: '',
    );

    final initialResponse = EpisodesResponse(
      source: fastRes.source.isNotEmpty ? fastRes.source : _params.source,
      url: fastRes.url.isNotEmpty ? fastRes.url : _params.url,
      slug: fastRes.slug,
      total: fastRes.total > 0 ? fastRes.total : initialEpisodes.length,
      episodes: initialEpisodes,
      specials: fastRes.specials,
      tmdbId: fastRes.tmdbId ?? _params.tmdbId,
      season: fastRes.season ?? _params.season,
      seasonAirDate: fastRes.seasonAirDate,
    );

    // EMITIR PASO 1 AL INSTANTE (overlay ES desde cache local si ya existe)
    final initialForEmit = await _overlayCachedEs(
      initialEpisodes,
      initialResponse.tmdbId ?? _params.tmdbId,
      _params.season,
    );
    _saveMetadataToCache(initialForEmit);
    final initialBundle = GroupedEpisodesResult(
      response: EpisodesResponse(
        source: initialResponse.source,
        url: initialResponse.url,
        slug: initialResponse.slug,
        total: initialResponse.total > 0 ? initialResponse.total : initialForEmit.length,
        episodes: initialForEmit,
        specials: initialResponse.specials,
        tmdbId: initialResponse.tmdbId,
        season: initialResponse.season,
        seasonAirDate: initialResponse.seasonAirDate,
      ),
      sources: List.filled(initialForEmit.length, selected),
    );
    _seriesEpisodesResponseCache[_getSeriesKey()] = initialBundle.response;

    if (!mounted) return;
    state = state.copyWith(
      episodes: AsyncValue.data(initialBundle),
    );

    Future.microtask(() => _queueCommunityTranslations(
      episodes: initialForEmit,
      tmdbId: initialResponse.tmdbId ?? _params.tmdbId,
      season: _params.season,
    ));

    // Paso 2 — Solo DESPUÉS de pintar el paso 1, dispara en background (paralelo entre sí)
    final effectiveTmdbId = fastRes.tmdbId ?? _params.tmdbId;

    // A) GET /api/episodes?url={U}&source={S}&title={T}&fullTitle={FT}&season={N}&year={Y}[&tmdbId={id}]
    final fullEpisodesTask = () async {
      try {
        final fullRes = await repo.getEpisodes(
          _params.url,
          _params.source,
          category: _params.category,
          title: _params.title,
          fullTitle: _params.metadataTitle,
          season: _params.season,
          year: _params.year,
          tmdbId: effectiveTmdbId,
          fast: false,
          // El repo ya reintenta a los 15s: el timeout exterior no debe
          // cortarlo antes (dejaba el paso fast fijo en pantalla).
        ).timeout(const Duration(seconds: 35));

        if (!mounted) return;
        final currentBundle = state.episodes.valueOrNull;
        if (currentBundle != null && fullRes.episodes.isNotEmpty) {
          final Map<int, EpisodeInfo> fullMap = {
            for (final ep in fullRes.episodes) ep.number: ep
          };

          // Paso 3 — Merge por número. Regla por campo:
          // - Si fast ya tiene ese campo en ES → no se pisa (evita parpadeo).
          // - Si fast no tiene título/sinopsis → tomar del full (gap-fill).
          // - Si fast aún needsTranslation → preferir full cuando traiga texto.
          // thumbnail/fechas: full manda si existe.
          final mergedEpisodes = currentBundle.response.episodes.map((fastEp) {
            final fullEp = fullMap[fastEp.number];
            if (fullEp == null) return fastEp;

            final fastTitle = fastEp.title;
            final fastDesc = fastEp.description;
            final fullTitle = fullEp.title;
            final fullDesc = fullEp.description;
            final fastHasTitle = fastTitle?.trim().isNotEmpty ?? false;
            final fastHasDesc = fastDesc?.trim().isNotEmpty ?? false;
            final fullHasTitle = fullTitle?.trim().isNotEmpty ?? false;
            final fullHasDesc = fullDesc?.trim().isNotEmpty ?? false;
            final fastHasText = fastHasTitle || fastHasDesc;
            // ES en fast solo cuenta si YA hay texto (no un campo vacío).
            final fastIsEs = !fastEp.needsTranslation && fastHasText;

            // Título / sinopsis (por campo):
            // - fast en ES y con texto REAL → no pisar
            // - fast sin ese campo (o con genérico "Episodio N" fabricado o
            //   del scraper) → gap-fill desde full
            // - fast needsTranslation → full manda si trae texto
            // Un genérico cuenta como ausente: si no, bloquea el título real
            // del full y "Episodio N" quedaba fijo en rows, headers e historial.
            final fastTitleGeneric =
                CommunityTranslationManager.isGenericTitle(fastTitle);
            final fastHasTitleReal = fastHasTitle && !fastTitleGeneric;
            String? mergedTitle;
            if (fastHasTitleReal && fastIsEs) {
              mergedTitle = fastTitle;
            } else if (fullHasTitle) {
              mergedTitle = (!fastHasTitleReal || !fastIsEs) ? fullTitle : fastTitle;
            } else {
              mergedTitle = fastTitle;
            }

            // La promo del scraper ("Disfruta del capítulo…") no es una
            // sinopsis: aunque fast venga marcado como ES, full manda.
            final fastDescIsPromo =
                CommunityTranslationManager.isScraperPromo(fastDesc);
            final fastDescAuthoritative =
                fastHasDesc && fastIsEs && !fastDescIsPromo;
            final usedFullDesc = !fastDescAuthoritative && fullHasDesc;

            String? mergedDesc;
            if (fastDescAuthoritative) {
              mergedDesc = fastDesc;
            } else if (fullHasDesc) {
              mergedDesc = fullDesc;
            } else {
              mergedDesc = fastDesc;
            }

            final mergedThumb = (fullEp.thumbnail != null && fullEp.thumbnail!.isNotEmpty)
                ? fullEp.thumbnail
                : fastEp.thumbnail;

            return EpisodeInfo(
              number: fastEp.number,
              id: fastEp.id != 0 ? fastEp.id : fullEp.id,
              url: fastEp.url.isNotEmpty ? fastEp.url : fullEp.url,
              title: mergedTitle,
              thumbnail: mergedThumb,
              description: mergedDesc,
              airDate: fullEp.airDate ?? fastEp.airDate,
              duration: fullEp.duration ?? fastEp.duration,
              runtime: fullEp.runtime ?? fastEp.runtime,
              quality: fullEp.quality ?? fastEp.quality,
              episodeType: fullEp.episodeType ?? fastEp.episodeType,
              tmdbSpecialNumber: fullEp.tmdbSpecialNumber ?? fastEp.tmdbSpecialNumber,
              needsTranslation: (fastIsEs && !usedFullDesc)
                  ? false
                  : fullEp.needsTranslation,
            );
          }).toList();

          final mergeTmdbId = fullRes.tmdbId ?? currentBundle.response.tmdbId;
          final mergedEpisodesInherited = _applyMetadataInheritance(mergedEpisodes);
          final mergedForEmit = await _overlayCachedEs(
            mergedEpisodesInherited,
            mergeTmdbId,
            _params.season,
          );
          _saveMetadataToCache(mergedForEmit);

          final mergedResponse = EpisodesResponse(
            source: currentBundle.response.source,
            url: currentBundle.response.url,
            slug: currentBundle.response.slug,
            total: currentBundle.response.total,
            episodes: mergedForEmit,
            specials: fullRes.specials.isNotEmpty ? fullRes.specials : currentBundle.response.specials,
            relations: currentBundle.response.relations,
            cast: currentBundle.response.cast,
            tmdbId: mergeTmdbId,
            season: currentBundle.response.season,
            seasonAirDate: fullRes.seasonAirDate ?? currentBundle.response.seasonAirDate,
          );
          _seriesEpisodesResponseCache[_getSeriesKey()] = mergedResponse;

          state = state.copyWith(
            episodes: AsyncValue.data(GroupedEpisodesResult(
              response: mergedResponse,
              sources: List.filled(mergedForEmit.length, selected),
            )),
          );

          // Crowdsource: traducir en vivo lo que siga en EN/JA y pintar solo
          // título/sinopsis en el estado local.
          Future.microtask(() => _queueCommunityTranslations(
            episodes: mergedForEmit,
            tmdbId: mergeTmdbId,
            season: _params.season,
          ));
        }
      } catch (e) {
        debugPrint('[ProgressiveContent] Task A (Full Episodes) failed or timed out: $e');
      }
    }();

    // B) Cast → /api/cast:
    //    Si la fuente activa es JKAnime o si JKAnime está disponible en las fuentes (jkUrl),
    //    consultamos directamente a JKAnime para obtener personajes nativos sin gastar requests a TMDB.
    //    Solo si JKAnime no está disponible o falla/está vacío, se recurre a la fuente primaria / TMDB.
    final castTask = () async {
      try {
        List<CastInfo> castList = [];

        final effectiveJkUrl = _params.source.toLowerCase().contains('jkanime')
            ? _params.url
            : _params.jkUrl;

        if (effectiveJkUrl != null && effectiveJkUrl.isNotEmpty) {
          try {
            castList = await repo.getCast(
              effectiveJkUrl,
              source: 'JKAnime',
              category: _params.category,
            ).timeout(const Duration(seconds: 8));
          } catch (e) {
            debugPrint('[ProgressiveContent] JKAnime cast failed, trying fallback: $e');
          }
        }

        // Si no había JKAnime o si JKAnime devolvió lista vacía, recurrimos a TMDB / fuente primaria
        if (castList.isEmpty) {
          castList = await repo.getCast(
            _params.url,
            source: _params.source,
            category: _params.category,
            tmdbId: effectiveTmdbId,
            mediaType: _params.isMovieish ? 'movie' : 'tv',
            title: _params.title,
            year: _params.year,
          ).timeout(const Duration(seconds: 10));
        }

        if (!mounted) return;
        state = state.copyWith(cast: AsyncValue.data(castList));
      } catch (e) {
        debugPrint('[ProgressiveContent] Task B (Cast) failed or timed out: $e');
        if (!mounted) return;
        state = state.copyWith(cast: const AsyncValue.data([]));
      }
    }();

    await Future.wait([fullEpisodesTask, castTask]);
  }

  /// Overlay solo de título/sinopsis desde el cache Hive local.
  /// thumbnail, airDate, duration, quality, etc. no se tocan.
  Future<List<EpisodeInfo>> _overlayCachedEs(
    List<EpisodeInfo> episodes,
    int? tmdbId,
    int? season,
  ) async {
    if (tmdbId == null || season == null || episodes.isEmpty) return episodes;
    try {
      final box = await Hive.openBox('community_translations_cache');
      final out = <EpisodeInfo>[];
      var changed = false;
      for (final e in episodes) {
        // Solo rellenar lo que aún necesita ES. Si el episodio ya viene
        // traducido del server/full, no pisar con el cache local del cliente
        // (podría ser peor: "solá" vs "Solá").
        if (!e.needsTranslation) {
          out.add(e);
          continue;
        }
        final c = box.get('sent_${tmdbId}_${season}_${e.number}');
        if (c is! Map) {
          out.add(e);
          continue;
        }
        final t = c['title'] as String?;
        final o = c['overview'] as String?;
        // Un caché envenenado con la promo del scraper no debe repintarse
        // encima de la sinopsis real (ni marcar el episodio como traducido).
        final cachedTitleIsReal = t != null &&
            t.trim().isNotEmpty &&
            !CommunityTranslationManager.isGenericTitle(t);
        final cachedOverviewIsReal = o != null &&
            o.trim().isNotEmpty &&
            !CommunityTranslationManager.isScraperPromo(o);
        if (!cachedTitleIsReal && !cachedOverviewIsReal) {
          out.add(e);
          continue;
        }
        // Título siempre con mayúscula inicial (cache viejo puede traer "solá").
        final nt = cachedTitleIsReal
            ? CommunityTranslationManager.capitalizeTitle(t)
            : e.title;
        final no = cachedOverviewIsReal ? o : e.description;
        if (nt == e.title && no == e.description) {
          out.add(e);
          continue;
        }
        changed = true;
        out.add(EpisodeInfo(
          number: e.number,
          id: e.id,
          url: e.url,
          title: nt,
          thumbnail: e.thumbnail,
          description: no,
          airDate: e.airDate,
          duration: e.duration,
          runtime: e.runtime,
          quality: e.quality,
          episodeType: e.episodeType,
          tmdbSpecialNumber: e.tmdbSpecialNumber,
          // Solo una sinopsis traducida real completa la traducción. Si solo
          // se rellenó el título, full todavía debe poder mandar la sinopsis.
          needsTranslation: cachedOverviewIsReal ? false : e.needsTranslation,
        ));
      }
      return changed ? out : episodes;
    } catch (_) {
      return episodes;
    }
  }

  /// Encola traducciones comunitarias en background y, si el server las guarda
  /// (o ya las tiene), pinta solo título/sinopsis en ES. El resto de campos de
  /// la tarjeta (thumbnail, fecha, duración, certificación…) quedan intactos:
  /// la certificación ni siquiera vive en EpisodeInfo (viene del detail).
  void _queueCommunityTranslations({
    required List<EpisodeInfo> episodes,
    required int? tmdbId,
    required int? season,
  }) {
    if (tmdbId == null || season == null) return;
    final targets = episodes.where((e) => e.needsTranslation).toList();
    if (targets.isEmpty) return;

    final ctManager = _ref.read(communityTranslationManagerProvider);
    final baseUrl = ApiEndpoints.baseUrlForSource(_params.source, _params.category);
    for (final ep in targets) {
      unawaited(() async {
        final result = await ctManager.processEpisodeTranslation(
          tmdbId: tmdbId,
          season: season,
          episode: ep,
          baseUrl: baseUrl,
        );
        if (result == null || !mounted) return;
        final rawTitle = (result.title != null && result.title!.trim().isNotEmpty)
            ? result.title!
            : ep.title;
        final newTitle = (rawTitle != null && rawTitle.trim().isNotEmpty)
            ? CommunityTranslationManager.capitalizeTitle(rawTitle)
            : ep.title;
        final newDesc = (result.overview != null && result.overview!.trim().isNotEmpty)
            ? result.overview
            : ep.description;
        if (newTitle == ep.title && newDesc == ep.description) return;

        final current = state.episodes.valueOrNull;
        if (current == null) return;
        final updated = current.response.episodes.map((e) {
          if (e.number != ep.number) return e;
          // Solo texto + flag. thumbnail/airDate/duration/quality se copian de e.
          return EpisodeInfo(
            number: e.number,
            id: e.id,
            url: e.url,
            title: newTitle ?? e.title,
            thumbnail: e.thumbnail,
            description: newDesc ?? e.description,
            airDate: e.airDate,
            duration: e.duration,
            runtime: e.runtime,
            quality: e.quality,
            episodeType: e.episodeType,
            tmdbSpecialNumber: e.tmdbSpecialNumber,
            needsTranslation: false,
          );
        }).toList();
        state = state.copyWith(
          episodes: AsyncValue.data(GroupedEpisodesResult(
            response: EpisodesResponse(
              source: current.response.source,
              url: current.response.url,
              slug: current.response.slug,
              total: current.response.total,
              episodes: updated,
              specials: current.response.specials,
              relations: current.response.relations,
              cast: current.response.cast,
              tmdbId: current.response.tmdbId,
              season: current.response.season,
              seasonAirDate: current.response.seasonAirDate,
            ),
            sources: current.sources,
          )),
        );
      }());
    }
  }
}

final progressiveContentProvider = StateNotifierProvider.autoDispose
    .family<ProgressiveContentNotifier, ProgressiveContentState, ProgressiveParams>((ref, params) {
  return ProgressiveContentNotifier(ref, params);
});
