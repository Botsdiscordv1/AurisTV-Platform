import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import '../../auris_core.dart' hide SectionComposer, ComposedHomeSection, CompositionPreferences;
import '../../core/utils/section_composer.dart';

/// Senior: Global state for the Hero Banner mute status to allow control across platforms.
final heroBannerMutedProvider = StateProvider<bool>((ref) => true);

/// Senior: Current category state (Inicio, Animes, Películas, etc.)
final homeCategoryProvider = StateProvider<String>((ref) => 'inicio');

/// Senior: Exclusivity for card expansions in carousels.
final hoveredCardIdProvider = StateProvider<String?>((ref) => null);

/// Senior: Director Editorial del Banner.
/// Selecciona y filtra el contenido más impactante para el HeroBanner de cada categoría.
final heroBannerItemsProvider = FutureProvider.family<List<MediaItem>, String>((ref, category) async {
  final repo = ref.watch(aurisRepositoryProvider);
  
  // --- LÓGICA ESPECIAL PARA INICIO (FUSIÓN DE CATEGORÍAS: ANIME, PELÍCULAS, SERIES, KDRAMAS) ---
  if (category == 'inicio') {
    try {
      // Senior Strategy: Pedimos los 4 pilares en paralelo
      // Optimizamos a 1080 (FHD) para el Home, reservando 'original' para detalles.
      final results = await Future.wait([
        repo.getHomeHero(category: 'anime', imgSize: '1080').timeout(const Duration(seconds: 8)).catchError((_) => <MediaItem>[]),
        repo.getHomeHero(category: 'peliculas', imgSize: '1080').timeout(const Duration(seconds: 8)).catchError((_) => <MediaItem>[]),
        repo.getHomeHero(category: 'series', imgSize: '1080').timeout(const Duration(seconds: 8)).catchError((_) => <MediaItem>[]),
        repo.getHomeHero(category: 'kdrama', imgSize: '1080').timeout(const Duration(seconds: 8)).catchError((_) => <MediaItem>[]),
      ]);

      final animes = results[0];
      final movies = results[1];
      final series = results[2];
      final kdramas = results[3];

      // Senior Strategy: Intercalado para ritmo + shuffle con semilla horaria (cada 8h hero distinto, tolera 1-2 repetidos)
      final categories = [animes, movies, series, kdramas];

      final List<MediaItem> mixedHero = [];
      int maxLen = categories.map((l) => l.length).fold(0, (prev, curr) => curr > prev ? curr : prev);

      // Algoritmo de Intercalado Dinámico (Interleaving) - preserva variedad por categoría
      // Barajamos el orden de categorías con seed horario para que cada 8h el interleaving sea distinto
      final bucket = DateTime.now().millisecondsSinceEpoch ~/ const Duration(hours: 8).inMilliseconds;
      final rndCategory = Random(bucket);
      categories.shuffle(rndCategory);
      for (int i = 0; i < maxLen; i++) {
        for (final list in categories) {
          if (i < list.length) {
            mixedHero.add(list[i]);
            if (mixedHero.length >= 30) break;
          }
        }
        if (mixedHero.length >= 30) break;
      }

      if (mixedHero.isNotEmpty) {
        // Shuffle final con la misma semilla horaria y limitar a 10 para hero rotativo diario
        final rndHero = Random(bucket);
        mixedHero.shuffle(rndHero);
        // Senior: Que los primeros 2 no sean anime (anime luego en 3º+)
        if (mixedHero.isNotEmpty && mixedHero[0].type == MediaType.anime) {
          final idx = mixedHero.indexWhere((m) => m.type != MediaType.anime, 1);
          if (idx != -1) {
            final first = mixedHero.removeAt(0);
            mixedHero.insert(idx.clamp(2, mixedHero.length), first);
          }
        }
        if (mixedHero.length > 1 && mixedHero[1].type == MediaType.anime) {
          final idx = mixedHero.indexWhere((m) => m.type != MediaType.anime, 2);
          if (idx != -1) {
            final second = mixedHero.removeAt(1);
            mixedHero.insert(idx.clamp(2, mixedHero.length), second);
          }
        }
        final limited = mixedHero.take(10).toList();
        debugPrint('[heroBannerItemsProvider] Inicio hero ${limited.length}/${mixedHero.length} bucket:$bucket first:${limited.first.type}');
        return limited;
      }
    } catch (e) {
      debugPrint('[heroBannerItemsProvider] Inicio fusion error: $e');
    }
  }

  // Senior Strategy: Si la categoría es 'live', consumimos el catálogo de
  // eventos en vivo de lacancha.tv (fuente primaria, sin servidor propio) y
  // caemos al backend deportivo (3003) solo si lacancha no devuelve nada.
  if (category == 'live') {
    try {
      final lacanchaEvents = await ref.watch(lacanchaLiveEventsProvider.future)
          .timeout(const Duration(seconds: 10));
      final lacanchaItems = lacanchaEvents.map((e) => e.toMediaItem()).toList();
      if (lacanchaItems.isNotEmpty) return lacanchaItems;
    } catch (e) {
      debugPrint('[heroBannerItemsProvider] Live lacancha error: $e');
    }

    try {
      final heroItems = await repo.getHomeHero(category: 'live', imgSize: '1080')
          .timeout(const Duration(seconds: 10));
      if (heroItems.isNotEmpty) return heroItems;

      final sportsEvents = (await repo.getSportsEvents(live: true).timeout(const Duration(seconds: 10)))
          .map((e) => e.toMediaItem())
          .toList();
      if (sportsEvents.isNotEmpty) return sportsEvents;

      return [];
    } catch (e) {
      debugPrint('[heroBannerItemsProvider] Live sports hero error: $e');
      try {
        final sportsEvents = (await repo.getSportsEvents(live: true).timeout(const Duration(seconds: 5)))
            .map((e) => e.toMediaItem())
            .toList();
        if (sportsEvents.isNotEmpty) return sportsEvents;
      } catch (_) {}
      return [];
    }
  }

  // --- LÓGICA PARA CATEGORÍAS ESPECÍFICAS ---
  final String heroCategory = (category == 'animes') ? 'anime' : category;
  
  try {
    if (category == 'animes' || category == 'películas' || category == 'series' || category == 'kdrama') {
      final heroItems = await repo.getHomeHero(category: heroCategory, imgSize: '1080')
          .timeout(const Duration(seconds: 10));
      
      if (heroItems.isNotEmpty) return heroItems;
    }
  } catch (e) {
    debugPrint('[heroBannerItemsProvider] Hero endpoint error: $e');
  }

  // 3. FALLBACK: Búsqueda tradicional si el Hero falla o no existe para la categoría
  try {
    final apiCategory = _mapUiCategoryToApi(category);
    final response = await repo.search(apiCategory, '', imgSize: '1080')
        .timeout(const Duration(seconds: 12));
    
    final Map<String, MediaItem> uniqueItems = {};
    for (var r in response.results) {
      final item = _mapSearchResultToMediaItem(r, apiCategory);
      final key = item.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (!uniqueItems.containsKey(key)) uniqueItems[key] = item;
    }

    final trendingItems = uniqueItems.values.toList();
    if (trendingItems.isNotEmpty) {
      // Aplicamos orden por rating para que el banner siempre sea de calidad
      trendingItems.sort((a, b) => (b.rating ?? 0).compareTo(a.rating ?? 0));
      return trendingItems;
    }
  } catch (e) {
    debugPrint('[heroBannerItemsProvider] Search fallback error: $e');
  }

  return MockData.featuredItems;
});

final scheduleProvider = FutureProvider<ScheduleResponse>((ref) async {
  ref.keepAlive();
  final repo = ref.watch(aurisRepositoryProvider);
  return repo.getSchedule();
});

/// Senior: Provider for "Recently Added".
/// Uses real scraped sources. Resilient fallback to trending if sources fail.
final recentlyAddedProvider = FutureProvider<List<MediaItem>>((ref) async {
  final repo = ref.watch(aurisRepositoryProvider);
  try {
    final items = await repo.getHomeRecent(15).timeout(const Duration(seconds: 8));
    if (items.isNotEmpty) return items;
  } catch (_) {}

  Future<List<MediaItem>> fetchRecent(String uiCat) async {
    try {
      return await ref.read(trendingListProvider(uiCat).future).timeout(const Duration(seconds: 4));
    } catch (_) {
      return [];
    }
  }

  final results = await Future.wait([
    fetchRecent('animes'),
    fetchRecent('películas'),
    fetchRecent('series'),
    fetchRecent('kdrama'),
  ]);

  final List<MediaItem> merged = [];
  final animes = results[0];
  final movies = results[1];
  final series = results[2];
  final kdramas = results[3];

  int index = 0;
  while (merged.length < 15) {
    bool added = false;
    if (index < animes.length) { merged.add(animes[index]); added = true; }
    if (merged.length < 15 && index < movies.length) { merged.add(movies[index]); added = true; }
    if (merged.length < 15 && index < series.length) { merged.add(series[index]); added = true; }
    if (merged.length < 15 && index < kdramas.length) { merged.add(kdramas[index]); added = true; }
    index++;
    if (!added) break;
  }
  return merged;
});

