import 'dart:async';
import 'dart:convert';
import 'package:web/web.dart' as web;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:auris_core/auris_core.dart';
import '../../../core/utils/app_fullscreen.dart';
import '../../../core/utils/url_utils.dart';
import '../../../core/utils/web_utils.dart';
import '../../../core/desktop/desktop_bridge.dart';

/// Pantalla WatchScreen para Web.
///
/// Reutiliza `WatchScreenBase` (UI compartida) e inyecta un reproductor
/// que resuelve la fuente mediante el provider del repositorio.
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
    this.totalEpisodes,
    this.skipResume = false,
    this.isLive = false,
    this.playlistEpisodes,
    this.playlistIndex = 0,
    this.synopsis,
    this.onNextEpisode,
    this.onPreviousEpisode,
    this.onEpisodeSelected,
    this.video720,
    this.video1080,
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
  final int? totalEpisodes;
  final bool skipResume;
  final bool isLive;
  final List<EpisodeInfo>? playlistEpisodes;
  final int playlistIndex;
  final String? synopsis;
  final VoidCallback? onNextEpisode;
  final VoidCallback? onPreviousEpisode;
  final ValueChanged<EpisodeInfo>? onEpisodeSelected;
  final String? video720;
  final String? video1080;

  @override
  ConsumerState<WatchScreen> createState() => _WatchScreenState();
}

class _WatchScreenState extends ConsumerState<WatchScreen> {
  bool _isTheaterMode = false;

  /// Modo pantalla completa real (solo Web): el navegador entra en fullscreen
  /// y la WatchScreen se colapsa al reproductor.
  bool _isFullscreen = false;
  StreamSubscription<void>? _fullscreenSub;

  /// URL del último stream que se abrió en el player.
  /// Evita re-abrir el mismo stream en cada rebuild del árbol.
  String _lastOpenedUrl = '';

  /// Si la extracción no devuelve ninguna URL reproducible, se muestra un
  /// error con botón de reintento en vez del spinner infinito.
  Timer? _resolveTimeout;
  bool _resolveFailed = false;
  int _resolveTimeoutRetries = 0;
  static const Duration _resolveTimeoutDuration = Duration(seconds: 20);

  ExtractParams _extractParams() => ExtractParams(
        url: widget.sourceUrl,
        source: widget.source,
        category: widget.category,
      );

  /// (Re)inicia la vigilancia de la extracción para esta URL/episodio.
  void _armResolveTimeout() {
    _resolveTimeout?.cancel();
    _resolveFailed = false;
    _resolveTimeoutRetries = 0;
    _resolveTimeout = Timer(_resolveTimeoutDuration, _checkResolveTimeout);
  }

  void _checkResolveTimeout() {
    if (!mounted || _lastOpenedUrl.isNotEmpty) return;
    final st = ref.read(extractStreamProvider(_extractParams()));
    // Todavía emitiendo (SSE en curso): se da otra ventana antes de rendirse.
    if (st.isLoading && _resolveTimeoutRetries < 2) {
      _resolveTimeoutRetries++;
      _resolveTimeout = Timer(_resolveTimeoutDuration, _checkResolveTimeout);
      return;
    }
    final result = st.valueOrNull;
    final empty = (result?.url ?? '').isEmpty && (result?.tracks.isEmpty ?? true);
    if (st.hasError || empty) {
      debugPrint('[WebWatch] Extracción sin URL tras $_resolveTimeoutDuration → UI de reintento');
      setState(() => _resolveFailed = true);
    }
  }

  void _retryResolve() {
    ref.invalidate(extractStreamProvider(_extractParams()));
    setState(() {
      _lastOpenedUrl = '';
      _resolveFailed = false;
    });
    _armResolveTimeout();
  }

