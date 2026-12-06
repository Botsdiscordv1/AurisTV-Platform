import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'package:auris_core/auris_core.dart';
import '../../cast/presentation/widgets/cast_picker_sheet.dart';
import '../../../core/utils/responsive_utils.dart';
import '../../../core/utils/web_utils.dart';
import '../widgets/content_row.dart';
import '../widgets/editorial_content_row.dart';
import '../widgets/wide_content_row.dart';
import '../../../shared/widgets/airing_countdown_badge.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  final ScrollController _scrollController = ScrollController();
  final ValueNotifier<bool> _showTopBarNotifier = ValueNotifier<bool>(true);
  bool _isScrolled = false;
  double _lastOffset = 0;
  bool _splashRemoved = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _checkForUpdate();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted) ref.read(homePrefetchProvider);
      });
    });
  }

  void _checkForUpdate() {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final updateInfo = await AppUpdateService.checkForUpdate();
      if (updateInfo != null && mounted) {
        showDialog(
          context: context,
          barrierDismissible: !updateInfo.forceUpdate,
          builder: (context) =>
              AppUpdateDialog(info: updateInfo, flavor: 'mobile'),
        );
      }
    });
  }

  @override
  void dispose() {
    _showTopBarNotifier.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    final currentOffset = _scrollController.offset;
    
    // Si estamos en el inicio o over-scroll, siempre mostrar la barra superior
    if (currentOffset <= 15) {
      if (!_showTopBarNotifier.value) {
        _showTopBarNotifier.value = true;
      }
      _lastOffset = currentOffset;
      if (_isScrolled) setState(() => _isScrolled = false);
      return;
    }

    final delta = currentOffset - _lastOffset;

    // Senior Tuning: Umbral de 6px para evitar parpadeos y asegurar suavidad
    if (delta > 6 && _showTopBarNotifier.value) {
      _showTopBarNotifier.value = false;
    } else if (delta < -6 && !_showTopBarNotifier.value) {
      _showTopBarNotifier.value = true;
    }

    _lastOffset = currentOffset;

    // Senior Fix: Bajamos el umbral a 5px para una respuesta inmediata al tacto (Estilo iOS)
    final scrolled = currentOffset > 5;
    if (scrolled != _isScrolled) {
      setState(() => _isScrolled = scrolled);
    }
  }

  void _scrollToTop() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _openDetails(BuildContext context, MediaItem item, String uiCategory) {
    // Senior Logic: Si estamos en Inicio, el tipo de contenido (Anime/Movie/Drama)
    // manda sobre la categoría de la UI para asegurar que el detalle abra el servidor correcto.
    final String category = switch (uiCategory) {
      'inicio' => switch (item.type) {
        MediaType.movie => 'movie',
        MediaType.series => 'series',
        MediaType.kdrama => 'kdrama',
        _ => 'anime',
      },
      'animes' => 'anime',
      'anime_movies' => 'movie_anime',
      'películas' => 'movie',
      'series' => 'series',
      'kdrama' => 'kdrama',
      _ => 'all',
    };
    
    final source = item.source.isNotEmpty ? item.source : category;
    final metaTitle = item.romaji ?? item.english ?? item.title;
    final effectiveUrl = item.detailUrl ?? item.id;
    final String? typeVal = item.card?.type ?? item.card?.kind;

    final uri = '/content/${Uri.encodeComponent(item.title)}'
        '?source=${Uri.encodeComponent(source)}'
        '&category=${Uri.encodeComponent(category)}'
        '&url=${Uri.encodeComponent(effectiveUrl)}'
        '&metadataTitle=${Uri.encodeComponent(metaTitle)}'
        '&banner=${Uri.encodeComponent(item.bannerUrl ?? '')}'
        '&year=${item.year ?? ''}'
        '${typeVal != null ? '&type=${Uri.encodeComponent(typeVal)}' : ''}'
        '&sectionId=${Uri.encodeComponent(item.sectionId ?? '')}';
        
    // Push directo (sin post-frame): diferirlo dejaba la navegación colgada
    // si la app estaba idle (sin frames), y solo avanzaba al hacer scroll.
    if (context.mounted) context.push(uri, extra: item.toContentSeed());
  }

  Widget _buildSection(
    ComposedHomeSection section, 
    double horizontalPadding, {
    Set<String>? allowedExpandableSectionIds,
  }) {
    // Carrusel de marcas/categorías deportivas → SportsBrandCarousel
    if (section.type == HomeSectionType.brands && section.brandItems != null) {
      return SportsBrandCarousel(
        title: section.title,
        items: section.brandItems!
            .map((b) => SportsBrandItem(id: b.id, name: b.name, logoUrl: b.logoUrl, onTap: b.onTap))
            .toList(),
      );
    }

    // Filas de eventos deportivos → SportsCard (directo desde sportsItems,
    // preservando isLive/status/date/league/canales). Evita el cast `as EditorialRow`.
    if (section.sportsItems != null && section.sportsItems!.isNotEmpty) {
      return SportsEventRow(
        title: section.title,
        subtitle: section.subtitle,
        events: section.sportsItems!,
        horizontalPadding: horizontalPadding,
        // SportsCard navega a ContentSportScreen por defecto (onTap null).
      );
    }

    switch (section.type) {
      case HomeSectionType.continueWatching:
        return _ContinueWatchingSection(horizontalPadding: horizontalPadding);

      case HomeSectionType.editorial:
      case HomeSectionType.discovery:
      case HomeSectionType.recommendation:
        final row = section.data as EditorialRow;
        
        // Senior Fix: En 'Inicio' limitamos a máximo 3 secciones con formato póster grande (expandablePoster).
        // Las excedentes se degradan suavemente a póster estándar para mantener la armonía visual.
        SectionPresentation effectiveFormat = row.format;
        if ((row.format == SectionPresentation.expandablePoster ||
                row.format == SectionPresentation.posterLarge) &&
            allowedExpandableSectionIds != null &&
            !allowedExpandableSectionIds.contains(section.id)) {
          effectiveFormat = SectionPresentation.poster;
        }

        if (effectiveFormat == SectionPresentation.top10) {
          return EditorialContentRow(
            title: row.title,
            subtitle: row.subtitle,
            items: row.items,
            badge: row.badge,
            forceTopDesign: true,
            verMas: row.verMas,
            onItemTap: (item) => _openDetails(context, item, 'inicio'),
          );
        } else if (effectiveFormat == SectionPresentation.wide) {
          return WideContentRow(
            title: row.title,
            subtitle: row.subtitle,
            items: row.items.map((m) => _wideItemFromMedia(m)).toList(),
            verMas: row.verMas,
            onItemTap: (wideItem) => _openDetails(context, wideItem.originalItem as MediaItem, 'inicio'),
          );
        } else {
          return EditorialContentRow(
            title: row.title,
            subtitle: row.subtitle,
            items: row.items,
            badge: row.badge,
            format: effectiveFormat,
            verMas: row.verMas,
            onItemTap: (item) => _openDetails(context, item, 'inicio'),
          );
        }

      case HomeSectionType.top10Global:
        final top10Async = ref.watch(top10GlobalProvider);
        return top10Async.when(
          data: (items) => EditorialContentRow(
            title: section.title ?? 'Top 10 de hoy',
            subtitle: null,
            items: items,
            badge: EditorialBadge.mythical,
            forceTopDesign: true,
            onItemTap: (item) => _openDetails(context, item, 'inicio'),
          ),
          loading: () => RowSkeleton(),
          error: (err, _) => const SizedBox.shrink(),
        );

      case HomeSectionType.recentlyAdded:
        final recentAddedAsync = ref.watch(recentlyAddedProvider);
        return recentAddedAsync.when(
          data: (items) => ContentRow(
            title: section.title ?? 'Recién añadido a AurisTV',
            subtitle: null,
            items: items,
            horizontalPadding: horizontalPadding,
            onItemTap: (item) => _openDetails(context, item, 'inicio'),
          ),
          loading: () => RowSkeleton(),
          error: (err, _) => const SizedBox.shrink(),
        );

      case HomeSectionType.trendingAnime:
        final trendingAsync = ref.watch(trendingListProvider('animes'));
        return trendingAsync.when(
          data: (items) => ContentRow(
            title: section.title ?? 'Animes en tendencia',
            subtitle: null,
            items: items,
            horizontalPadding: horizontalPadding,
            onItemTap: (item) => _openDetails(context, item, 'animes'),
          ),
          loading: () => RowSkeleton(),
          error: (err, _) => const SizedBox.shrink(),
        );

      case HomeSectionType.trendingMovies:
        final movieTrendingAsync = ref.watch(trendingListProvider('películas'));
        return movieTrendingAsync.when(
          data: (items) => WideContentRow(
            title: section.title ?? 'Películas destacadas',
            subtitle: null,
            items: items.map((m) => _wideItemFromMedia(m)).toList(),
            onItemTap: (wideItem) => _openDetails(context, wideItem.originalItem as MediaItem, 'películas'),
          ),
          loading: () => RowSkeleton(isWide: true),
          error: (err, _) => const SizedBox.shrink(),
        );

      case HomeSectionType.recentEpisodes:
        final recentAsync = ref.watch(recentEpisodesProvider);
        return recentAsync.when(
          data: (items) => WideContentRow(
            title: section.title ?? 'Estrenos (Hoy)',
            subtitle: null,
            items: items.map((m) => _wideItemFromMedia(
              m,
              badgeOverlay: m.airingAt != null ? AiringCountdownBadge(airingAt: m.airingAt!, aired: m.aired) : null,
            )).toList(),
            onItemTap: (wideItem) => _openScheduleItem(context, wideItem.originalItem as MediaItem),
          ),
          loading: () => RowSkeleton(isWide: true),
          error: (err, _) => const SizedBox.shrink(),
        );

      // Marcas: ya se maneja al inicio de _buildSection (defensivo).
      case HomeSectionType.brands:
        return const SizedBox.shrink();
    }
  }

  void _openScheduleItem(BuildContext context, MediaItem item) {
    final metaTitle = item.romaji ?? item.english ?? item.title;
    final itemYear = item.year ??
        (item.airingAt != null
            ? DateTime.fromMillisecondsSinceEpoch(item.airingAt! * 1000).year
            : null);

    final seed = item.card;
    final source = seed?.source ?? item.source;
    final url = seed?.url ?? item.id;
    final quality = seed?.quality ?? '';
    final type = seed?.type ?? '';
    final kind = seed?.kind ?? (item.type == MediaType.movie ? 'movie_anime' : 'anime');
    final effectiveCat = (kind == 'movie_anime' || item.type == MediaType.movie) ? 'movie_anime' : 'anime';

    final uri =
        '/content/${Uri.encodeComponent(item.title)}?source=${Uri.encodeComponent(source)}&category=${Uri.encodeComponent(effectiveCat)}&url=${Uri.encodeComponent(url)}&metadataTitle=${Uri.encodeComponent(metaTitle)}&banner=&year=${itemYear ?? ''}&quality=${Uri.encodeComponent(quality)}&type=${Uri.encodeComponent(type)}&kind=${Uri.encodeComponent(kind)}';

    // Push directo (sin post-frame): diferirlo dejaba la navegación colgada
    // si la app estaba idle (sin frames), y solo avanzaba al hacer scroll.
    if (context.mounted) context.push(uri, extra: item.toContentSeed());
  }

  WideContentItem _wideItemFromMedia(MediaItem m, {Widget? badgeOverlay}) {
    final bool isMovieish = m.type == MediaType.movie || m.card?.kind == 'movie_anime';
    final bool isHomeInicio = ref.read(homeCategoryProvider) == 'inicio';
    final Widget? effectiveBadge = badgeOverlay ??
        (m.episode != null && m.episode! > 0
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.75),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  'Ep ${m.episode}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              )
            : null);
    return WideContentItem(
      id: m.id,
      title: m.title,
      imageUrl: ApiEndpoints.proxyImage(
        m.bannerUrl ?? m.posterUrl,
        // Senior Optimization: 1280px para películas/movie_anime para nitidez en Wide Cards
        width: isMovieish ? 1280 : 800,
      ),
      logoUrl: m.logoUrl,
      isBannerFallback: m.isBannerFallback,
      subtitle: isHomeInicio ? null : m.subtitle,
      rating: formatRating(m.rating),
      badgeOverlay: effectiveBadge,
      originalItem: m,
    );
  }

  bool _isHighQualityThumbnail(String? url) {
    if (url == null || url.isEmpty) return false;
    // Senior Logic: Solo consideramos alta calidad las imágenes de TMDB, AniList u OMDB.
    // Las miniaturas de servidores (JK, AV1, Any) suelen ser capturas de baja resolución.
    final highResHints = ['tmdb.org', 'anilist.co', 'amazon.com', 'googleusercontent.com', 'blogspot.com'];
    return highResHints.any((hint) => url.contains(hint));
  }

  @override
  Widget build(BuildContext context) {
    final currentCategory = ref.watch(homeCategoryProvider);
    ref.listen(homeCategoryProvider, (prev, next) {
      if (prev != next && prev != null && _scrollController.hasClients) {
        _scrollController.animateTo(0, duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic);
      }
      // Live: el catálogo de lacancha solo se refresca si caducó (TTL 90 s) al
      // abrir la pestaña, en vez de quedarse congelado toda la sesión.
      if (next == 'live') {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) ref.read(liveCatalogProvider.notifier).ensureFresh();
        });
      }
    });
    final isMobile = ResponsiveUtils.isMobile(context);
    final width = MediaQuery.of(context).size.width;

    // Breakpoints granulares para escritorio (Navbar / Spacer)
    final isCompactDesktop = width >= 800 && width < 1100;

    final horizontalPadding = ResponsiveUtils.horizontalPadding(context);
    
    // Providers de datos reales
    final layoutAsync = ref.watch(homeLayoutProvider);
    final heroBannerItemsAsync = ref.watch(heroBannerItemsProvider(currentCategory));
    
    if (!layoutAsync.isLoading && !_splashRemoved) {
      _splashRemoved = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WebUtils.removeSplashScreen();
      });
    }

    return Scaffold(
      backgroundColor: const Color(0xFF000000), // Senior Recomienda: Rich Black para evitar OLED Smearing
      body: Stack(
        children: [
          RefreshIndicator(
            color: const Color(0xFFE50914),
            onRefresh: () => ref.read(liveCatalogProvider.notifier).refresh(),
            // Solo la pestaña Live tiene algo que refrescar con el gesto.
            notificationPredicate: (_) => currentCategory == 'live',
            child: CustomScrollView(
            key: const ValueKey('home_scrollable'),
            controller: _scrollController,
            cacheExtent: 1000,
            slivers: [
              // Espaciador para que el contenido empiece debajo de la barra fija
    // Espaciador para que el contenido empiece debajo de la barra fija
              // Tablet (portrait y landscape) necesita spacer extra por el topbar completo (80px)
              // Mobile y tablet portrait usan topbar compacto (56px)
              SliverToBoxAdapter(
                child: SizedBox(height: _buildTopbarSpacerHeight(context, isMobile, MediaQuery.of(context).orientation, width)),
              ),
              // 1. Banner Principal con Datos Curados por Categoría
              heroBannerItemsAsync.when(
                data: (displayItems) => SliverToBoxAdapter(
                  child: HeroBanner(
                    key: ValueKey('hero_mob_$currentCategory'), // Senior Fix: Reset total al cambiar categoría
                    autofocus: true,
                    items: displayItems,
                    currentCategory: currentCategory,
                    onPlay: (item) => _openDetails(context, item, currentCategory),
                    onDetails: (item) => _openDetails(context, item, currentCategory),
                    onTrailer: (item) {
                      if (item.trailerKey == null || item.trailerKey!.isEmpty) return;
                      // El tráiler se reproduce con el iframe de YouTube: no se
                      // extrae el stream, así no dependemos de InnerTube.
                      final videoId =
                          YoutubeResolver.extractVideoId(item.trailerKey!);
                      if (videoId == null || videoId.isEmpty) {
                        debugPrint('[Home] Tráiler de YouTube inválido: ${item.trailerKey}');
                        return;
                      }
                      final trailerUrl = 'https://www.youtube.com/watch?v=$videoId';
                      final posterParam = '&posterUrl=${Uri.encodeComponent(item.posterUrl ?? '')}&bannerUrl=${Uri.encodeComponent(item.bannerUrl ?? '')}';
                      final uri = '/watch/${Uri.encodeComponent(item.title)}'
                          '?source=YouTube'
                          '&url=${Uri.encodeComponent(trailerUrl)}'
                          '&episode=Trailer'
                          '&serverName=YouTube'
                          '&title=${Uri.encodeComponent(item.title)}'
                          '&totalEpisodes=1'
                          '&category=${item.type.name}'
                          '$posterParam';
                      context.push(uri);
                    },
                  ),
                ),
                loading: () => const SliverToBoxAdapter(child: HeroBannerSkeleton()),
                error: (err, _) => SliverToBoxAdapter(
                  child: HeroBanner(
                    autofocus: true,
                    items: MockData.featuredItems,
                    currentCategory: currentCategory,
                    onPlay: (item) => _openDetails(context, item, currentCategory),
                    onDetails: (item) => _openDetails(context, item, currentCategory),
                  ),
                ),
              ),

              const SliverToBoxAdapter(child: SizedBox(height: 16)), // Senior: Reducido para inmediatez visual en tablets

              // Live: aviso cuando el catálogo llega vacío por red, bloqueo de
              // DNS del ISP o cambio de HTML en lacancha.
              if (currentCategory == 'live')
                const SliverToBoxAdapter(child: LiveCatalogNotice()),

              // 2. Contenido dinámico con Server-Driven UI Lite
              if (currentCategory == 'inicio') 
                layoutAsync.when(
                  data: (sections) {
                    // Senior Logic: Limitar a máximo 3 la cantidad de expandablePoster en Inicio para mantener la armonía
                    final allowedExpandableSectionIds = <String>{};
                    int expandableCount = 0;
                    for (final sec in sections) {
                      if (sec.data is EditorialRow) {
                        final row = sec.data as EditorialRow;
                        if (row.format == SectionPresentation.expandablePoster ||
                            row.format == SectionPresentation.posterLarge) {
                          if (expandableCount < 3) {
                            allowedExpandableSectionIds.add(sec.id);
                            expandableCount++;
                          }
                        }
                      }
                    }

                    return SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          final section = sections[index];
                          final isLast = index == sections.length - 1;
                          return RepaintBoundary(
                            key: ValueKey('section_${section.id}'), // Senior Fix: Diffing Engine para preservación de estado
                            child: KeyedSubtree(
                              key: isLast ? const ValueKey('target_item') : null,
                              child: _buildSection(
                                section, 
                                horizontalPadding,
                                allowedExpandableSectionIds: allowedExpandableSectionIds,
                              ),
                            ),
                          );
                        },
                        childCount: sections.length,
                      ),
                    );
                  },
                  loading: () => SliverToBoxAdapter(
                    child: Column(
                      children: [
                        const SizedBox(height: 12), // Senior Fix: Separador para el primer skeleton
                        ...List.generate(3, (index) => const RowSkeleton()),
                      ],
                    ),
                  ),
                  error: (err, _) => SliverToBoxAdapter(child: Center(child: Text('Error layout: $err'))),
                )
              else
                layoutAsync.when(
                  data: (sections) => SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) {
                        final section = sections[index];
                        final isLast = index == sections.length - 1;
                        return RepaintBoundary(
                          key: ValueKey('section_${section.id}'), // Senior Fix: Diffing Engine para preservación de estado
                          child: KeyedSubtree(
                            key: isLast ? const ValueKey('target_item') : null,
                            child: _buildSection(section, horizontalPadding),
                          ),
                        );
                      },
                      childCount: sections.length,
                    ),
                  ),
                  loading: () => SliverToBoxAdapter(
                    child: Column(
                      children: [
                        const SizedBox(height: 12),
                        ...List.generate(3, (index) => const RowSkeleton()),
                      ],
                    ),
                  ),
                  error: (err, _) => SliverToBoxAdapter(child: Center(child: Text('Error layout: $err'))),
                ),
              
              SliverToBoxAdapter(child: SizedBox(height: context.useMobileLayout ? 18 : 32)), // Senior: Espaciado final adaptativo (18/32)
            ],
          )),
          
          // La navegación flota sobre el contenido (Fija en la parte superior con ValueListenableBuilder para evitar re-renders de HomeScreen)
          ValueListenableBuilder<bool>(
            valueListenable: _showTopBarNotifier,
            builder: (context, showTopBar, child) {
              return AnimatedPositioned(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeInOut,
                top: showTopBar ? 0 : -100,
                left: 0,
                right: 0,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 200),
                  opacity: showTopBar ? 1.0 : 0.0,
                  child: child,
                ),
              );
            },
            child: _buildTopNavContent(context, ref, currentCategory, isMobile),
          ),
        ],
      ),
    );
  }

  Widget _buildTopNavContent(BuildContext context, WidgetRef ref, String currentCategory, bool isMobile) {
    final user = ref.watch(authProvider);
    final activeProfile = user?.profiles.firstWhere(
      (p) => p.id == user.activeProfileId,
      orElse: () => UserProfile(id: 'guest', name: 'Inés'),
    );
    final greetingName = activeProfile?.name ?? 'Inés';

    final horizontalPadding = ResponsiveUtils.horizontalPadding(context);
    final width = MediaQuery.of(context).size.width;
    
    // Breakpoints granulares para escritorio (Navbar / Spacer)
    final isCompactDesktop = width >= 800 && width < 1100;
    final navHeight = isCompactDesktop ? 70.0 : 80.0;
    final logoHeight = isCompactDesktop ? 28.0 : 32.0;

    final heroBannerItemsAsync = ref.watch(heroBannerItemsProvider(currentCategory));
    final activeHeroIndex = ref.watch(activeHeroIndexProvider(currentCategory));
    final String? topBannerUrl = heroBannerItemsAsync.when(
      data: (items) {
        if (items.isEmpty) return null;
        final index = activeHeroIndex % items.length;
        return items[index].bannerUrl ?? items[index].posterUrl;
      },
      loading: () => null,
      error: (_, __) => null,
    );
    if (!isMobile) {
      // Senior Optimization: Tablet topbar uses solid gradient instead of blur
      final isPortrait = MediaQuery.of(context).orientation == Orientation.portrait;
      // FIX SafeArea (tablet): incluir top inset del sistema en la altura para
      // evitar que el topbar quede aplastado en dispositivos reales con notch.
      return Container(
        height: (isPortrait ? 56.0 : navHeight) + MediaQuery.of(context).padding.top, // Compact en portrait, normal en landscape
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [
              Color(0xFF000000),
              Color(0x66000000),
              Color(0x00000000),
            ],
            stops: [0.0, 0.7, 1.0],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        margin: EdgeInsets.zero,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  if (!isPortrait) ...[
                    SvgPicture.asset(
                      'assets/icons/auris-logo-web-flat.svg',
                      height: logoHeight,
                      fit: BoxFit.contain,
                      colorFilter: const ColorFilter.mode(AurisPalette.brand, BlendMode.srcIn),
                    ),
                    SizedBox(width: isCompactDesktop ? 20 : 40),
                  ] else ...[
                    const SizedBox(width: 16),
                  ],
                  _PillNavBar(
                    currentCategory: currentCategory,
                    onCategoryChanged: (cat) => ref.read(homeCategoryProvider.notifier).state = cat,
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: AurisIcon(AurisIcons.cast, color: Colors.white, size: 22),
                        onPressed: () {
                          showModalBottomSheet(
                            context: context,
                            backgroundColor: Colors.transparent,
                            isScrollControlled: true,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                            ),
                            builder: (_) => CastPickerSheet(),
                          );
                        },
                      ),
                      const SizedBox(width: 12),
                      IconButton(
                        icon: AurisIcon(AurisIcons.library, color: Colors.white, size: 22),
                        onPressed: () => context.push('/settings/library'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }
    // Senior Optimization: Mobile topbar uses dark gradient layer that extends beyond the topbar container
    // La capa oscura se extende 24px más allá del contenedor visual del topbar
    return GestureDetector(
      onTap: _scrollToTop,
      child: Container(
        // FIX SafeArea: altura incluye el top inset del sistema (status bar/notch).
        // Antes: height fija 56 + padding top fijo (8) + SafeArea (top inset) → en
        // dispositivos reales con notch el Row quedaba aplastado (~16px). En emulador
        // sin safe area el top inset era 0 y se veía bien.
        height: 56.0 + MediaQuery.of(context).padding.top,
        margin: const EdgeInsets.only(bottom: 24.0), // Extiende la capa oscura hacia abajo
        padding: EdgeInsets.fromLTRB(horizontalPadding, 8, horizontalPadding, 8),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [
              Color(0xFF000000),
              Color(0x66000000),
              Color(0x00000000),
            ],
            stops: [0.0, 0.5, 1.0],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: SafeArea(
          top: true,
          bottom: false,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    greetingName,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const SizedBox(width: 12),
                  _CategoriesDropdownPill(
                    currentCategory: currentCategory,
                    onCategoryChanged: (cat) => ref.read(homeCategoryProvider.notifier).state = cat,
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: AurisIcon(AurisIcons.cast, color: Colors.white, size: 22),
                    onPressed: () {
                      showModalBottomSheet(
                        context: context,
                        backgroundColor: Colors.transparent,
                        isScrollControlled: true,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                        ),
                        builder: (_) => CastPickerSheet(),
                      );
                    },
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    padding: EdgeInsets.zero,
                  ),
                  const SizedBox(width: 12),
                  IconButton(
                    icon: AurisIcon(AurisIcons.library, color: Colors.white, size: 22),
                    onPressed: () => context.push('/settings/library'),
                    constraints: BoxConstraints(minWidth: 36, minHeight: 36),
                    padding: EdgeInsets.zero,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  double _buildTopbarSpacerHeight(BuildContext context, bool isMobile, Orientation orientation, double width) {
    if (isMobile) {
      // Mobile: topbar compacto = 56px
      return MediaQuery.of(context).padding.top + 56;
    }
    // Tablet:
    if (orientation == Orientation.portrait) {
      // Tablet portrait: topbar compacto (56px)
      return MediaQuery.of(context).padding.top + 56;
    }
    // Tablet landscape: topbar completo = 80px
    final bool isCompactDesktop = width >= 800 && width < 1100;
    final navHeight = isCompactDesktop ? 70.0 : 80.0;
    return MediaQuery.of(context).padding.top + navHeight;
  }

  Widget _buildUserAvatar(BuildContext context, bool isCompact) {
    return Consumer(
      builder: (context, ref, _) {
        final user = ref.watch(authProvider);
        final bool isLoggedIn = user != null;

        if (!isLoggedIn) {
          return _FocusIconButton(
            icon: Icons.person_outline_rounded,
            size: isCompact ? 20 : 22,
            onPressed: () => context.push('/settings'),
          );
        }

        return _FocusIconButton(
          onPressed: () => context.push('/settings'),
          child: Container(
            width: isCompact ? 28 : 32,
            height: isCompact ? 28 : 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white24, width: 1.5),
              image: user.photoUrl != null
                  ? DecorationImage(
                      image: user.photoUrl!.startsWith('assets/')
                          ? AssetImage(user.photoUrl!) as ImageProvider
                          : NetworkImage(user.photoUrl!),
                      fit: BoxFit.cover,
                    )
                  : null,
            ),
            child: user.photoUrl == null
                ? Icon(Icons.person, size: isCompact ? 16 : 18, color: Colors.white70)
                : null,
          ),
        );
      },
    );
  }
}

class _AuthButton extends StatefulWidget {
  final bool isCompactDesktop;
  const _AuthButton({required this.isCompactDesktop});

  @override
  State<_AuthButton> createState() => _AuthButtonState();
}

class _AuthButtonState extends State<_AuthButton> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    return Consumer(
      builder: (context, ref, _) {
        final user = ref.watch(authProvider);
        final bool isLoggedIn = user != null;

        if (isLoggedIn) return const SizedBox.shrink();

        return MouseRegion(
          onEnter: (_) => setState(() => _isHovered = true),
          onExit: (_) => setState(() => _isHovered = false),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              boxShadow: _isHovered ? [
                BoxShadow(
                  color: AurisPalette.brand.withValues(alpha: 0.5),
                  blurRadius: 15,
                  spreadRadius: 2,
                )
              ] : [],
            ),
            child: ElevatedButton(
              onPressed: () {
                context.push('/login');
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: AurisPalette.brand,
                foregroundColor: Colors.white,
                minimumSize: Size(0, widget.isCompactDesktop ? 36 : 42),
                padding: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                elevation: 0,
              ),
              child: Text(
                'Iniciar sesión', 
                style: TextStyle(
                  fontWeight: FontWeight.w800, 
                  fontSize: widget.isCompactDesktop ? 13 : 15,
                  letterSpacing: 0.5,
                )
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CategoryChip extends StatefulWidget {
  final String label;
  final bool isActive;
  final VoidCallback onTap;

  const _CategoryChip({
    required this.label,
    required this.isActive,
    required this.onTap,
  });

  @override
  State<_CategoryChip> createState() => _CategoryChipState();
}

class _CategoryChipState extends State<_CategoryChip> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final bool isSelected = widget.isActive;

    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: InkWell(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(12),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          clipBehavior: Clip.antiAlias, // Senior Fix: Cortar bordes internos para que sigan la curva
          decoration: BoxDecoration(
            color: isSelected 
                ? const Color(0xFF505459) 
                : (_isHovered ? Colors.white.withValues(alpha: 0.05) : Colors.transparent),
            borderRadius: BorderRadius.circular(12),
            boxShadow: isSelected ? [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.18),
                blurRadius: 12,
                offset: const Offset(0, 3),
              ),
            ] : null,
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (isSelected) ...[
                // Borde Superior (Brillo)
                Positioned(
                  top: 0, left: 0, right: 0,
                  child: Container(
                    height: 1,
                    color: Colors.white.withOpacity(0.08),
                  ),
                ),
                // Borde Inferior (Sombra)
                Positioned(
                  bottom: 0, left: 0, right: 0,
                  child: Container(
                    height: 1,
                    color: Colors.black.withOpacity(0.20),
                  ),
                ),
              ],
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  widget.label,
                  style: TextStyle(
                    color: const Color(0xFFF5F5F5),
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PillNavBar extends StatelessWidget {
  final String currentCategory;
  final ValueChanged<String> onCategoryChanged;
  final bool hideHome;

  const _PillNavBar({
    required this.currentCategory,
    required this.onCategoryChanged,
    this.hideHome = false,
  });

  double _calculateTextWidth(String text) {
    final TextPainter textPainter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      ),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout();
    return textPainter.size.width;
  }

  void _showCategoriesMenu(BuildContext context, GlobalKey key) {
    final RenderBox renderBox = key.currentContext?.findRenderObject() as RenderBox ?? context.findRenderObject() as RenderBox;
    final position = renderBox.localToGlobal(Offset.zero);
    
    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(position.dx, position.dy + 45, position.dx + 150, position.dy + 200),
      color: const Color(0xFF18181B),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      items: [
        PopupMenuItem(
          value: 'animes',
          child: Text('Animes', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'kdrama',
          child: Text('KDramas', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'live',
          child: Text('Live', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
      ],
    ).then((value) {
      if (value != null) {
        onCategoryChanged(value);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isMobile = ResponsiveUtils.isMobile(context);
    final bool isSubCategory = ['animes', 'kdrama', 'live'].contains(currentCategory);

    final categories = hideHome 
        ? [
            {'id': 'series', 'label': 'Series'},
            {'id': 'películas', 'label': 'Películas'},
            {'id': 'categorias', 'label': isSubCategory ? (currentCategory[0].toUpperCase() + currentCategory.substring(1)) : 'Categorías ⌄'},
          ]
        : [
            {'id': 'inicio', 'label': 'Inicio'},
            {'id': 'animes', 'label': 'Animes'},
            {'id': 'películas', 'label': 'Películas'},
            {'id': 'series', 'label': 'Series'},
            {'id': 'kdrama', 'label': 'KDramas'},
            {'id': 'live', 'label': 'Live'},
          ];

    final double hPadding = isMobile ? 24.0 : 36.0; 
    const double spacing = 8.0;
    
    final List<double> itemWidths = categories.map((c) => _calculateTextWidth(c['label']!) + hPadding).toList();
    final activeIndex = hideHome
        ? (currentCategory == 'series' ? 0 : (currentCategory == 'películas' ? 1 : (isSubCategory ? 2 : -1)))
        : categories.indexWhere((c) => c['id'] == currentCategory);
    
    final bool showPill = activeIndex != -1;

    double leftOffset = 0;
    if (showPill) {
      for (int i = 0; i < activeIndex; i++) {
        leftOffset += itemWidths[i] + spacing;
      }
    }

    final GlobalKey categoriesKey = GlobalKey();

    return SizedBox(
      height: 40,
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          if (showPill)
            AnimatedPositioned(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeInOutCubic,
              left: leftOffset,
              child: Container(
                width: itemWidths[activeIndex],
                height: 40,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.2),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
              ),
            ),
          
          Row(
            mainAxisSize: MainAxisSize.min,
            children: List.generate(categories.length, (index) {
              final cat = categories[index];
              final isSelected = index == activeIndex;
              final isCategoriesPill = hideHome && cat['id'] == 'categorias';
              
              return Padding(
                key: isCategoriesPill ? categoriesKey : null,
                padding: EdgeInsets.only(right: index == categories.length - 1 ? 0 : spacing),
                child: _PillNavItem(
                  label: cat['label']!,
                  isActive: isSelected,
                  width: itemWidths[index],
                  onTap: () {
                    if (isCategoriesPill) {
                      _showCategoriesMenu(context, categoriesKey);
                    } else {
                      onCategoryChanged(cat['id']!);
                    }
                  },
                ),
              );
            }),
          ),
        ],
      ),
    );
  }
}

class _PillNavItem extends StatefulWidget {
  final String label;
  final bool isActive;
  final double width;
  final VoidCallback onTap;

  const _PillNavItem({
    required this.label,
    required this.isActive,
    required this.width,
    required this.onTap,
  });

  @override
  State<_PillNavItem> createState() => _PillNavItemState();
}

class _PillNavItemState extends State<_PillNavItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: widget.width,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: widget.isActive 
                ? Colors.white 
                : ((!widget.isActive && _hovered) ? Colors.white.withOpacity(0.1) : Colors.transparent),
            border: widget.isActive 
                ? null 
                : Border.all(color: Colors.white.withOpacity(0.25), width: 1.0),
          ),
          child: AnimatedDefaultTextStyle(
            duration: const Duration(milliseconds: 250),
            style: TextStyle(
              color: widget.isActive ? Colors.black : Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
            child: Text(widget.label),
          ),
        ),
      ),
    );
  }
}

class _FocusIconButton extends StatefulWidget {
  final IconData? icon;
  final Widget? child;
  final VoidCallback onPressed;
  final double size;

  const _FocusIconButton({
    this.icon,
    this.child,
    required this.onPressed,
    this.size = 28,
  });

  @override
  State<_FocusIconButton> createState() => _FocusIconButtonState();
}

class _FocusIconButtonState extends State<_FocusIconButton> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bool isSelected = _focused || _hovered;

    return Focus(
      onFocusChange: (focused) => setState(() => _focused = focused),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: InkWell(
          onTap: widget.onPressed,
          customBorder: const CircleBorder(),
          overlayColor: WidgetStateProperty.all(Colors.transparent),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: isSelected ? Colors.white : Colors.transparent,
            ),
            child: widget.child ?? Icon(
              widget.icon, 
              color: isSelected ? Colors.black : Colors.white, 
              size: widget.size,
            ),
          ),
        ),
      ),
    );
  }
}