/// Senior: Unified Top 10 Provider.
final top10GlobalProvider = FutureProvider<List<MediaItem>>((ref) async {
  final repo = ref.watch(aurisRepositoryProvider);
  try {
    final items = await repo.getHomeTop(10).timeout(const Duration(seconds: 8));
    if (items.isNotEmpty) return items;
  } catch (_) {}

  Future<List<MediaItem>> guardedTrending(String cat) async {
    try {
      return await ref.read(trendingListProvider(cat).future).timeout(const Duration(seconds: 4));
    } catch (_) {
      return [];
    }
  }

  final results = await Future.wait([
    guardedTrending('animes'),
    guardedTrending('películas'),
    guardedTrending('series'),
    guardedTrending('kdrama'),
  ]);

  final List<MediaItem> merged = [];
  final animes = results[0];
  final movies = results[1];
  final series = results[2];
  final kdramas = results[3];

  int maxLen = [animes.length, movies.length, series.length, kdramas.length].reduce((a, b) => a > b ? a : b);
  for (int i = 0; i < maxLen; i++) {
    if (i < animes.length) merged.add(animes[i]);
    if (i < movies.length) merged.add(movies[i]);
    if (i < series.length) merged.add(series[i]);
    if (i < kdramas.length) merged.add(kdramas[i]);
    if (merged.length >= 20) break;
  }
  return merged.take(20).toList();
});

final editorialSectionsProvider = AsyncNotifierProvider.family<EditorialSectionsNotifier, List<EditorialSection>, String>(() {
  return EditorialSectionsNotifier();
});

class EditorialSectionsNotifier extends FamilyAsyncNotifier<List<EditorialSection>, String> {
  @override
  FutureOr<List<EditorialSection>> build(String arg) async {
    ref.keepAlive();
    final box = Hive.box('home_cache');
    final cachedData = box.get('editorial_sections_$arg');
    
    if (cachedData != null) {
      try {
        final List<dynamic> list = cachedData as List<dynamic>;
        final sections = list.map((e) => EditorialSection.fromJson(Map<String, dynamic>.from(e as Map))).toList();
        _refreshFromNetwork(arg);
        return sections;
      } catch (e) {
        debugPrint('[HomeCache] Error: $e');
      }
    }
    return _refreshFromNetwork(arg);
  }

  Future<List<EditorialSection>> _refreshFromNetwork(String category) async {
    try {
      final repo = ref.read(aurisRepositoryProvider);
      final authState = ref.read(authProvider);
      final String userId = authState?.activeProfileId ?? authState?.id ?? 'guest_profile';
      // Senior Fix: Solicitamos calidad w780 para secciones editoriales para optimizar carga con soporte de categoría.
      final response = await repo.getEditorial(imgSize: 'w780', category: category, userId: userId);
      final box = Hive.box('home_cache');
      await box.put('editorial_sections_$category', response.sections.map((e) => e.toJson()).toList());
      state = AsyncData(response.sections);
      return response.sections;
    } catch (e) {
      if (state.hasValue) return state.value!;
      rethrow;
    }
  }
}

class EditorialRow {
  final EditorialBadge badge;
  final String title;
  final String? subtitle;
  final List<MediaItem> items;
  final bool isMovie;
  final SectionPresentation format;
  final SectionSeeMore? verMas;
  
  const EditorialRow({
    required this.badge, 
    required this.title, 
    required this.items, 
    this.subtitle, 
    this.isMovie = false,
    this.format = SectionPresentation.poster,
    this.verMas,
  });

  EditorialRow copyWith({
    EditorialBadge? badge,
    String? title,
    String? subtitle,
    List<MediaItem>? items,
    bool? isMovie,
    SectionPresentation? format,
    SectionSeeMore? verMas,
  }) {
    return EditorialRow(
      badge: badge ?? this.badge,
      title: title ?? this.title,
      subtitle: subtitle ?? this.subtitle,
      items: items ?? this.items,
      isMovie: isMovie ?? this.isMovie,
      format: format ?? this.format,
      verMas: verMas ?? this.verMas,
    );
  }
}

class SportsEditorialRow {
  final String title;
  final String? subtitle;
  final List<ContentSports> items;

  const SportsEditorialRow({
    required this.title,
    required this.items,
    this.subtitle,
  });
}

/// Fila de marcas/categorías deportivas (Disney+/ESPN) para pintar un
/// `SportsBrandCarousel` en el Home. Viene del backend (`GET /api/home/sections`,
/// sección `type: "brands"`). El `onTap` de cada item lo inyecta la pantalla.
class SportsBrandRow {
  final String title;
  final List<SportsBrandItem> items;

  const SportsBrandRow({required this.title, required this.items});
}

enum HomeSectionType {
  editorial,
  trendingAnime,
  trendingMovies,
  recentEpisodes,
  recentlyAdded,
  continueWatching,
  top10Global,
  recommendation,
  discovery, // Senior Fix: Soporte para charts y exploraciones dinámicas vía /api/filter
  brands // Carrusel de marcas/categorías deportivas (SportsBrandCarousel)
}

class HomeLayoutSection {
  final HomeSectionType type;
  final String? title;
  final dynamic data;
  final SectionPresentation presentation;
  final String? serverFormat; // Cache del formato original del server

  const HomeLayoutSection({
    required this.type, 
    this.title, 
    this.data, 
    this.presentation = SectionPresentation.poster,
    this.serverFormat,
  });

  HomeLayoutSection copyWith({
    HomeSectionType? type,
    String? title,
    dynamic data,
    SectionPresentation? presentation,
    String? serverFormat,
  }) {
    return HomeLayoutSection(
      type: type ?? this.type,
      title: title ?? this.title,
      data: data ?? this.data,
      presentation: presentation ?? this.presentation,
      serverFormat: serverFormat ?? this.serverFormat,
    );
  }
}

/// Senior: Orchestrator for the Home Screen layout.
/// Totalmente reactivo y asíncrono en múltiples etapas para máxima velocidad (UX Instantánea).
/// Clave de deduplicación de secciones insensible a acentos/mayúsculas.
///
/// Motivo: la misma sección llega por dos rutas con títulos que solo difieren
/// en la tilde — el editorial (`getEditorial`, que inyecta el TOP10 desde
/// `/api/home/top10/personalized`, "Top 10 Animes del Dia") y `user/home`
/// ("Top 10 Animes del Día"). Al deduplicar por título exacto se servían DOS
/// secciones TOP10 en el home de Animes, y encima ganaba la de `user/home`
/// (3 items) en lugar de la del endpoint (10 items).
String _normalizeSectionTitle(String? title) {
  if (title == null || title.isEmpty) return '';
  return title
      .toLowerCase()
      .replaceAll('á', 'a')
      .replaceAll('à', 'a')
      .replaceAll('ä', 'a')
      .replaceAll('â', 'a')
      .replaceAll('é', 'e')
      .replaceAll('è', 'e')
      .replaceAll('ë', 'e')
      .replaceAll('ê', 'e')
      .replaceAll('í', 'i')
      .replaceAll('ì', 'i')
      .replaceAll('ï', 'i')
      .replaceAll('î', 'i')
      .replaceAll('ó', 'o')
      .replaceAll('ò', 'o')
      .replaceAll('ö', 'o')
      .replaceAll('ô', 'o')
      .replaceAll('ú', 'u')
      .replaceAll('ù', 'u')
      .replaceAll('ü', 'u')
      .replaceAll('û', 'u')
      .replaceAll('ñ', 'n')
      .trim();
}

/// Reemplaza las secciones TOP10 de `personalized` por las homólogas de `raw`
/// (misma sección, título que solo difiere en la tilde), conservando la
/// posición. Así manda el endpoint `/api/home/top10/personalized` — que viaja
/// en el editorial — y no la copia de `user/home`. Si `raw` no trae TOP10
/// (p.ej. falló el editorial) se conserva la de `personalized` como fallback.
List<HomeLayoutSection> _replaceTop10WithEndpoint(
  List<HomeLayoutSection> personalized,
  List<HomeLayoutSection> raw,
) {
  final rawTop10 = <String, HomeLayoutSection>{};
  for (final s in raw) {
    if (s.presentation == SectionPresentation.top10 && (s.title ?? '').isNotEmpty) {
      rawTop10[_normalizeSectionTitle(s.title)] = s;
    }
  }
  if (rawTop10.isEmpty) return personalized;
  return personalized.map((s) {
    if (s.presentation != SectionPresentation.top10 || (s.title ?? '').isEmpty) return s;
    return rawTop10[_normalizeSectionTitle(s.title)] ?? s;
  }).toList();
}

