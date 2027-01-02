import 'package:skeletonizer/skeletonizer.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:collection/collection.dart';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:auris_core/auris_core.dart';
import '../../../core/desktop/desktop_bridge.dart';
import '../../home/presentation/home_screen.dart';
import 'package:auris_web_desktop/core/router/app_router.dart';
import 'package:auris_web_desktop/core/utils/responsive_utils.dart';
import 'package:auris_web_desktop/core/utils/url_utils.dart';
import 'package:auris_web_desktop/features/search/presentation/providers/search_provider.dart';
import 'package:auris_web_desktop/features/search/presentation/widgets/search_widgets.dart';
import 'package:auris_web_desktop/features/home/widgets/unified_section.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SearchScreen extends ConsumerStatefulWidget {
  final String initialQuery;
  final String initialCategory;

  const SearchScreen({
    super.key,
    this.initialQuery = '',
    this.initialCategory = 'all',
  });

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> with RouteAware {
  late final TextEditingController _searchController;
  final _focusNode = FocusNode();
  late String _selectedCategory;
  Timer? _debounce;
  late String _currentQuery;
  bool _isFocused = false;
  bool _isNavigating = false;
  bool _isTopRoute = true;

  @override
  void initState() {
    super.initState();
    _currentQuery = widget.initialQuery;
    _selectedCategory = widget.initialCategory;
    _searchController = TextEditingController(text: _currentQuery);
    if (_currentQuery.isNotEmpty) {
      _searchController.selection = TextSelection.fromPosition(
        TextPosition(offset: _currentQuery.length),
      );
    }
    
    _focusNode.addListener(_onFocusChange);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final modal = ModalRoute.of(context);
    if (modal is PageRoute) {
      routeObserver.subscribe(this, modal);
    }
  }

  @override
  void didPushNext() {
    if (mounted) {
      _isTopRoute = false;
      _debounce?.cancel();
      // Senior Fix: Decoplar el desenfoque del ciclo de build para evitar crash 'inactive'
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _focusNode.unfocus();
          if (mounted) setState(() => _isFocused = false);
        }
      });
    }
  }

  @override
  void didPopNext() {
    if (mounted) {
      setState(() => _isTopRoute = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _updateUrl();
        }
      });
    }
  }

  void _onFocusChange() {
    // Senior Guard: Solo actualizar si estamos visibles y estables
    if (!mounted || _isNavigating || !_isTopRoute) return;
    setState(() => _isFocused = _focusNode.hasFocus);
  }

  @override
  void didUpdateWidget(covariant SearchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialQuery != oldWidget.initialQuery && widget.initialQuery != _currentQuery) {
      _currentQuery = widget.initialQuery;
      _searchController.text = _currentQuery;
      if (_currentQuery.isNotEmpty) {
        _searchController.selection = TextSelection.fromPosition(
          TextPosition(offset: _currentQuery.length),
        );
      }
    }
    if (widget.initialCategory != oldWidget.initialCategory && widget.initialCategory != _selectedCategory) {
      _selectedCategory = widget.initialCategory;
    }
  }

  @override
  void dispose() {
    routeObserver.unsubscribe(this);
    _debounce?.cancel();
    _focusNode.removeListener(_onFocusChange);
    _searchController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  String get _dynamicPlaceholder {
    switch (_selectedCategory) {
      case 'peliculas': return 'Buscar películas...';
      case 'series': return 'Buscar series...';
      case 'anime': return 'Buscar anime...';
      default: return 'Buscar películas, series o anime...';
    }
  }

  void _updateUrl() {
    if (!mounted || _isNavigating || !_isTopRoute) return;

    final router = GoRouter.of(context);
    final currentUri = router.routeInformationProvider.value.uri;
    
    // Senior Fix: Verificamos que estemos en la ruta de catálogo antes de intentar reemplazar la URL
    if (currentUri.path != '/catalogo') return;

    final newUri = Uri(
      path: '/catalogo',
      queryParameters: {
        if (_currentQuery.isNotEmpty) 'q': _currentQuery,
        if (_selectedCategory != 'all') 'cat': _selectedCategory,
      },
    );
    
    // Senior Web Fix: Solo reemplazamos si los parámetros de búsqueda han cambiado realmente.
    // Esto evita ciclos de actualización infinitos y mantiene el historial del navegador limpio.
    if (currentUri.queryParameters['q'] != newUri.queryParameters['q'] || 
        currentUri.queryParameters['cat'] != newUri.queryParameters['cat']) {
      router.replace(newUri.toString());
    }
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    if (value.trim().isEmpty) {
      if (mounted) setState(() => _currentQuery = '');
      _updateUrl();
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 500), () {
      if (mounted && _isTopRoute) {
        setState(() => _currentQuery = value.trim());
        _updateUrl();
      }
    });
  }

  void _onSearchSubmitted(String value) {
    _debounce?.cancel();
    final query = value.trim();
    if (query.isNotEmpty) {
      if (mounted) setState(() => _currentQuery = query);
      ref.read(searchHistoryProvider.notifier).addQuery(query);
      _updateUrl();
    }
  }

  void _clearSearch() {
    _searchController.clear();
    if (mounted) setState(() => _currentQuery = '');
    _updateUrl();
  }

  void _performSearch(String query) {
    _searchController.text = query;
    if (query.isNotEmpty) {
      _searchController.selection = TextSelection.fromPosition(
        TextPosition(offset: query.length),
      );
    }
    _onSearchSubmitted(query);
  }

  void _onContentTap(SearchResult result) {
    _debounce?.cancel();
    // Bloqueamos el buscador antes de navegar para silenciar eventos residuales
    _isNavigating = true;
    _focusNode.unfocus();

    final displayTitle = result.scrapedTitle ?? result.metadataTitle ?? result.title;
    ref.read(searchHistoryProvider.notifier).addQuery(result.title);
    final openCategory = inferOpenCategory(result, _selectedCategory);
    
    final shareableUri = UrlUtils.buildShareableUri(
      title: displayTitle,
      source: result.source,
      url: result.url,
      category: openCategory,
      year: result.year,
      kind: result.kind,
      type: result.type ?? result.kind,
      from: '/catalogo',
    );

    // Senior Web Fix: Usamos context.push para mantener el estado del Shell y permitir un retorno limpio.
    context.push(shareableUri, extra: result).then((_) {
      if (mounted) {
        setState(() => _isNavigating = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final isDesktop = width >= 1200;
    final hPadding = isDesktop ? 24.0 : 16.0;

    final double desktopTopInset = DesktopBridge.isTauri ? 28.0 : 0.0;
    final double contentPadding = ResponsiveUtils.horizontalPadding(context);
    final double backBtnLeft = isDesktop ? (contentPadding - 36.0).clamp(8.0, 24.0) : hPadding;

    if (isDesktop) {
      return Scaffold(
        backgroundColor: const Color(0xFF0B0B0D),
        body: Column(
          children: [
            AurisDesktopNavBar(
              currentCategory: '',
              isSearchActive: true,
              onCategoryChanged: (cat) {
                const routes = {
                  'inicio': '/inicio',
                  'animes': '/animes',
                  'películas': '/peliculas',
                  'series': '/series',
                  'kdrama': '/kdramas',
                  'live': '/live',
                };
                context.go(routes[cat] ?? '/inicio');
              },
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(contentPadding, 8, contentPadding, 12),
              child: Row(
                children: [
                  Expanded(
                    child: RepaintBoundary(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        height: 52,
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A1A1A),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: _isFocused ? AurisPalette.brand : Colors.white.withValues(alpha: 0.08),
                            width: _isFocused ? 1.8 : 1.5,
                          ),
                          boxShadow: _isFocused
                              ? [
                                  BoxShadow(
                                    color: AurisPalette.brand.withValues(alpha: 0.12),
                                    blurRadius: 15,
                                    spreadRadius: 1,
                                  ),
                                ]
                              : [],
                        ),
                        child: TextField(
                          controller: _searchController,
                          focusNode: _focusNode,
                          autofocus: _currentQuery.isEmpty,
                          style: const TextStyle(color: Colors.white, fontSize: 15),
                          cursorColor: AurisPalette.brand,
                          decoration: InputDecoration(
                            hintText: _dynamicPlaceholder,
                            hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.35), fontSize: 15),
                            prefixIcon: Padding(
                              padding: const EdgeInsets.only(left: 14, right: 10),
                              child: AurisIcon(
                                AurisIcons.search,
                                color: _isFocused ? AurisPalette.brand : Colors.white38,
                                size: 18,
                              ),
                            ),
                            prefixIconConstraints: const BoxConstraints(minWidth: 42, minHeight: 20),
                            suffixIcon: _searchController.text.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.close_rounded, color: Colors.white54, size: 20),
                                    onPressed: _clearSearch,
                                  )
                                : null,
                            border: InputBorder.none,
                            contentPadding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                          onChanged: _onSearchChanged,
                          onSubmitted: _onSearchSubmitted,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Container(
                    height: 52,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1A1A1A),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: _selectedCategory,
                        dropdownColor: const Color(0xFF1A1A1A),
                        icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white38, size: 20),
                        borderRadius: BorderRadius.circular(12),
                        style: const TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w500),
                        items: const [
                          DropdownMenuItem(value: 'all', child: Text('Todo')),
                          DropdownMenuItem(value: 'peliculas', child: Text('Películas')),
                          DropdownMenuItem(value: 'series', child: Text('Series')),
                          DropdownMenuItem(value: 'anime', child: Text('Anime')),
                        ],
                        onChanged: (val) {
                          if (val != null) {
                            setState(() => _selectedCategory = val);
                            _updateUrl();
                          }
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: GestureDetector(
                onTap: () => FocusScope.of(context).unfocus(),
                child: _currentQuery.isEmpty
                    ? _buildPreSearchState()
                    : _SearchResultsGrid(
                        query: _currentQuery,
                        category: _selectedCategory,
                        onContentTap: _onContentTap,
                      ),
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: const Color(0xFF0B0B0D),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0B0B0D),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        toolbarHeight: 80 + desktopTopInset,
        automaticallyImplyLeading: false,
        titleSpacing: 0,
        title: Padding(
          padding: EdgeInsets.only(
            left: backBtnLeft,
            right: hPadding,
            top: desktopTopInset,
          ),
          child: Row(
            children: [
              SizedBox(
                width: 32,
                height: 32,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white70, size: 20),
                  onPressed: () {
                    if (context.canPop()) {
                      context.pop();
                    } else {
                      context.go('/inicio');
                    }
                  },
                ),
              ),
              SizedBox(width: isDesktop ? 4 : 12),
              Expanded(
                child: RepaintBoundary(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    height: 52,
                    decoration: BoxDecoration(
                      color: const Color(0xFF1A1A1A),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _isFocused ? AurisPalette.brand : Colors.white.withValues(alpha: 0.08),
                        width: _isFocused ? 1.8 : 1.5,
                      ),
                      boxShadow: _isFocused ? [
                        BoxShadow(
                          color: AurisPalette.brand.withValues(alpha: 0.12),
                          blurRadius: 15,
                          spreadRadius: 2,
                        )
                      ] : [],
                    ),
                    child: TextField(
                      controller: _searchController,
                      focusNode: _focusNode,
                      textAlign: TextAlign.left,
                      textAlignVertical: TextAlignVertical.center,
                      style: const TextStyle(fontSize: 15, color: Colors.white),
                      textCapitalization: TextCapitalization.sentences,
                      inputFormatters: [CapitalizeFirstLetterFormatter()],
                      decoration: InputDecoration(
                        hintText: _dynamicPlaceholder,
                        hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.2), fontSize: 14),
                        prefixIcon: SizedBox(
                          width: 44,
                          height: 52,
                          child: Center(
                            child: AurisIcon(
                              AurisIcons.search, 
                              color: _isFocused ? AurisPalette.brand : Colors.white24, 
                              size: 16,
                            ),
                          ),
                        ),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        isDense: true,
                        contentPadding: EdgeInsets.zero,
                        suffixIcon: _searchController.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.close_rounded, color: Colors.white38, size: 18),
                                onPressed: _clearSearch,
                              )
                            : null,
                      ),
                      onChanged: _onSearchChanged,
                      onSubmitted: _onSearchSubmitted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Container(
                height: 52,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A1A1A),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _selectedCategory,
                    dropdownColor: const Color(0xFF1A1A1A),
                    icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white38, size: 20),
                    borderRadius: BorderRadius.circular(12),
                    style: const TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w500),
                    items: const [
                      DropdownMenuItem(value: 'all', child: Text('Todo')),
                      DropdownMenuItem(value: 'peliculas', child: Text('Películas')),
                      DropdownMenuItem(value: 'series', child: Text('Series')),
                      DropdownMenuItem(value: 'anime', child: Text('Anime')),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        if (mounted) setState(() => _selectedCategory = v);
                        _updateUrl();
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: _currentQuery.isEmpty 
            ? _buildPreSearchState() 
            : _SearchResultsGrid(
                query: _currentQuery,
                category: _selectedCategory,
                onContentTap: _onContentTap,
              ),
      ),
    );
  }

  Widget _buildPreSearchState() {
    final isDesktop = MediaQuery.sizeOf(context).width >= 1200;

    if (isDesktop) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRect(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 40, right: 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _ContinueWatchingSection(),
                    RepaintBoundary(child: SearchGenresGrid(onGenreTap: _performSearch)),
                  ],
                ),
              ),
            ),
          ),
          Container(width: 1, color: Colors.white.withValues(alpha: 0.05), margin: const EdgeInsets.symmetric(vertical: 24)),
          SizedBox(
            width: 340,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 12),
              child: SearchHistorySection(onQueryTap: _performSearch),
            ),
          ),
        ],
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const _ContinueWatchingSection(),
          RepaintBoundary(child: SearchHistorySection(onQueryTap: _performSearch)),
          RepaintBoundary(child: SearchGenresGrid(onGenreTap: _performSearch)),
        ],
      ),
    );
  }
}