class _LanguageSelector extends StatefulWidget {
  final bool isCompact;
  const _LanguageSelector({required this.isCompact});

  @override
  State<_LanguageSelector> createState() => _LanguageSelectorState();
}

class _LanguageSelectorState extends State<_LanguageSelector> {
  final LayerLink _layerLink = LayerLink();
  OverlayEntry? _overlayEntry;

  void _showOverlay() {
    if (_overlayEntry != null) return;

    _overlayEntry = OverlayEntry(
      builder: (context) => Positioned(
        width: 280,
        child: CompositedTransformFollower(
          link: _layerLink,
          showWhenUnlinked: false,
          offset: const Offset(-120, 48), // Senior Fix: Centrado dinámico respecto al botón ES
          child: MouseRegion(
            onEnter: (_) => _showOverlay(),
            onExit: (_) => _hideOverlay(),
            child: Material(
              color: Colors.transparent,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.4),
                      blurRadius: 25,
                      spreadRadius: 2,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1A222B).withOpacity(0.55), // Senior: Blur más claro y transparente
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white.withOpacity(0.12)),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _LanguageItem(label: 'English', onTap: () => _selectLanguage('EN')),
                          _LanguageItem(label: 'Español', onTap: () => _selectLanguage('ES')),
                          _LanguageItem(label: 'Español Latinoamerica', onTap: () => _selectLanguage('LAT')),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Overlay.of(context).insert(_overlayEntry!);
  }

  void _hideOverlay() {
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  void _selectLanguage(String code) {
    _hideOverlay();
    // Aquí se implementaría el cambio de idioma real
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _layerLink,
      child: MouseRegion(
        onEnter: (_) {
          _showOverlay();
        },
        onExit: (_) {
          _hideOverlay();
        },
        child: _FocusTextButton(
          label: 'ES',
          icon: _overlayEntry != null ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
          onPressed: () {},
        ),
      ),
    );
  }
}

class _FocusTextButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final VoidCallback onPressed;

  const _FocusTextButton({required this.label, required this.icon, required this.onPressed});

  @override
  State<_FocusTextButton> createState() => _FocusTextButtonState();
}

class _FocusTextButtonState extends State<_FocusTextButton> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bool isSelected = _focused || _hovered;