final Map<String, ({DateTime ts, List<ComposedHomeSection> sections})> _homeMemoryCache = {};
const Duration _homeMemoryCacheTtl = Duration(minutes: 5);

List<ComposedHomeSection>? getCachedHomeLayout(WidgetRef ref, String category) {
  final authState = ref.read(authProvider);
  final String userId = authState?.activeProfileId ?? authState?.id ?? 'guest_profile';
  final mem = _homeMemoryCache['personalized_home_${userId}_$category'];
  if (mem != null &&
      mem.sections.isNotEmpty &&
      DateTime.now().difference(mem.ts) < _homeMemoryCacheTtl) {
    return mem.sections;
  }
  return null;
}

final homeLayoutProvider = StreamProvider<List<ComposedHomeSection>>((ref) async* {
  final currentCategory = ref.watch(homeCategoryProvider);
  final repo = ref.watch(aurisRepositoryProvider);
  final authState = ref.watch(authProvider);
  final String userId = authState?.activeProfileId ?? authState?.id ?? 'guest_profile';
  final box = Hive.box('home_cache');
  final cacheKey = 'personalized_home_${userId}_$currentCategory';

  final memCached = _homeMemoryCache[cacheKey];
  if (memCached != null &&
      memCached.sections.isNotEmpty &&
      DateTime.now().difference(memCached.ts) < _homeMemoryCacheTtl) {
    yield memCached.sections;
    return;
  }

  if (currentCategory == 'live') {
    // Fuente primaria: catálogo de eventos en vivo de lacancha.tv. Si hay
    // eventos, pintamos la fila "En Vivo" y no consultamos el backend 3003.
    try {
      final lacanchaEvents = await ref.watch(lacanchaLiveEventsProvider.future)
          .timeout(const Duration(seconds: 10));
      if (lacanchaEvents.isNotEmpty) {
        yield SectionComposer.compose([
          HomeLayoutSection(
            type: HomeSectionType.editorial,
            title: 'En Vivo',
            data: SportsEditorialRow(
              title: 'En Vivo',
              subtitle: 'Eventos deportivos transmitiéndose ahora',
              items: lacanchaEvents,
            ),
            presentation: SectionPresentation.wide,
            serverFormat: 'wide',
          ),
        ]);
        return;
      }
    } catch (e) {
      debugPrint('[homeLayoutProvider] Live lacancha error: $e');
    }

    try {
      // El BACKEND arma las secciones (GET /api/home/sections); aquí solo las
      // mapeamos a HomeLayoutSection para pintarlas. Cada sección `cards` se
      // convierte en una fila de SportsCard. Fallback a getSportsEvents si el
      // endpoint de secciones no está disponible.
      final sections = await repo.getHomeSections().timeout(const Duration(seconds: 10));

      final List<HomeLayoutSection> liveSections = [];

      if (sections.isNotEmpty) {
        for (final s in sections) {
          final String type = s['type']?.toString() ?? '';
          final String title = s['title']?.toString() ?? '';
          final rawItems = s['items'];
          if (rawItems is! List || rawItems.isEmpty) continue;

          if (type == 'brands') {
            // Carrusel de marcas/categorías → SportsBrandCarousel
            final brandItems = rawItems.whereType<Map>().map((b) => SportsBrandItem(
              id: b['id']?.toString() ?? '',
              name: b['name']?.toString() ?? '',
              logoUrl: ApiEndpoints.sportsUrl(b['logoUrl']?.toString()),
              onTap: () {},   // la pantalla sustituye el onTap al pintar
            )).toList();
            if (brandItems.isEmpty) continue;
            liveSections.add(HomeLayoutSection(
              type: HomeSectionType.brands,
              title: title.isEmpty ? 'Deportes' : title,
              data: SportsBrandRow(title: title, items: brandItems),
              presentation: SectionPresentation.wide,
              serverFormat: 'brands',
            ));
            continue;
          }

          if (type != 'cards') continue;   // hero lo maneja el heroBanner

          final events = rawItems
              .whereType<Map>()
              .map((e) => ContentSports.fromJson(Map<String, dynamic>.from(e)))
              .toList();
          if (events.isEmpty) continue;
          liveSections.add(HomeLayoutSection(
            type: HomeSectionType.editorial,
            title: title,
            data: SportsEditorialRow(
              title: title,
              subtitle: s['meta']?['sportLabel']?.toString() ?? s['meta']?['league']?.toString(),
              items: events,
            ),
            presentation: SectionPresentation.wide,
            serverFormat: 'wide',
          ));
        }
      }

      // Fallback: si el backend no devolvió secciones, usar el enfoque previo.
      if (liveSections.isEmpty) {
        final liveEvents = await repo.getSportsEvents(live: true).timeout(const Duration(seconds: 10));
        final upcomingEvents = await repo.getSportsEvents(live: false).timeout(const Duration(seconds: 10));

        if (liveEvents.isNotEmpty) {
          liveSections.add(HomeLayoutSection(
            type: HomeSectionType.editorial,
            title: 'En Vivo',
            data: SportsEditorialRow(
              title: 'En Vivo',
              subtitle: 'Eventos deportivos transmitiéndose ahora',
              items: liveEvents,
            ),
            presentation: SectionPresentation.wide,
            serverFormat: 'wide',
          ));
        }

        if (upcomingEvents.isNotEmpty) {
          liveSections.add(HomeLayoutSection(
            type: HomeSectionType.editorial,
            title: 'Próximos Eventos',
            data: SportsEditorialRow(
              title: 'Próximos Eventos',
              subtitle: 'Agenda deportiva próxima',
              items: upcomingEvents,
            ),
            presentation: SectionPresentation.wide,
            serverFormat: 'wide',
          ));
        }
      }

      yield SectionComposer.compose(liveSections);
      return;
    } catch (e) {
      debugPrint('[homeLayoutProvider] Live sports sections error: $e');
      yield [];
      return;
    }
  }

  // Senior Fix: Smart Polling. Consultamos una versión ligera del Home cada 15 min.
  // Solo invalidamos y descargamos megas de datos si el servidor indica cambios.
  final refreshTimer = Timer.periodic(const Duration(minutes: 15), (_) async {
    try {
      final repo = ref.read(aurisRepositoryProvider);
      final remoteVersion = await repo.getHomeVersion(category: currentCategory);
      final localVersion = box.get('home_ver_${userId}_$currentCategory') ?? 0;

      if (remoteVersion > localVersion) {
        debugPrint('[HomeProvider] ¡Nueva versión de Home detectada ($remoteVersion)! Actualizando...');
        await box.put('home_ver_${userId}_$currentCategory', remoteVersion);
        ref.invalidateSelf();
      }
    } catch (_) {}
  });

  ref.onDispose(() => refreshTimer.cancel());

  final List<HomeLayoutSection> rawSections = [];
  final Set<String> sectionTitles = {};

  void addUniqueSections(List<HomeLayoutSection> newSections) {
    for (final s in newSections) {
      final String key = _normalizeSectionTitle(s.title);
      if (s.title != null && sectionTitles.add(key)) {
        rawSections.add(s);
      } else if (s.title != null) {
        final idx = rawSections.indexWhere((x) => _normalizeSectionTitle(x.title) == key);
        if (idx != -1) {
          if (s.presentation != SectionPresentation.poster || rawSections[idx].presentation == SectionPresentation.poster) {
            rawSections[idx] = s;
          }
        }
      } else if (s.type == HomeSectionType.continueWatching) {
        if (!rawSections.any((x) => x.type == HomeSectionType.continueWatching)) {
          rawSections.add(s);
        }
      }
    }
  }

  // --- ETAPA 1: CACHÉ (Instantánea) ---
  final cachedData = box.get(cacheKey);
  if (cachedData != null) {
    try {
      final homeResponse = HomeResponse.fromJson(Map<String, dynamic>.from(cachedData as Map));
      final mapped = _mapResponseToLayout(homeResponse, currentCategory);
      final needsNewEp = currentCategory == 'animes' || currentCategory == 'kdramas' || currentCategory == 'inicio';
      final hasNewEp = mapped.any((s) => (s.title ?? '').toLowerCase().startsWith('episodios nuevos'));
      if (needsNewEp && !hasNewEp) {
        await box.delete(cacheKey);
      } else {
        addUniqueSections(mapped);
        yield SectionComposer.compose(rawSections);
      }
    } catch (_) {}
  }

  // --- ETAPA 2: EDITORIAL (Rápida ~400ms) ---
  final editorialFutures = <Future<EditorialResponse>>[
    if (currentCategory == 'inicio') ...[
      repo.getEditorial(imgSize: 'w780', category: 'películas', userId: userId).timeout(const Duration(seconds: 5)).catchError((_) => const EditorialResponse(generatedAt: '', locale: '', sections: [])),
      repo.getEditorial(imgSize: 'w780', category: 'series', userId: userId).timeout(const Duration(seconds: 5)).catchError((_) => const EditorialResponse(generatedAt: '', locale: '', sections: [])),
      repo.getEditorial(imgSize: 'w780', category: 'animes', userId: userId).timeout(const Duration(seconds: 5)).catchError((_) => const EditorialResponse(generatedAt: '', locale: '', sections: [])),
      repo.getEditorial(imgSize: 'w780', category: 'kdrama', userId: userId).timeout(const Duration(seconds: 5)).catchError((_) => const EditorialResponse(generatedAt: '', locale: '', sections: [])),
    ] else
      repo.getEditorial(imgSize: 'w780', category: currentCategory, userId: userId).timeout(const Duration(seconds: 5)).catchError((_) => const EditorialResponse(generatedAt: '', locale: '', sections: []))
  ];

  final userHomeFuture = repo.getUserHome(userId: userId, category: currentCategory).timeout(const Duration(seconds: 15)).catchError((e) {
    debugPrint('[homeLayoutProvider] user/home error: $e');
    return const HomeResponse(userId: '', maturityLevel: '', sections: [], generatedAt: '');
  });

  final editorialResponses = await Future.wait(editorialFutures);
  if (currentCategory == 'inicio') {
    final List<List<HomeLayoutSection>> catSections = [];
    final catNames = ['películas', 'series', 'animes', 'kdrama'];
    for (int i = 0; i < editorialResponses.length; i++) {
      final ed = editorialResponses[i];
      if (ed.sections.isNotEmpty) {
        final cat = i < catNames.length ? catNames[i] : 'inicio';
        catSections.add(_mapEditorialResponseToLayout(ed, cat));
      }
    }
    final interleaved = _interleaveInicioSections(catSections);
    rawSections.clear();
    sectionTitles.clear();
    addUniqueSections(interleaved);
  } else {
    for (final ed in editorialResponses) {
      if (ed.sections.isNotEmpty) {
        final mapped = _mapEditorialResponseToLayout(ed, currentCategory);
        final interleavedCat = _interleaveCategorySections(mapped);
        addUniqueSections(interleavedCat);
      }
    }
  }

  // [Senior UX Fix] La fila "Continuar Viendo" se inyecta SIEMPRE en todas
  // las pestañas, no solo cuando `user/home` (etapa 3) devuelve secciones.
  // Ese endpoint se consulta en el backend de la categoría (Animes → servidor
  // de anime): si viene vacío o falla, la pestaña se quedaba SIN la fila
  // mientras Inicio sí la mostraba. El widget de UI se oculta solo si no hay
  // historial que mostrar (SizedBox.shrink), así que aquí solo nos
  // aseguramos de que la sección exista. Se inserta en la posición 0 para no
  // hacerla saltar de sitio cuando la etapa 3 reordena (jerarquía: fila
  // Continuar Viendo primero). La etapa 3 deduplica por tipo/título, así que
  // no se duplica.
  final bool hasContinueWatching =
      rawSections.any((s) => s.type == HomeSectionType.continueWatching);
  if (!hasContinueWatching) {
    rawSections.insert(
      0,
      const HomeLayoutSection(
        type: HomeSectionType.continueWatching,
        presentation: SectionPresentation.wide,
      ),
    );
  }

  yield SectionComposer.compose(rawSections);

  // --- ETAPA 3: PERSONALIZACIÓN (Lenta ~4-10s) ---
  final homeResponse = await userHomeFuture;
  if (homeResponse.sections.isNotEmpty) {
    // user/home trae su propia copia del TOP10 ("Top 10 Animes del Día", con
    // tilde, ~3 items) que duplicaba a la del editorial/endpoint ("Top 10
    // Animes del Dia", sin tilde, 10 items): se reemplaza por la del endpoint
    // conservando la posición, y luego el dedupe normalizado deja UNA sola.
    final personalizedSections = _replaceTop10WithEndpoint(
      _mapResponseToLayout(homeResponse, currentCategory),
      rawSections,
    );
    await box.put(cacheKey, homeResponse.toJson());

    if (currentCategory == 'inicio') {
      final combinedInterleaved = _interleaveInicioSections([
        personalizedSections,
        rawSections,
      ]);
      rawSections.clear();
      sectionTitles.clear();
      addUniqueSections(combinedInterleaved);
      final composed = SectionComposer.compose(rawSections);
      if (composed.isNotEmpty) {
        _homeMemoryCache[cacheKey] = (ts: DateTime.now(), sections: composed);
      }
      yield composed;
    } else {
      final List<HomeLayoutSection> finalSections = [];
      final Set<String> finalTitles = {};
      // Respetar estrictamente el orden de secciones enviado por el servidor.
      for (final s in personalizedSections) {
        if (s.title != null && finalTitles.add(_normalizeSectionTitle(s.title))) finalSections.add(s);
        else if (s.type == HomeSectionType.continueWatching) finalSections.add(s);
      }
      for (final s in rawSections) {
        if (s.title != null && !finalTitles.contains(_normalizeSectionTitle(s.title))) finalSections.add(s);
      }
      final composed = SectionComposer.compose(finalSections);
      if (composed.isNotEmpty) {
        _homeMemoryCache[cacheKey] = (ts: DateTime.now(), sections: composed);
      }
      yield composed;
    }
  }
});