class _ContinueWatchingSection extends ConsumerWidget {
  const _ContinueWatchingSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final continueWatchingAsync = ref.watch(continueWatchingProvider);

    return continueWatchingAsync.when(
      data: (items) {
        if (items.isEmpty) return const SizedBox.shrink();

        return Padding(
          padding: const EdgeInsets.only(bottom: 24, top: 12),
          child: UnifiedSection(
            presentation: SectionPresentation.wide,
            title: 'Continuar Viendo',
            items: items.map((h) => _mapHistoryToMediaItem(h)).toList(),
            onItemTap: (item) => _onTap(context, item.playbackHistory!),
            onItemDelete: (item) {
              final h = item.playbackHistory;
              if (h != null) {
                // Ocultar de Continuar Viendo (conserva el Historial).
                ref.read(playbackHistoryStateProvider.notifier).dismissFromContinue(h.contentId, h.season, h.episode);
              }
            },
          ),
        );
      },
      loading: () => const Padding(
        padding: EdgeInsets.only(bottom: 24, top: 12),
        child: RowSkeleton(isWide: true),
      ),
      error: (_, __) => const SizedBox.shrink(),
    );
  }

  MediaItem _mapHistoryToMediaItem(PlaybackHistory h) {
    String displayTitle = h.title ?? 'Contenido';
    final bool isMovie = h.category?.toLowerCase().contains('movie') ?? false;
    if (!isMovie && h.episode != null && h.episode!.isNotEmpty) {
      displayTitle = 'Ep ${h.episode} • $displayTitle';
    }

    String remainingText = '';
    final remainingMs = h.durationInMilliseconds - h.positionInMilliseconds;
    if (remainingMs > 0) {
      final minutes = (remainingMs / 60000).ceil();
      remainingText = 'Quedan $minutes min';
    }

    return MediaItem(
      id: h.contentId,
      title: displayTitle,
      posterUrl: h.posterUrl ?? '',
      bannerUrl: h.bannerUrl,
      type: isMovie ? MediaType.movie : MediaType.anime,
      subtitle: remainingText,
      playbackHistory: h,
    );
  }

  void _onTap(BuildContext context, PlaybackHistory item) {
    final detailParams = item.toUnifiedDetailParams();
    final uri = UrlUtils.buildShareableUri(
      title: detailParams.title,
      source: detailParams.source,
      url: detailParams.url ?? item.contentId,
      category: detailParams.category,
      kind: detailParams.kind,
      type: detailParams.type,
      sectionId: detailParams.sectionId,
      from: '/search',
    );
    if (context.mounted) {
      context.push(uri);
    }
  }
}

