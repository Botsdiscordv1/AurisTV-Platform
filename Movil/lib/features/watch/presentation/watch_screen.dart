import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:auris_core/auris_core.dart';
import '../../../core/utils/pip_service.dart';
import '../../cast/presentation/widgets/cast_picker_sheet.dart';
import 'widgets/mobile_embedded_player.dart';

String _formatEpTitle(int epNumber, String? rawTitle) {
  final String titleStr = (rawTitle != null && rawTitle.trim().isNotEmpty)
      ? rawTitle.trim()
      : 'Episodio $epNumber';

  if (epNumber <= 0) return titleStr;

  final String lower = titleStr.toLowerCase();
  final String numStr = epNumber.toString();
  final String paddedNumStr = epNumber < 10 ? '0$epNumber' : numStr;

  final bool startsWithNumber = titleStr.startsWith(numStr) ||
      titleStr.startsWith(paddedNumStr) ||
      lower.startsWith('e$numStr') ||
      lower.startsWith('e$paddedNumStr') ||
      lower.startsWith('e.$numStr') ||
      lower.startsWith('e.$paddedNumStr') ||
      lower.startsWith('ep $numStr') ||
      lower.startsWith('ep. $numStr') ||
      lower.startsWith('ep.$numStr') ||
      lower.startsWith('ep0') ||
      lower.startsWith('ep $paddedNumStr') ||
      lower.startsWith('episodio') ||
      lower.startsWith('capitulo') ||
      lower.startsWith('cap ') ||
      lower.startsWith('cap. ') ||
      RegExp('^(e|ep|cap|episodio)?\\.?\\s*0*$epNumber[^0-9]', caseSensitive: false).hasMatch(titleStr);

  if (startsWithNumber) {
    return titleStr;
  }

  return 'E$epNumber - $titleStr';
}

/// Pantalla WatchScreen (Previa al Player Fullscreen - Crunchyroll Style).
///
/// Muestra:
/// - Reproductor embebido funcional en contenedor 16:9 con mini controles y botón de Pantalla Completa.
/// - Metadatos completos del episodio (Título, Badges, Favoritos).
/// - Barra de Reacciones (Me gusta, No me gusta, Compartir).
/// - Sinopsis expandible con "VER MÁS" (solo cuando supera 4 líneas).
/// - Tarjetas de Navegación "SIGUIENTE EPISODIO" y "EPISODIO ANTERIOR".
class WatchScreen extends ConsumerStatefulWidget {
  const WatchScreen({
    super.key,
    required this.contentId,
    required this.sourceUrl,
    required this.source,
    this.episode,
    this.season,
    this.serverName,
    this.category,
    this.title,
    this.metadataTitle,
    this.episodeTitle,
    this.posterUrl,
    this.bannerUrl,
    this.logoUrl,
    this.year,
    this.certification,
    this.startPosition,
    this.synopsis,
    this.video720,
    this.video1080,
    this.isLive = false,
    this.initialHeaders,
    this.liveVariants = const <QualityOption>[],
    this.liveCanSeek = false,
  });

  final String contentId;
  final String sourceUrl;
  final String source;
  final String? episode;
  final int? season;
  final String? serverName;
  final String? category;
  final String? title;
  final String? metadataTitle;
  final String? episodeTitle;
  final String? posterUrl;
  final String? bannerUrl;
  final String? logoUrl;
  final int? year;
  final String? certification;
  final int? startPosition;
  final String? synopsis;
  final String? video720;
  final String? video1080;

  /// Directo (canales M3U): no escribe historial ni propone reanudar.
  final bool isLive;

  /// Cabeceras exigidas por el CDN del stream directo (p. ej. `Referer`).
  final Map<String, String>? initialHeaders;

  /// Variantes del manifiesto maestro de un evento Live (menú de calidad).
  final List<QualityOption> liveVariants;

  /// El directo guarda segmentos detrás del borde en vivo (DVR).
  final bool liveCanSeek;

  @override
  ConsumerState<WatchScreen> createState() => _WatchScreenState();
}