List<HomeLayoutSection> _mapEditorialResponseToLayout(EditorialResponse response, String category) {
  final List<HomeLayoutSection> layout = [];
  for (final section in response.sections) {
    if (section.items.isEmpty) continue;

    final presentation = SectionPresentationResolver.resolve(
      section.badge,
      id: section.title,
      serverFormat: section.format,
    );
    debugPrint('[HomeProvider] editorial "${section.title}" badge="${section.badge}" serverFormat="${section.format}" -> $presentation');
    final isMovie = section.badge.toLowerCase().contains('movie') || category == 'películas';

    final row = EditorialRow(
      badge: editorialBadgeFromString(section.badge) ?? EditorialBadge.essential,
      title: section.title,
      subtitle: section.subtitle,
      items: section.items.map((e) => _mapEditorialItemToMediaItem(e, sectionId: section.id)).toList(),
      isMovie: isMovie,
      format: presentation,
      verMas: section.verMas,
    );

    layout.add(HomeLayoutSection(
      type: HomeSectionType.editorial,
      title: section.title,
      data: row,
      presentation: presentation,
      serverFormat: section.format,
    ));
  }
  return layout;
}

// El método _getCategoryLayout ha sido deprecated en favor de la personalización completa por categoría desde el servidor.
// Se mantiene como referencia interna o fallback si fuera necesario.

List<HomeLayoutSection> _mapResponseToLayout(HomeResponse response, String category) {
  final List<HomeLayoutSection> layout = [];

  // [Senior UX Fix] Forzar "Continuar Viendo" siempre al inicio de la pestaña
  // El widget de UI se encargará de ocultarse si el historial está vacío (SizedBox.shrink).
  layout.add(HomeLayoutSection(
    type: HomeSectionType.continueWatching,
    presentation: SectionPresentation.wide,
  ));

  for (final section in response.sections) {
    try {
      if (section.items.isEmpty) continue; // Omitir secciones vacías de forma segura
      
      // Evitar duplicar la sección de continuar viendo si el backend la envía
      if (section.type.toLowerCase().contains('watching') || section.type.toLowerCase().contains('continue')) {
        continue;
      }

      final sectionType = _mapApiSectionType(section.type);
      final List<MediaItem> mediaItems = section.items.map((item) => _mapHomeItemToMediaItem(item, section.id)).toList();

      final String? contextualSubtitle = section.subtitle ?? PersonalizedHomeHelper.getContextSubtitle(section.reasonKeys);

      final apiType = section.type.toLowerCase();
      EditorialBadge badge = EditorialBadge.essential;

      // 1. [Senior UX Rhythm] Asignación de formato ideal según el tipo de sección
      if (apiType == 'editorial_for_you') {
        badge = EditorialBadge.mythical;
      }

      // 2. [Senior UX Resolver] Determinar presentación visual mediante el Resolver Global
      final presentation = SectionPresentationResolver.resolve(
        section.type,
        id: section.title,
        serverFormat: section.format,
      );
      debugPrint('[HomeProvider] section "${section.title}" type="${section.type}" serverFormat="${section.format}" -> $presentation');

      final row = EditorialRow(
        badge: badge,
        title: section.title,
        subtitle: contextualSubtitle,
        items: mediaItems,
        isMovie: mediaItems.any((item) => item.type == MediaType.movie),
        format: presentation,
        verMas: section.verMas,
      );

      layout.add(HomeLayoutSection(
        type: sectionType,
        title: section.title,
        data: row,
        presentation: presentation,
        serverFormat: section.format,
      ));
    } catch (e) {
      debugPrint('[HomeProvider] Error mapping section ${section.title}: $e');
    }
  }
  return layout;
}