class _SearchResultsGrid extends ConsumerWidget {
  final String query;
  final String category;
  final Function(SearchResult) onContentTap;

  const _SearchResultsGrid({
    required this.query,
    required this.category,
    required this.onContentTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifierProvider = searchResultsProvider(
      SearchParams(category: category, query: query),
    );
    final resultsAsync = ref.watch(notifierProvider);

    return resultsAsync.when(
      data: (response) {
        final results = deduplicateSearchResults(response.results);
        if (results.isEmpty) return _buildNoResultsPlaceholder(context, query, onContentTap);

        final isMobile = ResponsiveUtils.isMobile(context);
        final gridMetrics = webPosterGridMetrics(context);

        final double cellWidth = webPosterGridCellWidth(context);
        final double posterHeight = (cellWidth * 1.5).roundToDouble();
        const double posterFocusZoom = 1.10;
        final double posterZoneHeight = posterHeight * posterFocusZoom + 12.0;
        final double titleGap = isMobile ? ResponsiveUtils.sp(context, 8) : 8.0;
        final double titleHeight = isMobile ? ResponsiveUtils.sp(context, 22) : 28.0;
        final double tileExtent = posterZoneHeight + titleGap + titleHeight + 4.0;

        final notifier = ref.read(notifierProvider.notifier);

        return RepaintBoundary(
          child: GridView.builder(
            key: const ValueKey('results_grid'),
            padding: EdgeInsets.fromLTRB(gridMetrics.padding, 8, gridMetrics.padding, 40),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: gridMetrics.columns,
              mainAxisExtent: tileExtent,
              crossAxisSpacing: gridMetrics.spacing,
              mainAxisSpacing: isMobile ? 12 : 16,
            ),
            // "Ver más": footer con spinner o disparo de la siguiente página.
            itemCount: results.length + (response.hasMore ? 1 : 0),
            itemBuilder: (context, index) {
              if (index >= results.length) {
                // Disparo automático al montar el footer (patrón ver más).
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  notifier.loadNextPage();
                });
                return const Center(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: AurisPalette.brand,
                      ),
                    ),
                  ),
                );
              }

              final result = results[index];
              final meta = result.resolveMetadata(category);

              final cardTitle = cleanTitleForDisplay(result.scrapedTitle ?? result.metadataTitle ?? result.title);

              final card = Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: posterZoneHeight,
                    child: Center(
                      child: FocusablePosterCard(
                        key: ValueKey('search_${result.url}_${result.source}'),
                        title: cardTitle,
                        posterUrl: ApiEndpoints.proxyImage(result.thumbnail),
                        badge: meta.label,
                        badgeColor: meta.labelColor,
                        badgeOverlay: result.season != null && result.season! > 1
                            ? SeasonBadge(season: result.season!)
                            : null,
                        subtitle: meta.status,
                        subtitleColor: meta.statusColor,
                        showInfo: false,
                        progress: result.progress, // Senior Fix: Usamos el progreso inyectado
                        onTap: () => onContentTap(result),
                      ),
                    ),
                  ),
                  SizedBox(height: titleGap),
                  SizedBox(
                    height: titleHeight,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: MarqueeText(
                        text: cardTitle,
                        animate: isMobile,
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.95),
                          fontSize: ResponsiveUtils.posterTitleFontSize(context),
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ),
                ],
              );

              // Senior Premium Fix: Animación escalonada persistente para evitar bloques negros al hacer scroll
              if (index < 32) {
                return _StaggeredResultItem(
                  itemId: '${result.url}_${result.source}',
                  sessionKey: '$query|$category',
                  delay: Duration(milliseconds: index * 35), // Escalonamiento de 35ms
                  child: card,
                );
              }

              return card;
            },
          ),
        );
      },
      loading: () {
        final double hPadding = ResponsiveUtils.horizontalPadding(context);
        final b = context.breakpoint;
        final int crossAxisCount = switch (b) {
          Breakpoint.base => 3,
          Breakpoint.sm => 4,
          Breakpoint.md => 5,
          Breakpoint.lg => 6,
          Breakpoint.xl => 7,
          Breakpoint.xxl => 8,
        };
        return Skeletonizer(
        enabled: true,
        effect: ShimmerEffect(
          baseColor: Colors.white.withOpacity(0.05),
          highlightColor: Colors.white.withOpacity(0.15),
          duration: const Duration(milliseconds: 1200),
        ),
        child: GridView.builder(
          padding: EdgeInsets.symmetric(horizontal: hPadding, vertical: 16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            childAspectRatio: 0.7,
            mainAxisSpacing: 16,
            crossAxisSpacing: 16,
          ),
          itemCount: crossAxisCount * 3,
          itemBuilder: (context, index) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Container(height: 14, width: 100, decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(4))),
              const SizedBox(height: 4),
              Container(height: 10, width: 60, decoration: BoxDecoration(color: Colors.white10, borderRadius: BorderRadius.circular(4))),
            ],
          ),
        ),
      
        );
      },
      error: (err, _) => Center(child: Text('Error: $err', style: const TextStyle(color: Colors.white54))),
    );
  }

  Widget _buildNoResultsPlaceholder(BuildContext context, String query, Function(SearchResult) onContentTap) {
    return SingleChildScrollView(
      key: const ValueKey('no_results_scroll'),
      padding: const EdgeInsets.only(top: 60, bottom: 40),
      child: Column(
        children: [
          const Icon(Icons.search_off_rounded, size: 80, color: Colors.white10),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(
              'No hemos encontrado resultados para "$query"',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 18, fontWeight: FontWeight.bold, letterSpacing: -0.5),
            ),
          ),
          const SizedBox(height: 12),
          const Text('Prueba con otros términos o explora lo más visto hoy', style: TextStyle(color: Colors.white30, fontSize: 14)),
          const SizedBox(height: 60),
          SearchDiscoveryFeed(
            category: category,
            onContentTap: onContentTap,
          ),
          const SizedBox(height: 40),
          SearchGenresGrid(onGenreTap: (q) {
          }),
        ],
      ),
    );
  }
}