class _WatchScreenState extends ConsumerState<WatchScreen> {
  /// PiP sustituye todo el árbol por `PipVideoContainer`: al volver, el watch
  /// se remonta. Esta bandera devuelve el fullscreen en sitio que había antes
  /// de minimizar en vez de caer a la ficha.
  static bool _restoreFullscreenAfterPip = false;

  bool _isLiked = false;
  bool _isDisliked = false;
  int _likeCount = 20412;
  int _dislikeCount = 142;

  bool _isMinimizing = false;
  int _visibleEpisodesLimit = 0;

  bool _isFullscreen = false;

  @override
  void initState() {
    super.initState();
    // Vuelta de PiP: se reabre directamente en el fullscreen en sitio.
    if (_restoreFullscreenAfterPip) {
      _restoreFullscreenAfterPip = false;
      _isFullscreen = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      });
    }
  }

  /// Pantalla completa EN SITIO: el mismo `MobileEmbeddedPlayer` (y su motor)
  /// se expande dentro de `AdaptiveWatchLayout`; no se navega a `/player`, así
  /// que no hay segundo reproductor ni recarga del stream.
  Future<void> _toggleFullscreen() async {
    final bool entering = !_isFullscreen;
    setState(() => _isFullscreen = entering);

    if (entering) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      // Fuera del fullscreen el watch vuelve a seguir al sensor (móvil
      // vertical -> portrait, tablet horizontal -> landscape).
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
  }

  @override
  void dispose() {
    final bool inPip = PipService.isPipMode.value;
    if (_isFullscreen) {
      if (inPip) {
        // PiP desmonta la pantalla: al volver se restaura el fullscreen en
        // sitio y la orientación la devuelve `PipService.onPipChanged`.
        _restoreFullscreenAfterPip = true;
      } else {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
    }

    // Si el usuario eligió minimizar explícitamente, pasar a miniplayer.
    // De lo contrario (Back normal), detener y cerrar el reproductor completamente.
    try {
      final active = ref.read(activePlayerProvider);
      if (_isMinimizing || inPip) {
        if (active.player?.state.playing == true) {
          ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.mini);
        }
      } else {
        if (!inPip) {
          ref.read(activePlayerProvider.notifier).stop();
        }
      }
    } catch (_) {}

    super.dispose();
  }

  /// Minimiza el reproductor hacia el MiniPlayer global voluntariamente y vuelve atrás.
  void _minimizeToMiniPlayer() {
    _isMinimizing = true;
    try {
      ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.mini);
    } catch (_) {}
    if (mounted) {
      context.pop();
    }
  }

  void _switchEpisode(EpisodeInfo ep) {
    final String targetUrl = ep.url.isNotEmpty
        ? ep.url
        : buildEpisodeUrl(widget.sourceUrl, widget.source, ep.number);

    final queryParams = <String, String>{
      'url': targetUrl,
      'source': widget.source,
      'episode': ep.number.toString(),
      if (widget.season != null) 'season': widget.season.toString(),
      if (widget.serverName != null) 'serverName': widget.serverName!,
      if (widget.category != null) 'category': widget.category!,
      if (widget.title != null) 'title': widget.title!,
      if (widget.metadataTitle != null) 'metadataTitle': widget.metadataTitle!,
      if (ep.title != null && ep.title!.isNotEmpty) 'episodeTitle': ep.title!,
      if (ep.thumbnail != null) 'posterUrl': ep.thumbnail!,
      if (widget.bannerUrl != null) 'bannerUrl': widget.bannerUrl!,
      if (widget.logoUrl != null) 'logoUrl': widget.logoUrl!,
      if (widget.certification != null) 'certification': widget.certification!,
      if (widget.year != null) 'year': widget.year.toString(),
    };

    final uri = Uri(
      path: '/watch/${widget.contentId}',
      queryParameters: queryParams,
    );

    context.pushReplacement(uri.toString());
  }

  /// Cambio de servidor desde la hoja del embed: se reconstruye la ficha con
  /// el nuevo origen conservando episodio, temporada y metadatos.
  void _switchServer(SearchResult server) {
    if (server.url.isEmpty) return;
    final queryParams = <String, String>{
      'url': server.url,
      'source': server.source,
      'episode': widget.episode ?? '1',
      if (widget.season != null) 'season': widget.season.toString(),
      'serverName': simplifySourceName(server.source),
      if (widget.category != null) 'category': widget.category!,
      if (widget.title != null) 'title': widget.title!,
      if (widget.metadataTitle != null) 'metadataTitle': widget.metadataTitle!,
      if (widget.episodeTitle != null) 'episodeTitle': widget.episodeTitle!,
      if (widget.posterUrl != null) 'posterUrl': widget.posterUrl!,
      if (widget.bannerUrl != null) 'bannerUrl': widget.bannerUrl!,
      if (widget.logoUrl != null) 'logoUrl': widget.logoUrl!,
      if (widget.certification != null) 'certification': widget.certification!,
      if (widget.year != null) 'year': widget.year.toString(),
    };
    context.pushReplacement(
      Uri(path: '/watch/${widget.contentId}', queryParameters: queryParams)
          .toString(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String seriesTitle = widget.title ?? widget.metadataTitle ?? 'AurisTV Content';
    final int currentEpNum = int.tryParse(widget.episode ?? '1') ?? 1;
    final String epNumStr = widget.episode != null ? 'E${widget.episode}' : 'E$currentEpNum';

    final bool isMovie = isMovieLike(widget.category, seriesTitle);
    final bool isTheme = widget.source == 'Themes' || widget.source == 'YouTube';

    final cachedEpisodesData = (isMovie || isTheme)
        ? null
        : ProgressiveContentNotifier.lookupCachedEpisodesResponse(
            title: widget.title ?? widget.contentId,
            metadataTitle: widget.metadataTitle,
            season: widget.season ?? 1,
          );

    // Consultar lista de episodios de la serie desde el provider de datos reales (solo para series)
    final EpisodesResponse? episodesData = (isMovie || isTheme)
        ? null
        : (cachedEpisodesData ??
            ref.watch(episodesProvider(EpisodesParams(
              url: widget.sourceUrl,
              source: widget.source,
              category: widget.category,
              title: seriesTitle,
              season: widget.season,
            ))).valueOrNull);

    final List<EpisodeInfo> epList = (isMovie || isTheme) ? const [] : (episodesData?.episodes ?? []);
    final EpisodeInfo? currentEp = (isMovie || isTheme) ? null : epList.firstWhereOrNull((ep) => ep.number == currentEpNum);

    // Metadata Real del Episodio/Película Activo
    final String realEpTitle = (isMovie || isTheme)
        ? (widget.episodeTitle ?? (isTheme ? (widget.episode ?? 'Tema Musical') : seriesTitle))
        : ((currentEp?.title != null && currentEp!.title!.isNotEmpty)
            ? currentEp.title!
            : (widget.episodeTitle ?? 'Episodio $currentEpNum'));

    final String realSynopsis = (isMovie || isTheme)
        ? (widget.synopsis ?? (isTheme ? 'Tema musical de $seriesTitle: $realEpTitle' : 'Disfruta de $seriesTitle con la mejor calidad en AurisTV.'))
        : ((currentEp?.description != null && currentEp!.description!.isNotEmpty)
            ? currentEp.description!
            : 'Sigue las aventuras de $seriesTitle en este episodio $realEpTitle con la mejor calidad en AurisTV.');

    final String rawDate = (currentEp?.airDate != null && currentEp!.airDate!.isNotEmpty)
        ? currentEp.airDate!
        : (episodesData?.seasonAirDate ?? episodesData?.releaseDate ?? (widget.year != null ? widget.year.toString() : ''));

    final String realReleaseDate = formatDisplayDate(rawDate);

    final String realBadges = isTheme
        ? (widget.episode ?? 'OP/ED')
        : ((currentEp?.quality != null && currentEp!.quality!.isNotEmpty)
            ? currentEp.quality!
            : 'Sub | Dob');

    final String realCertification = (widget.certification != null &&
            widget.certification!.isNotEmpty &&
            widget.certification != 'NR')
        ? widget.certification!.toUpperCase()
        : '16+';

    final bool isBookmarked = ref.watch(favoritesProvider).any((f) => f.id == widget.contentId || f.title == seriesTitle);

    // Calcular episodio siguiente con metadatos reales (solo para series)
    EpisodeInfo? nextEp;

    if (!isMovie) {
      for (final ep in epList) {
        if (ep.number == currentEpNum + 1) nextEp = ep;
      }
    }

    final Widget playerWidget = MobileEmbeddedPlayer(
      contentId: widget.contentId,
      sourceUrl: widget.sourceUrl,
      source: widget.source,
      episode: widget.episode,
      season: widget.season,
      serverName: widget.serverName,
      category: widget.category,
      title: widget.title,
      metadataTitle: widget.metadataTitle,
      episodeTitle: realEpTitle,
      posterUrl: widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      logoUrl: widget.logoUrl,
      year: widget.year,
      certification: widget.certification,
      startPosition: widget.startPosition,
      synopsis: realSynopsis,
      video720: widget.video720,
      video1080: widget.video1080,
      episodes: epList,
      isLive: widget.isLive,
      initialHeaders: widget.initialHeaders,
      liveVariants: widget.liveVariants,
      liveCanSeek: widget.liveCanSeek,
      isFullscreen: _isFullscreen,
      onExpand: _toggleFullscreen,
      onEpisodeSelected: _switchEpisode,
      onServerSelected: _switchServer,
      onMinimize: _minimizeToMiniPlayer,
      onCast: () {
        showModalBottomSheet(
          context: context,
          backgroundColor: Colors.transparent,
          isScrollControlled: true,
          builder: (_) => const CastPickerSheet(),
        );
      },
      onBack: () {
        if (_isFullscreen) {
          _toggleFullscreen();
        } else {
          context.pop();
        }
      },
    );

    return PopScope(
      canPop: !_isFullscreen,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _isFullscreen) {
          _toggleFullscreen();
        } else if (didPop) {
          try {
            if (_isMinimizing) {
              final active = ref.read(activePlayerProvider);
              if (active.player?.state.playing == true) {
                Future.microtask(() {
                  ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.mini);
                });
              }
            } else {
              ref.read(activePlayerProvider.notifier).stop();
            }
          } catch (_) {}
        }
      },
      // Un ÚNICO árbol para los dos modos: el fullscreen es un estado de
      // `AdaptiveWatchLayout`, no otra pantalla. Así el reproductor conserva
      // su `State`, su motor y su platform view (sin recarga ni segundo audio).
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          // En fullscreen el vídeo puede entrar en el notch y las barras.
          top: !_isFullscreen,
          left: !_isFullscreen,
          right: !_isFullscreen,
          bottom: false,
          // Modo Ambiente: el halo lo pinta `AdaptiveWatchLayout` (misma
          // capa que el escritorio); aquí no se envuelve nada.
          child: Builder(builder: (context) {
                  // Modo ambiente: un solo ajuste (`settingsProvider`) y un solo
                  // dueño del halo (AdaptiveWatchLayout). Aquí solo se decide si
                  // está encendido y qué arte lo alimenta.
                  final bool isAmbientEnabled = ref.watch(
                    settingsProvider.select((s) => s.ambientModeEnabled),
                  );
                  final String? ambientArt =
                      (widget.bannerUrl?.trim().isNotEmpty ?? false)
                          ? widget.bannerUrl
                          : widget.posterUrl;

                  final layout = AdaptiveWatchLayout(
                    isFullscreen: _isFullscreen,
                    ambientArtUrl: isAmbientEnabled ? ambientArt : null,
                    // El layout es el único dueño del tamaño del reproductor
                    // (16:9 compacto / viewport en fullscreen).
                    playerWidget: playerWidget,
                    metadataWidget: WatchEpisodeMetadata(
                      seriesTitle: seriesTitle,
                      episodeTitle: realEpTitle,
                      episodeNumber: isMovie ? 'Película' : (isTheme ? (widget.episode ?? 'Tema') : epNumStr),
                      ratingBadge: realCertification,
                      audioSubsBadge: realBadges,
                      releaseDate: realReleaseDate,
                      isBookmarked: isBookmarked,
                      onBookmarkToggle: () {
                        final favItem = FavoriteItem(
                          id: widget.contentId,
                          title: seriesTitle,
                          posterUrl: widget.posterUrl ?? widget.bannerUrl ?? '',
                          bannerUrl: widget.bannerUrl ?? '',
                          category: widget.category ?? 'anime',
                          source: widget.source,
                          url: widget.sourceUrl,
                          addedAt: DateTime.now(),
                          profileId: 'guest_profile',
                          year: widget.year,
                        );
                        ref.read(favoritesProvider.notifier).toggleFavorite(favItem);
                      },
                    ),
                    actionBarWidget: WatchActionBar(
                      likeCount: '${(_likeCount / 1000).toStringAsFixed(1)}K',
                      dislikeCount: '$_dislikeCount',
                      isLiked: _isLiked,
                      isDisliked: _isDisliked,
                      onLikePressed: () {
                        setState(() {
                          _isLiked = !_isLiked;
                          if (_isLiked) {
                            _likeCount++;
                            if (_isDisliked) {
                              _isDisliked = false;
                              _dislikeCount--;
                            }
                          } else {
                            _likeCount--;
                          }
                        });
                      },
                      onDislikePressed: () {
                        setState(() {
                          _isDisliked = !_isDisliked;
                          if (_isDisliked) {
                            _dislikeCount++;
                            if (_isLiked) {
                              _isLiked = false;
                              _likeCount--;
                            }
                          } else {
                            _dislikeCount--;
                          }
                        });
                      },
                      onSharePressed: () {},
                    ),
                    synopsisWidget: WatchSynopsis(
                      synopsis: realSynopsis,
                    ),
                    nextEpisodeWidget: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Ocultar Siguiente Episodio si la lista in-line fue desplegada (_visibleEpisodesLimit > 0)
                        if (nextEp != null && _visibleEpisodesLimit == 0)
                          WatchNavCard(
                            sectionLabel: 'SIGUIENTE EPISODIO',
                            episodeNumber: 'E${nextEp.number}',
                            episodeTitle: (nextEp.title != null && nextEp.title!.isNotEmpty) ? nextEp.title! : 'Episodio ${nextEp.number}',
                            thumbnailUrl: nextEp.thumbnail ?? widget.bannerUrl,
                            duration: nextEp.duration ?? (nextEp.runtime != null ? '${nextEp.runtime}m' : '24m'),
                            audioSubsBadge: (nextEp.airDate != null && nextEp.airDate!.isNotEmpty && formatDisplayDate(nextEp.airDate) != 'N/A')
                                ? formatDisplayDate(nextEp.airDate)
                                : (nextEp.quality ?? 'Sub | Dob'),
                            onTap: () => _switchEpisode(nextEp!),
                          ),

                        // Lista In-Line de Episodios Paginada de 28 en 28
                        if (_visibleEpisodesLimit > 0 && epList.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8, top: 6),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                const Text(
                                  'EPISODIOS',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 1.2,
                                  ),
                                ),
                                InkWell(
                                  borderRadius: BorderRadius.circular(20),
                                  onTap: () {
                                    setState(() {
                                      _visibleEpisodesLimit = 0;
                                    });
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.all(4.0),
                                    child: AurisIcon(
                                      AurisIcons.chevronUp,
                                      color: Colors.white70,
                                      size: 20,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          ...epList.take(_visibleEpisodesLimit).map((ep) {
                            final bool isCurrent = ep.number.toString() == widget.episode;
                            final String epTitle = (ep.title != null && ep.title!.isNotEmpty) ? ep.title! : 'Episodio ${ep.number}';
                            final String durationStr = ep.duration ?? (ep.runtime != null ? '${ep.runtime}m' : '24m');
                            final String epDate = (ep.airDate != null && ep.airDate!.isNotEmpty) ? formatDisplayDate(ep.airDate) : '';
                            final String qualityStr = (epDate.isNotEmpty && epDate != 'N/A')
                                ? epDate
                                : (ep.quality ?? 'Sub | Dob');
                            final String thumbUrl = ep.thumbnail ?? widget.bannerUrl ?? widget.posterUrl ?? '';

                            return Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () => _switchEpisode(ep),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    // Thumbnail 16:9 con Badge de Duración y REPRODUCIENDO
                                    SizedBox(
                                      width: 140,
                                      child: AspectRatio(
                                        aspectRatio: 16 / 9,
                                        child: ClipRRect(
                                          borderRadius: BorderRadius.circular(8),
                                          child: Stack(
                                            fit: StackFit.expand,
                                            children: [
                                              if (thumbUrl.isNotEmpty)
                                                Builder(
                                                  builder: (ctx) {
                                                    final dpr = MediaQuery.maybeDevicePixelRatioOf(ctx) ?? 1.0;
                                                    return CuredNetworkImage(
                                                      imageUrl: thumbUrl,
                                                      fit: BoxFit.cover,
                                                      memCacheWidth: (140 * dpr).round().clamp(1, 1024),
                                                      memCacheHeight: (79 * dpr).round().clamp(1, 1024),
                                                    );
                                                  },
                                                )
                                              else
                                                Container(color: Colors.white10),
                                              if (isCurrent)
                                                Positioned(
                                                  top: 6,
                                                  left: 6,
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: AurisPalette.brand,
                                                      borderRadius: BorderRadius.circular(3),
                                                    ),
                                                    child: const Text(
                                                      'REPRODUCIENDO',
                                                      style: TextStyle(color: Colors.black, fontSize: 9, fontWeight: FontWeight.w900),
                                                    ),
                                                  ),
                                                ),
                                              Positioned(
                                                right: 6,
                                                bottom: 6,
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: Colors.black87,
                                                    borderRadius: BorderRadius.circular(3),
                                                  ),
                                                  child: Text(
                                                    durationStr,
                                                    style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),

                                    const SizedBox(width: 12),

                                    // Título y Calidad
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          const SizedBox(height: 4),
                                          Text(
                                            _formatEpTitle(ep.number, epTitle),
                                            style: TextStyle(
                                              color: isCurrent ? AurisPalette.brand : Colors.white,
                                              fontSize: 14,
                                              fontWeight: FontWeight.bold,
                                              height: 1.25,
                                            ),
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            qualityStr,
                                            style: const TextStyle(color: Colors.white54, fontSize: 12),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],

                        // Botón VER MÁS EPISODIOS (Suma 28 episodios a la lista in-line cada vez)
                        if (_visibleEpisodesLimit < epList.length) ...[
                          const SizedBox(height: 12),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFFBBBBBB),
                              side: const BorderSide(color: Color(0xFFBBBBBB), width: 2.0),
                              shape: const RoundedRectangleBorder(
                                borderRadius: BorderRadius.zero,
                              ),
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                            ),
                            onPressed: () {
                              setState(() {
                                _visibleEpisodesLimit += 28;
                              });
                            },
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AurisIcon(AurisIcons.episodes, color: const Color(0xFFBBBBBB), size: 24),
                                const SizedBox(width: 8),
                                Text(
                                  _visibleEpisodesLimit == 0 ? 'VER MÁS EPISODIOS' : 'VER MÁS EPISODIOS (${epList.length - _visibleEpisodesLimit})',
                                  style: const TextStyle(
                                    color: Color(0xFFBBBBBB),
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 0.6,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                    previousEpisodeWidget: const SizedBox.shrink(),
                    playlistSidebarWidget: epList.isNotEmpty
                        ? WatchPlaylistSidebar(
                            episodes: epList,
                            activeEpisode: widget.episode ?? '1',
                            onEpisodeSelected: (ep) => _switchEpisode(ep),
                          )
                        : null,
                  );

                  return layout;
                }),
              ),
            ),
    );
  }
}