HomeLayoutSection _promoteSectionToWide(HomeLayoutSection sec) => sec;

HomeLayoutSection _promoteSectionToExpandablePoster(HomeLayoutSection sec) {
  dynamic newData = sec.data;
  if (sec.data is EditorialRow) {
    newData = (sec.data as EditorialRow).copyWith(format: SectionPresentation.expandablePoster);
  }
  return sec.copyWith(
    presentation: SectionPresentation.expandablePoster,
    serverFormat: 'expandable_poster',
    data: newData,
  );
}

/// Senior Helper: Intercala y aleatoriza secciones de las 4 categorías (anime, películas, series, kdramas)
/// para la pestaña 'Inicio' con el ritmo estándar (Poster -> Poster -> Wide / PosterLarge para romper monotonía).
List<HomeLayoutSection> _interleaveInicioSections(
  List<List<HomeLayoutSection>> categoryLists, {
  int? seed,
}) {
  final int timeSeed = seed ?? (DateTime.now().millisecondsSinceEpoch ~/ const Duration(hours: 4).inMilliseconds);
  final rnd = Random(timeSeed);

  // 1. Clasificar jerárquicamente secciones estructurales fijas
  HomeLayoutSection? continueWatchingSec;
  HomeLayoutSection? primaryTop10Sec;
  HomeLayoutSection? primaryPosterLargeSec;

  final Set<String> seenTitles = {};
  final List<List<HomeLayoutSection>> availablePools = [];

  for (final list in categoryLists) {
    final List<HomeLayoutSection> pool = [];
    for (final sec in list) {
      if (sec.type == HomeSectionType.continueWatching) {
        continueWatchingSec ??= sec;
      } else if (sec.presentation == SectionPresentation.top10 && primaryTop10Sec == null) {
        primaryTop10Sec = sec;
      } else if ((sec.presentation == SectionPresentation.expandablePoster ||
                  sec.presentation == SectionPresentation.posterLarge) &&
                 primaryPosterLargeSec == null) {
        primaryPosterLargeSec = sec;
      } else {
        pool.add(sec);
      }
    }
    pool.shuffle(rnd);
    availablePools.add(pool);
  }

  final List<HomeLayoutSection> result = [];

  // Jerarquía posición 0: Continuar Viendo (WIDE)
  if (continueWatchingSec != null) {
    result.add(continueWatchingSec);
    if (continueWatchingSec.title != null) seenTitles.add(continueWatchingSec.title!);
  }

  // Jerarquía posición 1: Ranking / Top 10 Principal (TOP10)
  if (primaryTop10Sec != null) {
    if (primaryTop10Sec.title != null && seenTitles.add(primaryTop10Sec.title!)) {
      result.add(primaryTop10Sec);
    }
  }

  // Jerarquía posición 2: Sección Destacada Principal (POSTER_LARGE)
  if (primaryPosterLargeSec != null) {
    if (primaryPosterLargeSec.title != null && seenTitles.add(primaryPosterLargeSec.title!)) {
      result.add(primaryPosterLargeSec);
    }
  }

  // Extraer "Episodios nuevos" de cada pool para Inicio (con etiqueta de categoría)
  // sin que el loop de armonía (que evita wide contiguos) las descarte.
  for (final pool in availablePools) {
    for (int i = 0; i < pool.length; i++) {
      final sec = pool[i];
      if ((sec.title ?? '').toLowerCase() == 'episodios nuevos') {
        pool.removeAt(i);
        i--;
        final row = sec.data is EditorialRow ? sec.data as EditorialRow : null;
        final first = row != null && row.items.isNotEmpty ? row.items.first : null;
        final rawKind = (first?.card?.kind ?? first?.type.name ?? '').toLowerCase();
        final src = (first?.source ?? '').toLowerCase();
        final url = (first?.detailUrl ?? first?.card?.url ?? '').toLowerCase();
        final isKdrama = rawKind.contains('kdrama') ||
            src.contains('dorama') ||
            src.contains('tudorama') ||
            url.contains('dorama') ||
            url.contains('tudorama');
        final tag = isKdrama ? 'KDrama' : 'Anime';
        final labeledTitle = 'Episodios nuevos ($tag)';
        if (seenTitles.add(labeledTitle)) {
          result.add(HomeLayoutSection(
            type: sec.type,
            presentation: sec.presentation,
            title: labeledTitle,
            data: row != null
                ? EditorialRow(
                    title: labeledTitle,
                    subtitle: row.subtitle,
                    items: row.items,
                    badge: row.badge,
                    format: row.format,
                    verMas: row.verMas,
                  )
                : sec.data,
          ));
        }
      }
    }
  }

  // Orden inicial de categorías para intercalado
  final List<int> categoryOrder = List.generate(availablePools.length, (i) => i);
  categoryOrder.shuffle(rnd);

  int categoryPointer = 0;

  // 2. Loop de armonía visual estándar (Poster -> Poster -> Wide)
  while (availablePools.any((pool) => pool.isNotEmpty)) {
    SectionPresentation? forbiddenFormat;
    SectionPresentation? preferredFormat;

    if (result.isNotEmpty) {
      final lastFormat = result.last.presentation;
      if (lastFormat == SectionPresentation.wide) {
        forbiddenFormat = SectionPresentation.wide; // Evita wide contiguo
      } else if (lastFormat == SectionPresentation.top10) {
        forbiddenFormat = SectionPresentation.top10; // Evita top10 contiguo
      } else if (lastFormat == SectionPresentation.expandablePoster) {
        forbiddenFormat = SectionPresentation.expandablePoster; // Evita expandablePoster contiguo
      } else if (result.length >= 2 &&
          result[result.length - 1].presentation == SectionPresentation.poster &&
          result[result.length - 2].presentation == SectionPresentation.poster) {
        preferredFormat = SectionPresentation.wide;
      }
    }

    HomeLayoutSection? bestCandidate;
    int? chosenCategoryIndex;
    int? chosenItemIndex;

    // Intento 1: Buscar candidato con formato adecuado de una categoría distinta a la anterior
    for (int step = 0; step < availablePools.length; step++) {
      final catIdx = categoryOrder[(categoryPointer + step) % availablePools.length];
      final pool = availablePools[catIdx];

      for (int i = 0; i < pool.length; i++) {
        final candidate = pool[i];
        final title = candidate.title;

        if (title != null && title.toLowerCase() != 'episodios nuevos' && seenTitles.contains(title)) {
          pool.removeAt(i);
          i--;
          continue;
        }

        final fmt = candidate.presentation;

        if (forbiddenFormat != null && fmt == forbiddenFormat) {
          continue; // Evita repetir el mismo formato especial consecutivamente
        }

        if (preferredFormat != null && fmt != preferredFormat) {
          if (preferredFormat == SectionPresentation.wide &&
              fmt == SectionPresentation.poster) {
            bestCandidate = _promoteSectionToWide(candidate);
            chosenCategoryIndex = catIdx;
            chosenItemIndex = i;
            break;
          }
          if (bestCandidate == null) {
            bestCandidate = candidate;
            chosenCategoryIndex = catIdx;
            chosenItemIndex = i;
          }
          continue;
        }

        bestCandidate = candidate;
        chosenCategoryIndex = catIdx;
        chosenItemIndex = i;
        break;
      }

      if (bestCandidate != null && (preferredFormat == null || bestCandidate.presentation == preferredFormat)) {
        break;
      }
    }

    // Intento 2: Fallback si no hubo candidato ideal en la rotación
    if (bestCandidate == null) {
      for (int pass = 0; pass < 2 && bestCandidate == null; pass++) {
        final bool strictHarmony = pass == 0;
        for (int step = 0; step < availablePools.length && bestCandidate == null; step++) {
          final catIdx = categoryOrder[(categoryPointer + step) % availablePools.length];
          final pool = availablePools[catIdx];

          for (int i = 0; i < pool.length; i++) {
            final candidate = pool[i];
            final title = candidate.title;

            if (title != null && title.toLowerCase() != 'episodios nuevos' && seenTitles.contains(title)) {
              pool.removeAt(i);
              i--;
              continue;
            }

            if (strictHarmony && forbiddenFormat != null && candidate.presentation == forbiddenFormat) {
              continue;
            }

            bestCandidate = candidate;
            chosenCategoryIndex = catIdx;
            chosenItemIndex = i;
            break;
          }
        }
      }
    }

    if (bestCandidate != null && chosenCategoryIndex != null && chosenItemIndex != null) {
      result.add(bestCandidate);
      if (bestCandidate.title != null) seenTitles.add(bestCandidate.title!);
      availablePools[chosenCategoryIndex].removeAt(chosenItemIndex);
      categoryPointer = (chosenCategoryIndex + 1) % availablePools.length;
    } else {
      break;
    }
  }

  debugPrint('✨ [_interleaveInicioSections] Order (${result.length} sections):');
  for (int i = 0; i < result.length; i++) {
    final s = result[i];
    final isLarge = s.presentation == SectionPresentation.expandablePoster;
    debugPrint('   [$i] ${isLarge ? "🌟 [POSTER_LARGE ACTIVATED]" : "   [${s.presentation.name}]"} "${s.title}" (${s.type.name})');
  }

  return result;
}