class _StaggeredResultItem extends StatefulWidget {
  final Widget child;
  final Duration delay;
  final String itemId;
  final String sessionKey;

  const _StaggeredResultItem({
    required this.child,
    required this.delay,
    required this.itemId,
    required this.sessionKey,
  });

  @override
  State<_StaggeredResultItem> createState() => _StaggeredResultItemState();
}

class _StaggeredResultItemState extends State<_StaggeredResultItem> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  late final Animation<Offset> _slideAnimation;
  Timer? _timer;

  // Senior State Tracking: Mantenemos un registro global de qué ítems ya se animaron en esta sesión.
  static final Set<String> _animatedIds = {};
  static String _activeSession = '';

  @override
  void initState() {
    super.initState();

    // Resetear historial si la sesión (búsqueda/categoría) cambió
    if (_activeSession != widget.sessionKey) {
      _animatedIds.clear();
      _activeSession = widget.sessionKey;
    }

    final bool alreadyAnimated = _animatedIds.contains(widget.itemId);

    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
      // Si ya se animó, empezamos al final (valor 1.0) para aparición instantánea
      value: alreadyAnimated ? 1.0 : 0.0,
    );

    _fadeAnimation = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 0.6, curve: Curves.easeOut),
    );

    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.06), 
      end: Offset.zero,
    ).animate(CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 1.0, curve: Curves.easeOutCubic),
    ));

    if (!alreadyAnimated) {
      _animatedIds.add(widget.itemId);
      _timer = Timer(widget.delay, () {
        if (mounted) {
          _controller.forward();
        }
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fadeAnimation,
      child: SlideTransition(
        position: _slideAnimation,
        child: widget.child,
      ),
    );
  }
}