    return Focus(
      onFocusChange: (focused) => setState(() => _focused = focused),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: InkWell(
          onTap: widget.onPressed,
          borderRadius: BorderRadius.circular(12),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            height: 42,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: isSelected ? Colors.white : Colors.transparent,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.label, 
                  style: TextStyle(
                    color: isSelected ? Colors.black : Colors.white, 
                    fontSize: 13, 
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  widget.icon, 
                  color: isSelected ? Colors.black : Colors.white, 
                  size: 16,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


class _LanguageItem extends StatefulWidget {
  final String label;
  final VoidCallback onTap;
  const _LanguageItem({required this.label, required this.onTap});

  @override
  State<_LanguageItem> createState() => _LanguageItemState();
}

class _LanguageItemState extends State<_LanguageItem> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: InkWell(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: _isHovered ? Colors.white.withOpacity(0.05) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              color: _isHovered ? Colors.white : Colors.white.withOpacity(0.7),
              fontSize: 14,
              fontWeight: _isHovered ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _ContinueWatchingSection extends ConsumerWidget {
  final double horizontalPadding;
  const _ContinueWatchingSection({required this.horizontalPadding});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final continueWatchingAsync = ref.watch(continueWatchingProvider);
    final uiCategory = ref.watch(homeCategoryProvider);

    return continueWatchingAsync.when(
      data: (items) {
        final filteredItems =
            items.where((h) => continueWatchingMatchesCategory(h, uiCategory)).toList();

        if (filteredItems.isEmpty) return const SizedBox.shrink();

        return RepaintBoundary(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8), // Senior Fix: Espacio extra para que no se pegue el texto de progreso
            child: WideContentRow(
              title: 'Continuar Viendo',
              items: filteredItems.map((h) => _mapHistoryToWide(ref, h)).toList(),
              onItemTap: (wideItem) => _onTap(context, wideItem.originalItem as PlaybackHistory),
            ),
          ),
        );
      },
      // Mientras carga (Hot Restart), mostramos el esqueleto para evitar saltos visuales
      loading: () => const RowSkeleton(isWide: true),
      error: (_, __) => const SizedBox.shrink(),
    );
  }

  WideContentItem _mapHistoryToWide(WidgetRef ref, PlaybackHistory h) {
    // Lógica centralizada en Core (library_providers): solo diseño aquí.
    final bool isMovieish = libraryIsMovieish(h);
    final String displayTitle = libraryDisplayTitle(h);
    // Subtítulo en 2 líneas: "T1:E7 . Título" + "Quedan X".
    final sub = continueCardSubtitle(h);

    final String? rawUrl = libraryCardImage(h);
    final String? logoUrl = h.logoUrl;

    return WideContentItem(
      id: h.contentId,
      title: displayTitle,
      imageUrl: ApiEndpoints.proxyImage(
        rawUrl,
        // Senior Optimization: 1280px para películas/movie_anime para nitidez en Wide Cards
        width: isMovieish ? 1280 : 800,
      ),
      logoUrl: logoUrl != null ? ApiEndpoints.proxyImage(logoUrl) : null,
      isBannerFallback: true,
      progress: h.progress,
      subtitle: sub.line1.isNotEmpty ? sub.line1 : null,
      subtitle2: sub.line2,
      favoriteItem: favoriteFromHistory(
          h, ref.read(authProvider)?.activeProfileId ?? 'guest_profile'),
                      onDelete: () {
                        // Ocultar de Continuar Viendo (conserva el Historial).
                        ref.read(playbackHistoryStateProvider.notifier).dismissFromContinue(h.contentId, h.season, h.episode);
                      },
      originalItem: h,
    );
  }

  void _onTap(BuildContext context, PlaybackHistory item) {
    final detailParams = item.toUnifiedDetailParams();
    // FIX continuar-viendo: pasar kind/year/type/metadataTitle + seed (extra).
    // Sin kind, el discovery elegía el servidor movies por defecto y la
    // categoría se remapeaba (anime→series) → detalle sin fuentes. Sin seed no
    // había preselección de la fuente que se estaba viendo.
    final uri = '/content/${Uri.encodeComponent(detailParams.title)}'
        '?source=${Uri.encodeComponent(detailParams.source)}'
        '&category=${Uri.encodeComponent(detailParams.category)}'
        '&url=${Uri.encodeComponent(detailParams.url ?? item.contentId)}'
        '${detailParams.season != null ? '&season=${detailParams.season}' : ''}'
        '${detailParams.sectionId != null ? '&sectionId=${Uri.encodeComponent(detailParams.sectionId!)}' : ''}'
        '&year=${detailParams.year ?? ''}'
        '${detailParams.kind != null && detailParams.kind!.isNotEmpty ? '&kind=${Uri.encodeComponent(detailParams.kind!)}' : ''}'
        '${detailParams.type != null && detailParams.type!.isNotEmpty ? '&type=${Uri.encodeComponent(detailParams.type!)}' : ''}'
        '${detailParams.metadataTitle != null && detailParams.metadataTitle!.isNotEmpty ? '&metadataTitle=${Uri.encodeComponent(detailParams.metadataTitle!)}' : ''}';
    // Seed centralizado en Core (null si no hay URL http real).
    final seed = historyToSeed(item);
    if (context.mounted) {
      context.push(uri, extra: seed);
    }
  }
}

class _CategoriesDropdownPill extends StatelessWidget {
  final String currentCategory;
  final ValueChanged<String> onCategoryChanged;

  const _CategoriesDropdownPill({
    required this.currentCategory,
    required this.onCategoryChanged,
  });

  void _showCategoriesMenu(BuildContext context, GlobalKey key) {
    final RenderBox renderBox = key.currentContext?.findRenderObject() as RenderBox ?? context.findRenderObject() as RenderBox;
    final position = renderBox.localToGlobal(Offset.zero);
    
    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(position.dx, position.dy + 45, position.dx + 150, position.dy + 250),
      color: const Color(0xFF18181B),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      items: [
        PopupMenuItem(
          value: 'inicio',
          child: Text('Inicio', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'series',
          child: Text('Series', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'películas',
          child: Text('Películas', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'animes',
          child: Text('Animes', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'kdrama',
          child: Text('KDramas', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
        PopupMenuItem(
          value: 'live',
          child: Text('Live', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        ),
      ],
    ).then((value) {
      if (value != null) {
        onCategoryChanged(value);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final GlobalKey key = GlobalKey();
    final label = switch (currentCategory) {
      'inicio' => 'Inicio',
      'series' => 'Series',
      'películas' => 'Películas',
      'animes' => 'Animes',
      'kdrama' => 'KDramas',
      'live' => 'Live',
      _ => currentCategory,
    };

    return GestureDetector(
      key: key,
      onTap: () => _showCategoriesMenu(context, key),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withOpacity(0.25), width: 1.0),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 4),
            AurisIcon(AurisIcons.chevronDown, color: Colors.white, size: 14),
          ],
        ),
      ),
    );
  }
}