List<HomeLayoutSection> _interleaveCategorySections(List<HomeLayoutSection> sections) {
  if (sections.isEmpty) return sections;

  HomeLayoutSection? continueWatchingSec;
  HomeLayoutSection? primaryTop10Sec;
  HomeLayoutSection? primaryPosterLargeSec;

  final List<HomeLayoutSection> pool = [];
  for (final sec in sections) {
    if (sec.type == HomeSectionType.continueWatching) {
      continueWatchingSec ??= sec;
    } else if (sec.presentation == SectionPresentation.top10 && primaryTop10Sec == null) {
      primaryTop10Sec = sec;
    } else if ((sec.presentation == SectionPresentation.expandablePoster ||
                sec.presentation == SectionPresentation.posterLarge) &&
               primaryPosterLargeSec == null) {
      primaryPosterLargeSec = sec;
    } else {
      pool.add(sec);
    }
  }

  final List<HomeLayoutSection> result = [];

  if (continueWatchingSec != null) result.add(continueWatchingSec);
  if (primaryTop10Sec != null) result.add(primaryTop10Sec);
  if (primaryPosterLargeSec != null) result.add(primaryPosterLargeSec);

  while (pool.isNotEmpty) {
    SectionPresentation? forbiddenFormat;

    if (result.isNotEmpty) {
      final lastFormat = result.last.presentation;
      if (lastFormat == SectionPresentation.wide) {
        forbiddenFormat = SectionPresentation.wide;
      } else if (lastFormat == SectionPresentation.top10) {
        forbiddenFormat = SectionPresentation.top10;
      } else if (lastFormat == SectionPresentation.expandablePoster || lastFormat == SectionPresentation.posterLarge) {
        forbiddenFormat = SectionPresentation.expandablePoster;
      }
    }

    HomeLayoutSection? bestCandidate;
    int? chosenIndex;

    for (int i = 0; i < pool.length; i++) {
      final candidate = pool[i];
      final fmt = candidate.presentation;

      if (forbiddenFormat != null && fmt == forbiddenFormat) {
        continue;
      }

      bestCandidate = candidate;
      chosenIndex = i;
      break;
    }

    if (bestCandidate == null && pool.isNotEmpty) {
      chosenIndex = 0;
      bestCandidate = pool[0];
    }

    if (bestCandidate != null && chosenIndex != null) {
      result.add(bestCandidate);
      pool.removeAt(chosenIndex);
    } else {
      break;
    }
  }

  return result;
}

HomeSectionType _mapApiSectionType(String apiType) {
  switch (apiType.toLowerCase()) {
    case 'editorial':
    case 'editorial_for_you':
      return HomeSectionType.editorial;
    case 'recommendation':
    case 'for_you':
    case 'more_of_genre':
    case 'because_you_watched':
      return HomeSectionType.recommendation;
    case 'continue_watching':
      return HomeSectionType.continueWatching;
    default:
      return HomeSectionType.editorial;
  }
}

MediaItem _mapHomeItemToMediaItem(HomeItem item, String sectionId) {
  final String rawKind = item.kind?.toLowerCase() ?? '';
  MediaType mediaType = MediaType.series;
  if (rawKind == 'anime' || rawKind == 'tv_anime' || rawKind == 'movie_anime') mediaType = MediaType.anime;
  else if (rawKind == 'movie' || rawKind == 'pelicula') mediaType = MediaType.movie;
  else if (rawKind == 'kdrama') mediaType = MediaType.kdrama;
  else if (rawKind == 'series') mediaType = MediaType.series;

  final String? resolvedSubtitle = PersonalizedHomeHelper.getContextSubtitle(item.reasonKeys);

  // Senior Fix: Fallback de imagen horizontal si no viene del servidor
  final String effectiveBanner = (item.backdropUrl != null && item.backdropUrl!.isNotEmpty)
      ? item.backdropUrl!
      : (item.posterUrl ?? '');

  // Senior Fix: Preservar source/sources reales del servidor (OnlyPelis/GnulaHD) si vienen
  final String effectiveSource = (item.source != null && item.source!.isNotEmpty)
      ? item.source!
      : (item.sources.isNotEmpty ? item.sources.first.source : '');
  // Senior Fix: El hero de películas no trae `url` de página y `HomeItem.fromJson`
  // cae a `detailUrl`, que es una ruta relativa de API (/api/detail/movie?title=…).
  // Esa ruta NO es reproducible: `UrlSecurityValidator` la rechaza y el extract
  // falla con "[SECURITY] URL con esquema no permitido". Si `sources` trae la URL
  // http real de la fuente, esa es la URL jugable de la tarjeta.
  String effectiveUrl = item.url ?? item.detailUrl ?? item.id;
  if (!isHttpUrl(effectiveUrl) && item.sources.isNotEmpty) {
    String? realUrl;
    for (final s in item.sources) {
      if (!isHttpUrl(s.url)) continue;
      if (effectiveSource.isEmpty || s.source == effectiveSource) {
        realUrl = s.url;
        break;
      }
      realUrl ??= s.url;
    }
    if (realUrl != null) effectiveUrl = realUrl;
  }
  final List<SourceItem> effectiveSources = item.sources.isNotEmpty
      ? item.sources
      : (effectiveSource.isNotEmpty ? [SourceItem(source: effectiveSource, url: effectiveUrl, quality: 'HD')] : const []);
  final card = SearchResult(
    title: item.title,
    url: effectiveUrl,
    source: effectiveSource,
    quality: 'HD',
    thumbnail: item.posterUrl ?? '',
    banner: effectiveBanner,
    logo: item.logoUrl,
    score: item.score ?? item.rating,
    year: item.year,
    kind: item.kind,
    type: item.type,
    sources: effectiveSources,
  );

  PlaybackHistory? progressHistory;
  if (item.progress != null && item.progress is Map) {
    try {
      final map = Map<String, dynamic>.from(item.progress as Map);
      // Casting ultra-resiliente
      final pos = map['positionInMilliseconds'] ?? map['position'] ?? 0;
      final dur = map['durationInMilliseconds'] ?? map['duration'] ?? 0;
      
      progressHistory = PlaybackHistory(
        contentId: item.id,
        positionInMilliseconds: pos is num ? pos.toInt() : 0,
        durationInMilliseconds: dur is num ? dur.toInt() : 0,
        updatedAt: DateTime.now(),
        title: item.title,
        posterUrl: ApiEndpoints.proxyImage(item.posterUrl, category: rawKind, source: item.detailUrl),
        bannerUrl: ApiEndpoints.proxyImage(effectiveBanner, highQuality: true, category: rawKind, source: item.detailUrl),
        logoUrl: item.logoUrl,
        category: rawKind,
        source: effectiveSource,
        url: item.detailUrl ?? effectiveUrl,
        kind: item.kind,
        type: item.type,
        year: item.year,
        alternativeSources: [card],
      );
    } catch (_) {}
  }

  return MediaItem(
    id: item.id,
    title: item.title,
    posterUrl: ApiEndpoints.proxyImage(item.posterUrl, category: rawKind, source: effectiveSource),
    bannerUrl: ApiEndpoints.proxyImage(effectiveBanner, highQuality: true, category: rawKind, source: effectiveSource),
    logoUrl: item.logoUrl,
    isBannerFallback: item.isBannerFallback,
    type: mediaType,
    rating: item.rating ?? item.score,
    subtitle: resolvedSubtitle,
    year: item.year,
    episode: item.episode,
    detailUrl: item.detailUrl,
    animeId: item.animeId,
    score: item.score,
    reasonKeys: item.reasonKeys,
    playbackHistory: progressHistory,
    sectionId: sectionId,
    source: effectiveSource,
    card: card.copyWith(sectionId: sectionId),
  );
}