  @override
  void initState() {
    super.initState();
    _armResolveTimeout();
    // Inicializar el player si no está activo (sin detener uno existente).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(activePlayerProvider.notifier).initPlayerIfNeeded();
      ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.full);
      // Sincronizar título y miniatura con la barra de tareas / SMTC de Windows.
      final title = widget.title ?? 'AurisTV';
      DesktopBridge.setTitle(title);
      // Subtítulo: info de episodio (solo para series). Para películas queda vacío.
      final isEpisode = widget.episode != null && widget.episode!.isNotEmpty;
      String subtitle = '';
      if (isEpisode) {
        final epNum = widget.episode!;
        final epTitle = widget.episodeTitle;
        if (epTitle != null && epTitle.isNotEmpty) {
          subtitle = 'Episodio $epNum — $epTitle';
        } else {
          subtitle = 'Episodio $epNum';
        }
      }
      DesktopBridge.setSubtitle(subtitle.isEmpty ? null : subtitle);
      if (widget.posterUrl != null && widget.posterUrl!.isNotEmpty) {
        // Usar ApiEndpoints.proxyImage si es una URL relativa; aquí enviamos tal cual.
        DesktopBridge.setCoverUrl(widget.posterUrl);
      }
      debugPrint('[WebWatch] initState: player inicializado.');
    });

    // Sincroniza el estado cuando el navegador o la ventana nativa salen de
    // fullscreen por su cuenta (Esc, botón del navegador o gesto del sistema).
    _fullscreenSub = onFullscreenChanged()?.listen((_) {
      if (!mounted) return;
      final bool isActive = isAppFullscreen();
      if (isActive != _isFullscreen) {
        setState(() => _isFullscreen = isActive);
      }
    });

    DesktopBridge.nativePipActive.addListener(_handleNativePipChanged);
  }

  /// Al cambiar `nativePipActive` solo hace falta repintar: el `<video>` nunca
  /// dejó de reproducir (Document PiP mueve el mismo elemento) y al cerrar
  /// vuelve solo al host de Flutter con `AurisShaka.attach()`.
  void _handleNativePipChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    DesktopBridge.nativePipActive.removeListener(_handleNativePipChanged);
    _resolveTimeout?.cancel();
    _fullscreenSub?.cancel();
    if (_isFullscreen) {
      setAppFullscreen(false);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(WatchScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sourceUrl != oldWidget.sourceUrl || widget.episode != oldWidget.episode) {
      _lastOpenedUrl = '';
      _armResolveTimeout();
    }
  }

  Timer? _embedGraceTimer;
  String _pendingEmbedUrl = '';

  bool _isDirectMediaUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') ||
        lower.contains('.mpd') ||
        lower.contains('.mp4') ||
        lower.contains('.mkv') ||
        lower.contains('.webm') ||
        lower.contains('127.0.0.1');
  }

  @override
  Widget build(BuildContext context) {
    // Resolver la fuente real del video via SSE/extract
    final extractAsync = ref.watch(extractStreamProvider(ExtractParams(
      url: widget.sourceUrl,
      source: widget.source,
      category: widget.category,
    )));

    // ── Guardia de URL: sólo actualizamos cuando llega una URL nueva ──
    // Sin esto, cada rebuild (theater mode, etc.) re-abría el stream.
    extractAsync.whenData((result) {
      final candidateUrl = result.url.isNotEmpty
          ? result.url
          : (result.tracks.firstOrNull?.url ?? '');

      if (candidateUrl.isNotEmpty) {
        // Resolvió: se cancela el reintento automático de fallo.
        _resolveTimeout?.cancel();
        _resolveFailed = false;
      }

      if (candidateUrl.isNotEmpty && _isDirectMediaUrl(candidateUrl)) {
        _embedGraceTimer?.cancel();
        _embedGraceTimer = null;
        _pendingEmbedUrl = '';
        if (_lastOpenedUrl != candidateUrl) {
          _lastOpenedUrl = candidateUrl;
          debugPrint('[WebWatch] Stream directo prioritario: $candidateUrl');
        }
      } else if (candidateUrl.isNotEmpty && _lastOpenedUrl != candidateUrl) {
        if (!extractAsync.isLoading) {
          _embedGraceTimer?.cancel();
          _embedGraceTimer = null;
          _pendingEmbedUrl = '';
          _lastOpenedUrl = candidateUrl;
          debugPrint('[WebWatch] Embed único disponible: $candidateUrl');
        } else if (_pendingEmbedUrl != candidateUrl) {
          _pendingEmbedUrl = candidateUrl;
          _embedGraceTimer?.cancel();
          _embedGraceTimer = Timer(const Duration(seconds: 3), () {
            if (!mounted || _lastOpenedUrl.isNotEmpty) return;
            if (_pendingEmbedUrl.isNotEmpty) {
              setState(() {
                _lastOpenedUrl = _pendingEmbedUrl;
              });
              debugPrint('[WebWatch] Grace period agotado -> usando embed: $_pendingEmbedUrl');
            }
          });
        }
      }

      if (candidateUrl.isNotEmpty) {
        // Actualizar tracks en el provider sin detener la reproducción activa
        final playableTracks =
            result.tracks.where((t) => !t.isDownload).toList();
        if (playableTracks.isNotEmpty) {
          Future.microtask(() {
            if (!mounted) return;
            ref
                .read(activePlayerProvider.notifier)
                .updateSession(tracks: playableTracks);
          });
        }
      }
    });

    // ── SSE listener: captura CADA evento SSE para acumular tracks ──
    // Cuando llegan más streams después del primero, los tracks se acumulan
    // correctamente en el provider.
    ref.listen(
      extractStreamProvider(ExtractParams(
        url: widget.sourceUrl,
        source: widget.source,
        category: widget.category,
      )),
      (prev, next) {
        if (!mounted) return;
        next.whenData((result) {
          final playableTracks =
              result.tracks.where((t) => !t.isDownload).toList();
          final prevCount =
              prev?.value?.tracks.where((t) => !t.isDownload).length ?? 0;
          if (playableTracks.length > prevCount) {
            debugPrint(
              '[WebWatch SSE] Tracks actualizados: $prevCount → ${playableTracks.length}',
            );
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              ref
                  .read(activePlayerProvider.notifier)
                  .updateSession(tracks: playableTracks);
            });
          }
        });
      },
    );

    // ── URL resuelta para el embedded player ──
    // Usamos _lastOpenedUrl si ya se resolvió; de lo contrario mostramos
    // spinner hasta que el extract devuelva algo concreto.
    final String resolvedUrl = _lastOpenedUrl.isNotEmpty
        ? _lastOpenedUrl
        : (extractAsync.valueOrNull?.url ?? '');

    // ── Episodios para navegación ──
    final bool isTheme = widget.source == 'Themes' || widget.source == 'YouTube' || widget.sourceUrl.contains('animethemes.moe');

    final cachedEpisodesData = isTheme
        ? null
        : ProgressiveContentNotifier.lookupCachedEpisodesResponse(
            title: widget.title ?? widget.contentId,
            metadataTitle: widget.metadataTitle,
            season: widget.season ?? 1,
          );

    final episodesParams = EpisodesParams(
      url: widget.sourceUrl,
      source: widget.source,
      category: widget.category,
      title: widget.title,
      season: widget.season,
    );

    final episodesData = isTheme
        ? null
        : (cachedEpisodesData ?? ref.watch(episodesProvider(episodesParams)).valueOrNull);
    final episodesList = isTheme
        ? const <EpisodeInfo>[]
        : (widget.playlistEpisodes ?? (episodesData?.episodes ?? []));

    final int? parsedEpNum = int.tryParse(widget.episode ?? '');
    final int currentEpNum = parsedEpNum ?? 1;
    final int currentEpIndex = (isTheme || parsedEpNum == null)
        ? -1
        : episodesList.indexWhere((ep) => ep.number == currentEpNum);
    final int safeIndex = currentEpIndex >= 0 ? currentEpIndex : 0;

    final bool hasPrevious = !isTheme && safeIndex > 0;
    final bool hasNext = !isTheme && episodesList.isNotEmpty && safeIndex < episodesList.length - 1;

    final String realEpLabel = isTheme
        ? (widget.episode ?? 'Tema Musical')
        : ((widget.episode != null && widget.episode!.isNotEmpty)
            ? 'Episodio ${widget.episode}'
            : 'En este video');

    // Callbacks para cambiar de episodio de forma consistente si no vienen inyectados
    final effectiveOnNext = widget.onNextEpisode ??
        (hasNext
            ? () {
                final nextEp = episodesList[safeIndex + 1];
                _handleEpisodeSelected(nextEp);
              }
            : null);

    final effectiveOnPrevious = widget.onPreviousEpisode ??
        (hasPrevious
            ? () {
                final prevEp = episodesList[safeIndex - 1];
                _handleEpisodeSelected(prevEp);
              }
            : null);

    final effectiveOnSelected = widget.onEpisodeSelected ?? _handleEpisodeSelected;

    // Player compartido entre el layout normal y el modo pantalla completa.
    // Modo ambiente: el ajuste vive en `settingsProvider` (persistido y
    // compartido con el resto de plataformas), no en un flag de esta pantalla.
    final bool isAmbientEnabled =
        ref.watch(settingsProvider.select((s) => s.ambientModeEnabled));

    final bool useIframeFallback =
        resolvedUrl.isNotEmpty && !_isDirectMediaUrl(resolvedUrl);

    final Widget cleanPlayerWidget = useIframeFallback
        ? Stack(
            children: [
              HtmlElementView.fromTagName(
                key: ValueKey('embed-iframe-$resolvedUrl'),
                tagName: 'iframe',
                onElementCreated: (element) {
                  final el = element as web.HTMLIFrameElement;
                  el.src = resolvedUrl;
                  el.style.border = 'none';
                  el.style.width = '100%';
                  el.style.height = '100%';
                  el.allow = 'autoplay; fullscreen; encrypted-media; picture-in-picture';
                  el.allowFullscreen = true;
                },
              ),
              Positioned(
                top: 12,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.info_outline, size: 15, color: Colors.amberAccent),
                          SizedBox(width: 6),
                          Text(
                            'Fuente disponible solo en embed: usando reproductor externo',
                            style: TextStyle(color: Colors.white, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          )
        : CleanEmbeddedPlayer(
      // ValueKey garantiza que el widget se reconstruye cuando cambia
      // el episodio o la URL, forzando la carga limpia del nuevo episodio
      key: ValueKey('${widget.episode}_${resolvedUrl.isNotEmpty ? resolvedUrl : "__loading__"}'),
      sourceUrl: resolvedUrl,
      // URL de la página fuente (pre-extract). El player la usa para el
      // historial: sin ella guardaba `sourceUrl` (el stream ya resuelto) y
      // la reanudación fallaba con spinner infinito.
      detailUrl: widget.sourceUrl,
      source: widget.source,
      category: widget.category,
      contentId: widget.contentId,
      title: widget.title ?? widget.metadataTitle,
      episode: widget.episode,
      season: widget.season,
      posterUrl: widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      episodeTitle: widget.episodeTitle,
      onExpandPressed: _toggleFullscreen,
      onPipPressed: DesktopBridge.isDesktop ? _enterNativePip : null,
      onNextEpisode: effectiveOnNext,
      onPreviousEpisode: effectiveOnPrevious,
      hasPrevious: hasPrevious,
      hasNext: hasNext,
      episodeLabel: realEpLabel,
      isTheaterMode: _isTheaterMode,
      onTheaterModeToggle: () =>
          _setViewMode(() => setState(() => _isTheaterMode = !_isTheaterMode)),
      isAmbientLightingEnabled: isAmbientEnabled,
      cinematicAmbient: _isFullscreen,
      onAmbientLightingToggle: (val) =>
          ref.read(settingsProvider.notifier).setAmbientModeEnabled(val),
      onBack: _isFullscreen ? _toggleFullscreen : _handleBackToContent,
      showBackButton: _isFullscreen ? true : null,
      video720: widget.video720,
      video1080: widget.video1080,
      episodes: episodesList,
      onEpisodeSelected: effectiveOnSelected,
      onServerSelected: _handleServerSelected,
      onAudioBoost: WebUtils.applyAudioBoost,
      isFullscreen: _isFullscreen,
      isLive: widget.isLive,
      onTrackSelected: _handleTrackSelected,
    );

    return Stack(
      children: [
        // WatchScreenBase se mantiene montado para que su dispose no detenga
        // el motor de reproducción al entrar/salir de pantalla completa.
        WatchScreenBase(
      isAmbientGlowEnabled: isAmbientEnabled,
      contentId: widget.contentId,
      sourceUrl: widget.sourceUrl,
      source: widget.source,
      episode: widget.episode,
      season: widget.season,
      serverName: widget.serverName,
      category: widget.category,
      title: widget.title,
      metadataTitle: widget.metadataTitle,
      episodeTitle: widget.episodeTitle,
      posterUrl: widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      logoUrl: widget.logoUrl,
      year: widget.year,
      certification: widget.certification,
      totalEpisodes: isTheme ? 1 : widget.totalEpisodes,
      skipResume: widget.skipResume,
      isLive: widget.isLive,
      playlistEpisodes: isTheme ? const [] : widget.playlistEpisodes,
      playlistIndex: widget.playlistIndex,
      synopsis: widget.synopsis,
      showPlaylistSidebar: !isTheme,
      onNextEpisode: effectiveOnNext,
      onPreviousEpisode: effectiveOnPrevious,
      onEpisodeSelected: effectiveOnSelected,
      onBack: _handleBackToContent,
      isTheaterMode: _isTheaterMode,
      // El player no se reubica nunca: en pantalla completa el layout se
      // colapsa a su alrededor. Moverlo de árbol recrearía su `State` y el
      // navegador pausaría el `<video>` al reinsertarlo en el DOM.
      isFullscreen: _isFullscreen,
      // Sin URL reproducible (extract vacío) se sustituye el player por la
      // UI de reintento: el player se quedaría en el spinner para siempre.
      // El reproductor vive SIEMPRE en el mismo hueco del árbol (hijo 0 de un
      // Stack): el placeholder de la PiP se añade y se quita como hijo 1 sin
      // tocarlo. Si el tipo de `playerWidget` cambiara (Stack ↔ player), Flutter
      // recrearía el platform view, el <video> saldría del documento y el
      // navegador lo PAUSA (ver `_setViewMode`): al expandir desde la PiP el
      // reproductor principal quedaba en pausa.
      playerWidget: Stack(
        fit: StackFit.expand,
        children: [
          _resolveFailed ? _buildResolveError() : cleanPlayerWidget,
          if (DesktopBridge.nativePipActive.value && DesktopBridge.isDesktop)
            _buildPrimeVideoPipPlaceholder(),
        ],
      ),
        ),
      ],
    );
  }

  /// Placeholder estilo Prime Video cuando el PiP nativo está activo en escritorio.
  Widget _buildPrimeVideoPipPlaceholder() {
    final banner = widget.bannerUrl;
    return Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (banner != null && banner.isNotEmpty)
            Image.network(
              banner,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          // Capa oscura translúcida
          Container(
            color: Colors.black.withValues(alpha: 0.75),
          ),
          // Contenido central
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.picture_in_picture_alt_rounded,
                    size: 52,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  'Reproducción de imagen en imagen',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
                const SizedBox(height: 8),
                if (widget.title != null || widget.episodeTitle != null)
                  Text(
                    widget.episodeTitle ?? widget.title ?? '',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 15,
                    ),
                    textAlign: TextAlign.center,
                  ),
                const SizedBox(height: 32),
                ElevatedButton.icon(
                  onPressed: () async {
                    await DesktopBridge.exitNativePip('expand');
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  icon: const Icon(Icons.fullscreen, size: 22),
                  label: const Text(
                    'Volver al reproductor',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Error de extracción: enlace no reproducible + reintento.
  Widget _buildResolveError() {
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.link_off, color: Colors.white54, size: 46),
          const SizedBox(height: 14),
          const Text(
            'No se pudo cargar el vídeo',
            style: TextStyle(
                color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text(
            'La fuente no devolvió un enlace reproducible.',
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 18),
          ElevatedButton.icon(
            onPressed: _retryResolve,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Reintentar'),
          ),
        ],
      ),
    );
  }

  /// Aplica un cambio de disposición (normal / teatro / pantalla completa)
  /// conservando la reproducción.
  ///
  /// Cambiar de modo reconstruye el árbol y el `<video>` del motor (Shaka en
  /// Web) se vuelve a insertar en el DOM. El navegador pausa un elemento
  /// multimedia cuando sale del documento, así que el cambio puede dejar el
  /// vídeo en pausa y hay que reanudarlo a mano. Si venía reproduciendo se
  /// reanuda tras el frame, una vez reenganchado el platform view.
  void _setViewMode(VoidCallback apply) {
    final wasPlaying = ref.read(activePlayerProvider).engine?.state.playing ?? false;
    apply();
    if (!wasPlaying) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // El `pause` del navegador llega después del reenganche del platform
      // view, en un momento no determinista: se reintenta unas cuantas veces.
      const attempts = <Duration>[
        Duration(milliseconds: 120),
        Duration(milliseconds: 250),
        Duration(milliseconds: 400),
      ];
      for (final delay in attempts) {
        await Future<void>.delayed(delay);
        if (!mounted) return;
        final player = ref.read(activePlayerProvider).engine;
        if (player == null || player.state.playing) return;
        try {
          await player.play();
        } catch (_) {}
      }
    });
  }

  /// PiP nativo del escritorio (solo exe): el navegador abre una ventana
  /// flotante always-on-top (Document Picture-in-Picture) y `auris_pip.js`
  /// mueve el MISMO `<video>` a ella: sin recargar el stream, sin cortar el
  /// audio y sin rebuscar la posición. El motor no se pausa (la ventana
  /// principal solo muestra el placeholder mientras el PiP está abierto).
  Future<void> _enterNativePip() async {
    if (!DesktopBridge.isDesktop) return;
    final state = ref.read(activePlayerProvider);
    final String streamUrl =
        _lastOpenedUrl.isNotEmpty ? _lastOpenedUrl : (state.url ?? '');
    // Sin stream abierto no hay nada que enseñar en el mini reproductor.
    if (streamUrl.isEmpty || state.engine == null) return;
    final String payload = jsonEncode(<String, dynamic>{
      'title': widget.title ?? widget.metadataTitle ?? 'AurisTV',
      'subtitle': widget.episodeTitle ??
          (widget.episode != null ? 'Episodio ${widget.episode}' : ''),
    });
    final String? error = await DesktopBridge.enterNativePip(payload);
    if (error != null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('PiP no disponible: $error')),
        );
      }
      return;
    }
    if (!mounted) return;
    ref.read(isGlobalMiniplayerActiveProvider.notifier).state = true;
    DesktopBridge.nativePipActive.value = true;
    setState(() {});
  }

  void _handleBackToContent() {
    _leaveWatch();
  }

  void _leaveWatch() {
    // El player se abre con `push`: volver con `pop` conserva la ficha y su
    // estado, y mantiene el historial para que el back siga funcionando en
    // cadena (ficha -> calendario -> inicio).
    if (context.canPop()) {
      context.pop();
      return;
    }
    if (UrlUtils.lastContentUri != null && UrlUtils.lastContentUri!.isNotEmpty) {
      context.go(UrlUtils.lastContentUri!, extra: UrlUtils.lastContentExtra);
    } else {
      // Si entró directamente por URL/bookmark y no hay lastContentUri,
      // reconstruye la URL de la ficha para volver a ella.
      final fallbackContentUri = UrlUtils.buildShareableUri(
        title: widget.title ?? widget.metadataTitle ?? '',
        source: widget.source,
        url: widget.sourceUrl,
        category: widget.category,
        season: widget.season,
      );
      context.go(fallbackContentUri);
    }
  }

  /// URIs del watch con los metadatos de esta pantalla: solo cambian episodio,
  /// origen y URL (episodio y servidor comparten el resto).
  String _watchUri({
    required String episode,
    required String source,
    required String url,
    String? serverName,
    String? episodeTitle,
    String? posterUrl,
  }) {
    return UrlUtils.buildPlayerUri(
      title: widget.title ?? widget.metadataTitle ?? '',
      contentId: widget.contentId,
      episode: episode,
      source: source,
      url: url,
      season: widget.season,
      serverName: serverName,
      category: widget.category,
      totalEpisodes: widget.totalEpisodes,
      posterUrl: posterUrl ?? widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      logoUrl: widget.logoUrl,
      episodeTitle: episodeTitle,
      certification: widget.certification,
      year: widget.year,
      video720: widget.video720,
      video1080: widget.video1080,
      skipResume: widget.skipResume,
      isLive: widget.isLive,
    );
  }

  void _handleEpisodeSelected(EpisodeInfo ep) {
    setState(() => _lastOpenedUrl = '');
    _armResolveTimeout();
    // Un `ep.url` que ya es un stream resuelto (proxy HLS) no es navegable:
    // se reconstruye la URL de página real desde la URL actual de la pantalla.
    final targetUrl = (ep.url.isNotEmpty && !isResolvedStreamUrl(ep.url))
        ? ep.url
        : buildEpisodeUrl(widget.sourceUrl, widget.source, ep.number);
    context.pushReplacement(_watchUri(
      episode: ep.number.toString(),
      source: widget.source,
      url: targetUrl,
      serverName: widget.serverName,
      episodeTitle: ep.title,
      posterUrl: ep.thumbnail,
    ));
  }

  /// Cambio de servidor desde la hoja del embed.
  Future<void> _handleTrackSelected(VideoTrackOption track) async {
    if (track.url.isEmpty) return;
    final player = ref.read(activePlayerProvider).engine;
    ref.read(serverSwitchResumeProvider.notifier).state = (
      title: widget.title ?? widget.metadataTitle ?? widget.contentId,
      episode: widget.episode ?? '1',
      positionMs: player?.state.position.inMilliseconds ?? 0,
    );
    try {
      await player?.pause();
    } catch (_) {}
    if (!mounted) return;
    setState(() => _lastOpenedUrl = track.url);
  }

  ///
  /// Captura la posición y pausa el motor en el instante del cambio, antes de
  /// resolver el servidor nuevo (que puede tardar): así la posición no deriva
  /// ni el stream viejo sigue sonando durante la extracción. Después resuelve
  /// la URL del episodio como `_switchSource` y renavega conservando episodio,
  /// temporada y metadatos. La posición viaja en memoria porque la URL va
  /// firmada; el embed la consume al abrir el stream nuevo.
  Future<void> _handleServerSelected(SearchResult server) async {
    if (server.url.isEmpty) return;
    final int epNum = int.tryParse(widget.episode ?? '1') ?? 1;
    final player = ref.read(activePlayerProvider).engine;
    ref.read(serverSwitchResumeProvider.notifier).state = (
      title: widget.title ?? widget.metadataTitle ?? widget.contentId,
      episode: widget.episode ?? '1',
      positionMs: player?.state.position.inMilliseconds ?? 0,
    );
    try {
      await player?.pause();
    } catch (_) {}
    String resolvedUrl = buildEpisodeUrl(server.url, server.source, epNum);
    if (server.source == 'Aniyae') {
      try {
        final repo = ref.read(aurisRepositoryProvider);
        final episodeUrl = await repo.resolveEpisodeUrl(
          server.url,
          server.source,
          epNum,
          category: widget.category,
        );
        if (episodeUrl.isNotEmpty) resolvedUrl = episodeUrl;
      } catch (e) {
        debugPrint('[WebWatch] resolve servidor ${server.source}: $e');
      }
    }
    if (!mounted) return;
    setState(() => _lastOpenedUrl = '');
    context.pushReplacement(_watchUri(
      episode: widget.episode ?? '1',
      source: server.source,
      url: resolvedUrl,
      serverName: simplifySourceName(server.source),
    ));
  }

  /// Alterna el modo pantalla completa del reproductor.
  ///
  /// En Web pide el fullscreen del navegador; en nativo el de la ventana. En
  /// ambos casos el layout se colapsa al reproductor EN SITIO: no hay segundo
  /// motor ni otra ruta.
  void _toggleFullscreen() {
    final bool next = !_isFullscreen;
    _setViewMode(() {
      setState(() => _isFullscreen = next);
      setAppFullscreen(next);
    });
  }
}