class _SearchDesktopHeader extends StatelessWidget {
  final double topInset;

  const _SearchDesktopHeader({required this.topInset});

  @override
  Widget build(BuildContext context) {
    final isCompactDesktop = context.breakpoint < Breakpoint.xl;
    final isUltraCompact = context.breakpoint <= Breakpoint.lg;
    final hPadding = ResponsiveUtils.horizontalPadding(context);
    final logoHeight = isUltraCompact ? 24.0 : (isCompactDesktop ? 28.0 : 32.0);
    final navHeight = isCompactDesktop ? 70.0 : 80.0;
    const items = [
      ('Inicio', '/inicio'),
      ('Animes', '/animes'),
      ('Películas', '/peliculas'),
      ('Series', '/series'),
      ('KDramas', '/kdramas'),
      ('Live', '/live'),
    ];

    return Container(
      height: navHeight + topInset,
      padding: EdgeInsets.only(left: hPadding, right: hPadding, top: topInset),
      child: Row(
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => context.go('/inicio'),
              child: SvgPicture.asset(
                'assets/icons/auris-logo-web-flat.svg',
                height: logoHeight,
                colorFilter: const ColorFilter.mode(AurisPalette.brand, BlendMode.srcIn),
              ),
            ),
          ),
          SizedBox(width: isUltraCompact ? 8 : (isCompactDesktop ? 20 : 40)),
          for (final item in items)
            Padding(
              padding: EdgeInsets.only(right: isUltraCompact ? 2 : (isCompactDesktop ? 6 : 8)),
              child: TextButton(
                onPressed: () => context.go(item.$2),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  padding: EdgeInsets.symmetric(
                    horizontal: isUltraCompact ? 7 : (isCompactDesktop ? 11 : 18),
                    vertical: 10,
                  ),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                ),
                child: Text(
                  item.$1,
                  style: TextStyle(
                    fontSize: isUltraCompact ? 13 : (isCompactDesktop ? 14 : 15),
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          const Spacer(),
          if (!isUltraCompact) ...[
            IconButton(
              icon: AurisIcon(AurisIcons.grid, color: Colors.white70, size: isCompactDesktop ? 13 : 14),
              onPressed: () => context.push('/calendario'),
            ),
            const SizedBox(width: 8),
          ],
          IconButton(
            icon: const Icon(Icons.person_outline_rounded, color: Colors.white70, size: 22),
            onPressed: () => context.push('/biblioteca'),
          ),
        ],
      ),
    );
  }
}