final editorialRowsProvider = FutureProvider.family<List<EditorialRow>, String>((ref, category) async {
  final sections = await ref.watch(editorialSectionsProvider(category).future);
  
  final List<EditorialRow> rows = sections.map((section) {
    final badge = editorialBadgeFromString(section.badge);
    final isMovie = section.badge.toLowerCase().contains('movie');
    
    // Usamos el resolver para determinar la presentación editorial
    final presentation = SectionPresentationResolver.resolve(
      section.badge, 
      id: section.title,
      serverFormat: section.format,
    );

    return EditorialRow(
      badge: badge ?? EditorialBadge.essential,
      title: section.title,
      subtitle: section.subtitle,
      isMovie: isMovie,
      format: presentation,
      items: section.items.map((e) => _mapEditorialItemToMediaItem(e, sectionId: section.id)).toList(),
      verMas: section.verMas,
    );
  }).toList();

  // Senior Logic: Ordenar secciones por jerarquía de prestigio editorial
  int getPriority(EditorialBadge badge) {
    switch (badge) {
      case EditorialBadge.mythical: return 0;
      case EditorialBadge.masterpiece: return 1;
      case EditorialBadge.movieEssential: return 2;
      case EditorialBadge.essential: return 3;
      case EditorialBadge.starter: return 4;
      case EditorialBadge.favorite: return 5;
      case EditorialBadge.awardWinner: return 6;
      case EditorialBadge.classic: return 7;
      case EditorialBadge.hiddenGem: return 8;
    }
  }

  rows.sort((a, b) => getPriority(a.badge).compareTo(getPriority(b.badge)));
  return rows;
});

MediaItem _mapEditorialItemToMediaItem(EditorialItem result, {String? sectionId}) {
  MediaType type = MediaType.series;
  final s = result.source.toLowerCase();
  final t = result.title.toLowerCase();
  final sub = result.subtitle?.toLowerCase() ?? '';
  // El backend entrega el tipo canónico en `kind`
  // (movie / series / anime / movie_anime): es más fiable que las heurísticas
  // por badge/subtítulo/source (un movie del server de películas no lo dice).
  final kind = (result.kind ?? '').toLowerCase();
  
  final isAnime = result.badge.toLowerCase().contains('anime') || 
                  sub.contains('anime') || 
                  s.contains('jkanime') || s.contains('animejara') || s.contains('animed23');
                  
  final isKdrama = s.contains('tudorama') || s.contains('dorama') || s.contains('pandrama') || s.contains('doramaslatinox') || sub.contains('drama');
  
  final isMovie = result.badge.toLowerCase().contains('movie') || 
                  sub.contains('película') ||
                  t.contains('película');

  if (isAnime || kind == 'anime' || kind == 'movie_anime') type = MediaType.anime;
  else if (isKdrama || kind == 'kdrama' || kind == 'dorama') type = MediaType.kdrama;
  else if (isMovie || kind == 'movie') type = MediaType.movie;
  else if (kind == 'series' || kind == 'tv') type = MediaType.series;

  String? displaySubtitle = result.subtitle;
  if (type != MediaType.anime) {
    displaySubtitle = null; // Senior Fix: Eliminamos el año como subtítulo por petición UX
  } else if (displaySubtitle != null &&
      (displaySubtitle.toLowerCase().contains('1 ep') || displaySubtitle.toLowerCase().contains('película'))) {
    displaySubtitle = null; // Senior Fix: Ocultar año incluso en animes/ovas
  }

  // Senior Fix: Asegurar que el source sea un nombre de servidor válido para UrlUtils
  String effectiveSource = result.source;
  if (effectiveSource.isEmpty) {
    if (result.id.contains('jkanime.net')) effectiveSource = 'JKAnime';
    else if (result.id.contains('animejara.com')) effectiveSource = 'AnimeJara';
    else if (result.id.contains('tudorama')) effectiveSource = 'TuDorama';
    else if (result.id.contains('doramaslatinox')) effectiveSource = 'DoramasLatinox';
    else if (result.id.contains('repelishd')) effectiveSource = 'RepelisHD';
    else if (result.id.contains('cuevana')) effectiveSource = 'Cuevana';
    else if (result.id.contains('doramasmp4')) effectiveSource = 'DoramasMP4';
    else if (result.id.contains('latinoyt')) effectiveSource = 'LatinoYT';
    else if (result.id.contains('veranime')) effectiveSource = 'Veranime';
    else if (result.id.contains('cinehdplus') || result.id.contains('cinehd')) effectiveSource = 'CineHDPlus';
    else if (result.id.contains('cliver')) effectiveSource = 'Cliver';
    else if (result.id.contains('doramashoy')) effectiveSource = 'DoramasHoy';
  }

  // Senior Fix: Fallback de imagen horizontal para secciones WIDE editoriales
  final String effectiveBanner = (result.bannerUrl != null && result.bannerUrl!.isNotEmpty)
      ? result.bannerUrl!
      : result.posterUrl;

  return MediaItem(
    id: result.id,
    title: result.title,
    romaji: result.romaji,
    english: result.english,
    posterUrl: ApiEndpoints.proxyImage(result.posterUrl, source: effectiveSource, category: result.kind),
    bannerUrl: ApiEndpoints.proxyImage(effectiveBanner, source: effectiveSource, category: result.kind),
    logoUrl: result.logoUrl,
    isBannerFallback: result.isBannerFallback,
    type: type,
    rating: result.rating,
    source: effectiveSource,
    year: int.tryParse(result.year ?? ''),
    episode: result.episode,
    airingAt: result.airingAt,
    synopsis: result.synopsis,
    subtitle: displaySubtitle,
    aired: type == MediaType.movie || (result.subtitle?.toLowerCase().contains('finalizado') ?? false) || (result.status?.toLowerCase().contains('finalizado') ?? false),
    genres: result.genres,
    certification: result.certification,
    available: sectionId == 'genreUpcoming' ? false : result.available,
    detailUrl: sectionId == 'genreUpcoming' ? '' : (result.detailUrl ?? result.url),
    tmdbId: result.tmdbId,
    sectionId: sectionId,
    card: SearchResult(
      title: result.title,
      url: sectionId == 'genreUpcoming' ? '' : (result.url ?? result.detailUrl ?? result.id),
      quality: result.type ?? 'TV',
      thumbnail: result.posterUrl,
      banner: result.bannerUrl,
      source: effectiveSource,
      romaji: result.romaji,
      english: result.english,
      year: int.tryParse(result.year ?? ''),
      score: result.rating,
      synopsis: result.synopsis,
      trailerKey: result.trailerKey,
      kind: result.kind,
      type: result.type,
      genres: result.genres,
      sources: result.sources,
      sectionId: sectionId,
    ),
  );
}

final animeMoviesProvider = FutureProvider<List<MediaItem>>((ref) async {
  ref.keepAlive();
  final repo = ref.watch(aurisRepositoryProvider);
  final response = await repo.search('movie_anime', '');
  return response.results.map((r) => _mapSearchResultToMediaItem(r, 'movie_anime')).toList();
});

String _mapUiCategoryToApi(String uiCategory) {
  switch (uiCategory.toLowerCase()) {
    case 'animes': return 'anime';
    case 'películas': return 'peliculas';
    case 'series': return 'series';
    case 'kdrama': return 'kdrama';
    default: return 'anime';
  }
}

MediaItem _mapSearchResultToMediaItem(SearchResult result, String category) {
  MediaType type = MediaType.series;
  final c = category.toLowerCase();
  
  if (c.contains('anime')) type = MediaType.anime;
  else if (c.contains('movie') || c.contains('pelicula')) type = MediaType.movie;
  else if (c.contains('drama')) type = MediaType.kdrama;
  else if (c.contains('series')) type = MediaType.series;

  final isFinished = result.status?.toLowerCase() == 'finished';

  // Senior Fix: Asegurar que el source sea un nombre de servidor válido
  String effectiveSource = result.source;
  if (effectiveSource.isEmpty) {
    if (result.url.contains('jkanime.net')) effectiveSource = 'JKAnime';
    else if (result.url.contains('animejara.com')) effectiveSource = 'AnimeJara';
    else if (result.url.contains('tudorama')) effectiveSource = 'TuDorama';
    else if (result.url.contains('doramaslatinox')) effectiveSource = 'DoramasLatinox';
    else if (result.url.contains('repelishd')) effectiveSource = 'RepelisHD';
    else if (result.url.contains('cuevana')) effectiveSource = 'Cuevana';
    else if (result.url.contains('doramasmp4')) effectiveSource = 'DoramasMP4';
    else if (result.url.contains('latinoyt')) effectiveSource = 'LatinoYT';
    else if (result.url.contains('veranime')) effectiveSource = 'Veranime';
    else if (result.url.contains('cinehdplus') || result.url.contains('cinehd')) effectiveSource = 'CineHDPlus';
    else if (result.url.contains('cliver')) effectiveSource = 'Cliver';
    else if (result.url.contains('doramashoy')) effectiveSource = 'DoramasHoy';
  }

  // Senior Fix: Eliminamos el año como subtítulo por petición UX
  const String? displaySubtitle = null;

  return MediaItem(
    id: result.url,
    title: result.title,
    romaji: result.romaji,
    english: result.english,
    posterUrl: ApiEndpoints.proxyImage(result.thumbnail, policy: ImageSize.poster, fallbackUrl: result.tmdbThumbnail),
    bannerUrl: ApiEndpoints.proxyImage(result.banner, policy: ImageSize.banner, fallbackUrl: result.tmdbBanner),
    logoUrl: result.logo,
    type: type,
    rating: result.score,
    source: effectiveSource,
    year: result.year,
    trailerKey: result.trailerKey,
    synopsis: result.synopsis,
    subtitle: displaySubtitle,
    aired: type == MediaType.movie || isFinished,
    genres: result.genres ?? const [], // Senior Fix: Mapear géneros desde SearchResult
    card: result,
  );
}

final trendingListProvider = AsyncNotifierProvider.family<TrendingListNotifier, List<MediaItem>, String>(() {
  return TrendingListNotifier();
});

class TrendingListNotifier extends FamilyAsyncNotifier<List<MediaItem>, String> {
  @override
  FutureOr<List<MediaItem>> build(String arg) async {
    ref.keepAlive();
    final box = Hive.box('home_cache');
    final cacheKey = 'trending_$arg';
    final cachedData = box.get(cacheKey);

    if (cachedData != null) {
      try {
        final List<dynamic> list = cachedData as List<dynamic>;
        final items = list.map((e) => _mapJsonToMediaItem(Map<String, dynamic>.from(e as Map))).toList();
        _refreshTrending(arg);
        return items;
      } catch (e) {}
    }
    return _refreshTrending(arg);
  }

  Future<List<MediaItem>> _refreshTrending(String uiCategory) async {
    try {
      final repo = ref.read(aurisRepositoryProvider);
      final apiCategory = _mapUiCategoryToApi(uiCategory);
      final response = await repo.search(apiCategory, '');

      final Map<String, MediaItem> uniqueItems = {};
      for (var r in response.results) {
        final item = _mapSearchResultToMediaItem(r, apiCategory);
        final key = item.title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
        if (!uniqueItems.containsKey(key)) uniqueItems[key] = item;
      }

      final items = uniqueItems.values.toList();
      final box = Hive.box('home_cache');
      await box.put('trending_$uiCategory', items.map((e) => _mapMediaItemToJson(e)).toList());
      state = AsyncData(items);
      return items;
    } catch (e) {
      if (state.hasValue) return state.value!;
      rethrow;
    }
  }

  Map<String, dynamic> _mapMediaItemToJson(MediaItem item) => {
    'id': item.id, 'title': item.title, 'posterUrl': item.posterUrl, 'bannerUrl': item.bannerUrl,
    'logoUrl': item.logoUrl, 'type': item.type.index, 'rating': item.rating, 'year': item.year,
    'synopsis': item.synopsis, 'romaji': item.romaji, 'english': item.english,
    'genres': item.genres, 'certification': item.certification, 'available': item.available,
    'detailUrl': item.detailUrl, 'tmdbId': item.tmdbId, 'episode': item.episode, 'airingAt': item.airingAt,
  };

  MediaType _mediaTypeFromJson(dynamic v) {
    if (v is int && v >= 0 && v < MediaType.values.length) return MediaType.values[v];
    if (v is String) {
      final s = v.toLowerCase();
      for (final t in MediaType.values) {
        if (t.name == s) return t;
      }
    }
    return MediaType.anime;
  }

  MediaItem _mapJsonToMediaItem(Map<String, dynamic> json) {
    final String? rawBanner = json['bannerUrl'] as String? ?? json['banner'] as String? ?? json['backdrop'] as String? ?? json['backdropUrl'] as String? ?? json['backdrop_url'] as String?;
    final String? rawPoster = json['posterUrl'] as String? ?? json['poster'] as String? ?? json['thumbnail'] as String? ?? json['poster_url'] as String?;
    return MediaItem(
      id: json['id'],
      title: json['title'],
      posterUrl: rawPoster ?? '',
      bannerUrl: rawBanner,
      logoUrl: json['logoUrl'] as String? ?? json['logo'] as String?,
      type: _mediaTypeFromJson(json['type']),
      rating: json['rating'],
      year: json['year'],
      synopsis: json['synopsis'],
      romaji: json['romaji'],
      english: json['english'],
      genres: (json['genres'] as List?)?.map((e) => e.toString()).toList() ?? const [],
      certification: json['certification'] as String?,
      available: (json['available'] as bool?) ?? true,
      detailUrl: json['detailUrl'] as String?,
      tmdbId: (json['tmdbId'] as num?)?.toInt(),
      episode: (json['episode'] as num?)?.toInt(),
      airingAt: (json['airingAt'] as num?)?.toInt(),
      trailerKey: json['trailerKey'] as String?, // Senior Fix: Restaurar trailer en cache
    );
  }
}

final homePrefetchProvider = FutureProvider<void>((ref) async {
  try {
    ref.watch(editorialRowsProvider('inicio').future).ignore();
    ref.watch(editorialRowsProvider('animes').future).ignore();
    ref.watch(editorialRowsProvider('películas').future).ignore();
    ref.watch(editorialRowsProvider('series').future).ignore();
    ref.watch(editorialRowsProvider('kdrama').future).ignore();
    ref.watch(trendingListProvider('animes').future).ignore();
    ref.watch(trendingListProvider('películas').future).ignore();
    ref.watch(trendingListProvider('series').future).ignore();
    ref.watch(recentEpisodesProvider.future).ignore();
  } catch (_) {}
});

final recentEpisodesProvider = FutureProvider<List<MediaItem>>((ref) async {
  ref.keepAlive();
  final schedule = await ref.watch(scheduleProvider.future);
  final todayItems = schedule.days.firstWhere((d) => d.isToday, orElse: () => schedule.days.first).items.where((item) => item.sourceAvailable).toList();

  return todayItems.map((item) {
    final ep = item.episode ?? 0;
    final isMovie = item.format?.toUpperCase() == 'MOVIE';
    final itemYear = item.year ?? (item.airingAt != null ? DateTime.fromMillisecondsSinceEpoch(item.airingAt! * 1000).year : null);
    final card = SearchResult(
      title: item.title, source: item.source ?? '', url: item.url ?? '', thumbnail: ApiEndpoints.proxyImage(item.coverImage),
      quality: item.quality ?? 'HD', kind: 'anime', type: item.type, slug: item.slug, year: itemYear, romaji: item.romaji, english: item.english,
      sources: item.sources.map((s) => SourceItem(source: s.source, url: s.url, quality: s.quality, slug: s.slug, type: s.type)).toList(),
    );
    // Senior Fix: Asegurar que el source sea un nombre de servidor válido
    String effectiveSource = item.source ?? '';
    if (effectiveSource.isEmpty && item.url != null) {
      final u = item.url!.toLowerCase();
      if (u.contains('jkanime.net')) effectiveSource = 'JKAnime';
      else if (u.contains('animejara.com')) effectiveSource = 'AnimeJara';
      else if (u.contains('animeav1.com')) effectiveSource = 'AnimeAV1';
      else if (u.contains('animed23.com')) effectiveSource = 'AnimeD23';
      else if (u.contains('cuevana')) effectiveSource = 'Cuevana';
      else if (u.contains('doramasmp4')) effectiveSource = 'DoramasMP4';
      else if (u.contains('tudorama')) effectiveSource = 'TuDorama';
      else if (u.contains('latinoyt')) effectiveSource = 'LatinoYT';
      else if (u.contains('veranime')) effectiveSource = 'Veranime';
      else if (u.contains('cinehdplus') || u.contains('cinehd')) effectiveSource = 'CineHDPlus';
      else if (u.contains('cliver')) effectiveSource = 'Cliver';
      else if (u.contains('doramashoy')) effectiveSource = 'DoramasHoy';
    }

    final String? rawBanner = (item.banner != null && item.banner!.isNotEmpty) ? item.banner : item.coverImage;
    return MediaItem(
      id: item.url ?? item.id.toString(), title: item.title, romaji: item.romaji, english: item.english,
      posterUrl: ApiEndpoints.proxyImage(item.coverImage), bannerUrl: ApiEndpoints.proxyImage(rawBanner),
      type: isMovie ? MediaType.movie : MediaType.anime, rating: item.averageScore,
      subtitle: (isMovie || ep == 0) ? null : 'Episodio $ep',
      year: item.year, source: effectiveSource, episode: ep == 0 ? null : ep, airingAt: item.airingAt,
      aired: isMovie || item.aired || item.status?.toLowerCase() == 'finished', card: card,
    );
  }).toList();
});
