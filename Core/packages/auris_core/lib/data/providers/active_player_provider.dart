import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:collection/collection.dart';
import '../../auris_core.dart';
import '../../core/utils/hls_variant_parser.dart';
import 'playback_config_provider.dart';
import 'playback_history_provider.dart';

/// Engine selected via PLAYER_ENGINE environment variable.
/// Se lee igual que en main.dart para mantener consistencia.
///
/// Tiene que ser `const`: en Web (dart2js/DDC) `String.fromEnvironment`
/// ejecutado en runtime lanza `Unsupported operation` y abortaba `play()`
/// justo después de registrar la sesión, así que el stream nunca se abría y el
/// player se quedaba con el spinner para siempre.
const String _kPlayerEngine =
    String.fromEnvironment('PLAYER_ENGINE', defaultValue: 'media_kit');

String _getPlayerEngine() => _kPlayerEngine;

/// Provider que expone el motor de reproduccion seleccionado mediante PLAYER_ENGINE.
/// Se inicializa una sola vez al iniciar la app y es accesible desde cualquier
/// parte del arbol de widgets/riverpod.
final playerEngineProvider = StateProvider<String>((ref) {
  // Este valor se sobreescribe en main.dart despues de leer el environment variable.
  // Se hace asi para que el ActivePlayerNotifier pueda decidir que player crear.
  return "media_kit"; // default
});
enum PlayerUIState { none, mini, full, pip }

/// Etiqueta de episodio `T1:E1 Título` (o `T1:E1` sin título / tal cual si
/// no es numérico como OP/ED). Formato único para los subtítulos de los
/// players de las 3 plataformas. Un genérico ("Episodio 1") cuenta como
/// ausente: mostrarlo finge un título que no existe.
String episodeDisplayLabel(String? episode, {int? season, String? title}) {
  final m = RegExp(r'(\d+)').firstMatch(episode ?? '');
  final base = m == null ? (episode ?? '') : 'T${season ?? 1}:E${int.parse(m.group(1)!)}';
  final raw = (title ?? '').trim();
  final t = CommunityTranslationManager.isGenericTitle(raw) ? '' : raw;
  return t.isEmpty ? base : '$base $t';
}

/// Huella de una lista de episodios (números+títulos+thumbs). El fast y el
/// full suelen tener LA MISMA longitud: una key solo-longitud bloquea el
/// reemplazo y la sesión se queda con el fast pobre para siempre.
String episodesFingerprint(List<EpisodeInfo> eps) {
  final body =
      eps.map((e) => '${e.number}:${e.title ?? ''}:${e.thumbnail ?? ''}').join('|');
  return '${eps.length}:${body.hashCode}';
}

class ActivePlayerState {
  /// Motor de reproducción activo (Shaka en Web, media_kit en el resto).
  final AurisPlayer? engine;
  /// Motor media_kit, solo para las superficies nativas (`Video`, TextureView).
  final Player? player;
  final VideoController? controller;
  final MediaItem? currentItem;
  final PlayerUIState uiState;
  final String? episode;
  final int? season;
  final String? source;
  final String? url;
  /// Título del episodio en curso, fijado explícitamente por el player (que
  /// ya lo tiene cargado para el display). Manda sobre el lookup en
  /// availableEpisodes; se limpia al cambiar de episodio sin título nuevo.
  final String? episodeTitle;
  
  // Senior: Session Persistence & Continuity Data
  final List<SearchResult> availableSources;
  final List<VideoTrackOption> availableTracks;
  final List<EpisodeInfo> availableEpisodes; // Senior: Nueva lista de episodios persistente
  final int selectedTrackIndex;
  final GlobalKey videoKey;

  ActivePlayerState({
    this.engine,
    this.player,
    this.controller,
    this.currentItem,
    this.uiState = PlayerUIState.none,
    this.episode,
    this.season,
    this.source,
    this.url,
    this.episodeTitle,
    this.availableSources = const [],
    this.availableTracks = const [],
    this.availableEpisodes = const [],
    this.selectedTrackIndex = 0,
    GlobalKey? videoKey,
  }) : videoKey = videoKey ?? GlobalKey();

  /// Centinela para distinguir "no pasar" de "limpiar con null" en copyWith.
  static const keepField = Object();

  ActivePlayerState copyWith({
    AurisPlayer? engine,
    Player? player,
    VideoController? controller,
    MediaItem? currentItem,
    PlayerUIState? uiState,
    String? episode,
    int? season,
    String? source,
    String? url,
    Object? episodeTitle = keepField,
    List<SearchResult>? availableSources,
    List<VideoTrackOption>? availableTracks,
    List<EpisodeInfo>? availableEpisodes,
    int? selectedTrackIndex,
  }) {
    return ActivePlayerState(
      engine: engine ?? this.engine,
      player: player ?? this.player,
      controller: controller ?? this.controller,
      currentItem: currentItem ?? this.currentItem,
      uiState: uiState ?? this.uiState,
      episode: episode ?? this.episode,
      season: season ?? this.season,
      source: source ?? this.source,
      url: url ?? this.url,
      episodeTitle: identical(episodeTitle, keepField)
          ? this.episodeTitle
          : episodeTitle as String?,
      availableSources: availableSources ?? this.availableSources,
      availableTracks: availableTracks ?? this.availableTracks,
      availableEpisodes: availableEpisodes ?? this.availableEpisodes,
      selectedTrackIndex: selectedTrackIndex ?? this.selectedTrackIndex,
      videoKey: videoKey,
    );
  }
}

final activePlayerProvider = StateNotifierProvider<ActivePlayerNotifier, ActivePlayerState>((ref) {
  return ActivePlayerNotifier(ref);
});

final isGlobalMiniplayerActiveProvider = StateProvider<bool>((ref) => false);

class ActivePlayerNotifier extends StateNotifier<ActivePlayerState> {
  final Ref ref;
  StreamSubscription? _posSubscription;
  String? _currentSessionId;

  ActivePlayerNotifier(this.ref) : super(ActivePlayerState());

  void initPlayerIfNeeded() {
    if (state.engine != null) return;

    // Knob de server (GET /api/client-config); si aún no cargó, el default
    // es exactamente el bufferSize anterior hardcodeado (32 MiB).
    // Resolver config según servidor y tipo de contenido ya conocido en el estado.
    final pcfgParam = resolvePlaybackParam(
      source: state.source,
      category: state.currentItem?.type.name,
    );
    final pcfg = playbackConfigSync(ref, pcfgParam);
    // Motor por plataforma: en Web el entrypoint registra Shaka Player
    // (adaptativo HLS/DASH nativo del navegador); en el resto, media_kit/mpv.
    // El motor media_kit solo se crea cuando la factoría lo devuelve, para no
    // levantar un segundo decodificador oculto en Web.
    final AurisPlayer engine = AurisPlayerFactory.create();
    final Player? player =
        engine is MediaKitPlayer ? engine.player : null;
    
    // Senior Tuning: Optimizamos el motor para salida de video GPU por textura en Android
    // y aplicamos configuración avanzada de demuxer/buffer para absorber jitter de red.
    try {
      if (!kIsWeb) {
        final platform = player?.platform as dynamic;
        platform?.setProperty('vo', 'gpu');
        platform?.setProperty('hwdec', 'auto-safe');
        platform?.setProperty('ao', 'opensles,audiotrack');
        platform?.setProperty('network-timeout', pcfg.networkTimeoutSecs.toString());
        platform?.setProperty('demuxer-readahead-secs', pcfg.demuxerReadaheadSecs.toString());
        platform?.setProperty('demuxer-max-bytes', pcfg.demuxerMaxBytes);
        platform?.setProperty('demuxer-max-back-bytes', pcfg.demuxerMaxBackBytes);
        platform?.setProperty('stream-buffer-size', pcfg.streamBufferSizeFor(false));
      }
    } catch (_) {}

    // Móvil puede usar SurfaceView nativo; TV/Web conservan la textura de
    // media_kit. La decisión la toma el entrypoint de cada plataforma.
    final VideoController? controller = player == null
        ? null
        : VideoController(
            player,
            configuration: const VideoControllerConfiguration(
              androidAttachSurfaceAfterVideoParameters: false,
            ),
          );
    
    // Senior Strategy: Actualizamos el estado síncronamente para evitar que llamadas rápidas
    // sucesivas a initPlayerIfNeeded creen múltiples instancias de hardware (Audio Doble).
    state = state.copyWith(
      engine: engine,
      player: player,
      controller: controller,
    );
    _setupHistorySync();
  }

  /// Extrae el número de episodio de valores como "5", "05" o "EP 5".
  /// tryParse solo vale para numéricos puros y devolvía null en el resto,
  /// con lo que el lookup del thumbnail se saltaba y caía al backdrop.
  int? _parseEpisodeNumber(String? episode) {
    if (episode == null) return null;
    final direct = int.tryParse(episode.trim());
    if (direct != null) return direct;
    final m = RegExp(r'(\d+)\s*$').firstMatch(episode);
    return m != null ? int.tryParse(m.group(1)!) : null;
  }

  /// EpisodeInfo del episodio dado en la lista dada (null si no hay match).
  /// Público para que las pantallas resuelvan título/thumbnail sin depender
  /// del timing del sync.
  EpisodeInfo? episodeInfoFor(String? episode, [List<EpisodeInfo>? episodes]) {
    final list = episodes ?? state.availableEpisodes;
    if (list.isEmpty) return null;
    final currentEpNum = _parseEpisodeNumber(episode);
    if (currentEpNum == null) {
      debugPrint('[HistoryBanner] episodio sin número parseable: "$episode"');
      return null;
    }
    final epInfo = list.firstWhereOrNull(
      (e) => e.number == currentEpNum,
    );
    if (epInfo == null) {
      debugPrint('[HistoryBanner] ep $currentEpNum no está en ${list.length} episodios cargados');
    }
    return epInfo;
  }

  /// Thumbnail del episodio dado en la lista dada (null si no hay match).
  /// Público para que las pantallas resuelvan sin depender del sync.
  String? episodeThumbnail(String? episode, [List<EpisodeInfo>? episodes]) {
    final thumb = episodeInfoFor(episode, episodes)?.thumbnail;
    return (thumb != null && thumb.isNotEmpty) ? thumb : null;
  }

  /// Banner determinista para el historial: thumbnail del episodio en curso si
  /// la lista ya llegó (caso normal al cerrar tras ver un rato); si no, el
  /// banner del item (backdrop). El guardado final (stop) usaba el banner
  /// crudo del item, así que si cerrabas antes de que llegaran los episodios
  /// la tarjeta quedaba con backdrop aunque los ticks ya hubieran guardado
  /// el thumb (o viceversa según el timing) → alternancia backdrop/thumb.
  String? resolveEpisodeBanner() {
    final item = state.currentItem;
    final thumb = episodeThumbnail(state.episode, state.availableEpisodes);
    if (thumb != null) return thumb;
    return (item?.bannerUrl != null && item!.bannerUrl!.isNotEmpty)
        ? item.bannerUrl
        : null;
  }

  void _setupHistorySync() {
    _posSubscription?.cancel();
    _posSubscription = state.engine?.streams.position.listen((pos) {
      final item = state.currentItem;
      if (item != null && state.uiState != PlayerUIState.none) {
        // [PlaybackHistory] Excluir OP/ED, directos y tráilers del historial
        // global: no son contenido reanudable.
        final bool isOpEd = state.episode == 'OP' || state.episode == 'ED';
        final bool isLiveSource =
            state.source == 'live' || state.source == 'sport' || state.source == 'ppv';
        if (isOpEd || isLiveSource || state.episode == 'Trailer') return;

        final duration = state.engine?.state.duration.inMilliseconds ?? 0;
        if (duration > 0) {
          // Banner del episodio en curso (o backdrop si aún no llegó la lista)
          final String? effectiveBanner = resolveEpisodeBanner();

          final double calcProgress = duration > 0 ? (pos.inMilliseconds / duration).clamp(0.0, 1.0) : 0.0;
          final bool isCompleted = calcProgress > 0.95;

          List<SearchResult>? robustSources = state.availableSources;
          if ((robustSources == null || robustSources.isEmpty) && item.card != null) {
            robustSources = [item.card!];
          }

          // url del historial: solo URLs http reales (detailUrl o id-url).
          // Antes caía el título cuando detailUrl era null y el id no era URL,
          // y ese título luego se usaba como url del seed → /api/episodes roto.
          final String? detailUrl = item.detailUrl;
          final String? historyUrl = (detailUrl != null && detailUrl.isNotEmpty)
              ? detailUrl
              : (isHttpUrl(item.id) ? item.id : null);

          ref.read(playbackHistoryStateProvider.notifier).updatePosition(
            contentId: item.id,
            title: item.title,
            posterUrl: item.posterUrl,
            bannerUrl: effectiveBanner,
            logoUrl: item.logoUrl,
            category: item.type.name,
            kind: item.kind ?? item.card?.kind,
            type: item.card?.type ?? item.type.name,
            year: item.year,
            episode: state.episode,
            season: state.season,
            source: state.source,
            url: historyUrl,
            alternativeSources: robustSources,
            // Título explícito del player (display T1:E1 "x") manda; si no
            // hay, lookup en la lista sincronizada.
            episodeTitle: state.episodeTitle ?? episodeInfoFor(state.episode)?.title,
            positionMs: pos.inMilliseconds,
            durationMs: duration,
          );

          // [Intelligence] Reportar completed_view al motor de personalización
          if (isCompleted) {
            final auth = ref.read(authProvider);
            ref.read(userEventTrackerProvider).record(
              userId: auth?.activeProfileId ?? auth?.id,
              animeId: item.animeId,
              event: 'completed_view',
              sectionId: item.sectionId,
              playbackSessionId: _currentSessionId,
            );
          }
        }
      }
    });
  }

  Future<void> play({
    required MediaItem item,
    required String url,
    String? episode,
    int? season,
    String? source,
    bool triggerOpen = true,
    // TV gestiona su propio Player/VideoController: con createPlayer=false el
    // provider solo registra la sesión (historial/remote/fuentes) sin crear un
    // 2.º motor de vídeo oculto que en TV nunca se usa para render (~50-100MB).
    bool createPlayer = true,
    List<SearchResult>? sources,
    // Título ya resuelto por el player para el display T1:E1 "x": se guarda
    // tal cual en el historial al salir (sin depender del timing del sync).
    String? episodeTitle,
    Map<String, String>? headers,
  }) async {
    // Prefetch de config para este servidor+perfil antes de crear el player.
    // Es no-bloqueante: si ya está en caché Riverpod la devuelve de inmediato;
    // si no, el family la descarga y quedará lista cuando initPlayerIfNeeded()
    // la lea. Usamos read() para no crear dependencia reactiva aquí.
    final _prefetchParam = resolvePlaybackParam(
      source: source,
      category: item.type.name,
    );
    ref.read(playbackConfigFamily(_prefetchParam).future).ignore();

    if (createPlayer) initPlayerIfNeeded();

    final String playerEngine = _getPlayerEngine();
    final bool isExoPlayer = playerEngine == 'exo';
    final bool isEmbedUrl = url.contains('/embed/') || 
        (item.detailUrl != null && item.detailUrl!.contains('/embed/'));

    // Cuando se detecta una URL embed y se usa ExoPlayer, no entramos en la
    // rama PPV/embed directamente ya que ExoPlayer no puede parsear estos formatos.
    // En su lugar, caemos por la ruta normal de reproducción de contenido.
    // MediaKit maneja los embed URLs nativamente, así que la bandera PLAYER_ENGINE
    // controla qué motor se usa y la UI se mantiene transparente.
    if (source == 'ppv' || (isEmbedUrl && !isExoPlayer) || (item.source == 'ppv') || (item.detailUrl != null && item.detailUrl!.contains('/embed/'))) {
      // Para media_kit con URLs embed, procedemos normalmente
      final effectiveUrl = url.isNotEmpty ? url : (item.detailUrl ?? '');
      final effectiveSource = source ?? (item.source.isNotEmpty ? item.source : 'ppv');
      
      state = state.copyWith(
        currentItem: item,
        url: effectiveUrl,
        source: effectiveSource,
        uiState: PlayerUIState.full,
      );

      try {
        _currentSessionId = DateTime.now().millisecondsSinceEpoch.toString();
        await state.engine?.openUrl(effectiveUrl, headers: headers ?? const {});
        await state.engine?.play();

        final auth = ref.read(authProvider);
        ref.read(userEventTrackerProvider).record(
          userId: auth?.activeProfileId ?? auth?.id,
          animeId: item.animeId,
          event: 'play',
          sectionId: item.sectionId,
          playbackSessionId: _currentSessionId,
        );
      } catch (e) {
        debugPrint('[ActivePlayerNotifier] PPV embed play error: $e');
      }
      return;
    }
    // Si es ExoPlayer y es un embed URL, caemos aquí para la reproducción normal
    // La UI intentará usar otra fuente o el user verá el selector de fuentes
    
    final bool isSameContent = state.currentItem?.id == item.id;
    final bool isSameUrl = state.url == url;

    // "Mismo URL" solo ahorra reabrir si el motor sigue vivo con ese medio.
    // Tras un stop() el player queda parado pero con la URL vieja registrada:
    // sin este guard, reentrar al mismo episodio no llamaba a open() y la
    // pantalla se quedaba en el spinner (no llegaba ni position ni playing).
    final AurisPlayer? engine = state.engine;
    final bool engineAlive = engine != null &&
        (engine.state.playing || engine.state.position.inMilliseconds > 0);

    final List<SearchResult> activeRegisteredSources = ref.read(activeContentSourcesProvider);

    final List<SearchResult> mergedSources = (sources != null && sources.isNotEmpty)
        ? sources
        : (activeRegisteredSources.isNotEmpty
            ? activeRegisteredSources
            : (isSameContent ? state.availableSources : (item.card != null ? [item.card!] : [])));

    // Si ya está reproduciendo lo mismo, solo expandimos
    if (isSameContent && isSameUrl && engineAlive && state.uiState != PlayerUIState.none) {
      setUiState(PlayerUIState.full);
      return;
    }

    // Cambio real de contenido/episodio/fuente: invalidar el preload del
    // episodio anterior (si no, el popup "siguiente" consumiría tracks stale).
    try {
      ref.read(playerPreloadControllerProvider).clearPreload();
    } catch (_) {}

    // Senior Strategy: Actualizamos el estado síncronamente para evitar tirones en la UI
    // y solo diferimos la apertura del motor si es necesario.
    // El título explícito manda; si el episodio cambió y no viene título se
    // limpia para no arrastrar el anterior (el lookup lo repondrá al llegar
    // la lista).
    final bool episodeChanged = state.episode != episode;
    state = state.copyWith(
      currentItem: item,
      url: url,
      episode: episode,
      season: season,
      source: source,
      episodeTitle: episodeTitle ?? (episodeChanged ? null : ActivePlayerState.keepField),
      uiState: PlayerUIState.full,
      // Senior Fix: Solo limpiar sesión si es un contenido nuevo de verdad
      availableSources: mergedSources,
      availableTracks: isSameContent ? state.availableTracks : [],
      availableEpisodes: isSameContent ? state.availableEpisodes : [],
      selectedTrackIndex: isSameContent ? state.selectedTrackIndex : 0,
    );

    // Si no necesitamos abrir el motor (porque la pantalla lo hará manualmente con headers/posiciones), paramos aquí.
    if (!triggerOpen) return;

    // Solo abrimos si el URL cambió o si el motor se quedó sin medio cargado
    // (parado tras un stop): así evitamos parpadeos y errores src, pero nunca
    // dejamos una sesión "viva" sin nada que reproducir.
    //
    // Con ExoPlayer (PLAYER_ENGINE=exo) el stream lo abre el motor nativo que
    // pinta la superficie; abrirlo aquí con media_kit dejaría mpv reproduciendo
    // el audio por detrás mientras el vídeo de ExoPlayer nunca se pinta.
    if (isExoPlayer) {
      // El stream lo abre/pidió ya el motor nativo de la pantalla: aquí solo se
      // registra la sesión para historial y analytics, sin tocar media_kit.
      if (!isSameUrl || !engineAlive) {
        _currentSessionId = DateTime.now().millisecondsSinceEpoch.toString();
        final auth = ref.read(authProvider);
        ref.read(userEventTrackerProvider).record(
          userId: auth?.activeProfileId ?? auth?.id,
          animeId: item.animeId,
          event: 'play',
          sectionId: item.sectionId,
          playbackSessionId: _currentSessionId,
        );
      }
      return;
    }

    if (!isSameUrl || !engineAlive) {
      _currentSessionId = DateTime.now().millisecondsSinceEpoch.toString();
      
      // Senior Acceleration: Pasar MP4s estáticos por el acelerador multi-hilo local
      String targetStreamUrl = url;
      try {
        targetStreamUrl = await AurisChunkedStreamAccelerator.instance.prepareAcceleratedStream(url, headers);
      } catch (_) {}

      final String freshUrl = targetStreamUrl.contains('#')
          ? '$targetStreamUrl&_at=$_currentSessionId'
          : '$targetStreamUrl#_at=$_currentSessionId';

      if (!kIsWeb && url.toLowerCase().contains('.webm')) {
        try {
          final platform = state.player?.platform as dynamic;
          platform?.setProperty('hwdec', 'no');
          platform?.setProperty('vd-lavc-threads', '1');
          platform?.setProperty('vo', 'gpu');
          platform?.setProperty('gpu-context', 'sdl');
        } catch (_) {}
      }

      await state.engine?.openUrl(freshUrl, headers: headers ?? const {});

      // [Intelligence] Reportar el inicio real de reproducción
      final auth = ref.read(authProvider);
      ref.read(userEventTrackerProvider).record(
        userId: auth?.activeProfileId ?? auth?.id,
        animeId: item.animeId,
        event: 'play',
        sectionId: item.sectionId,
        playbackSessionId: _currentSessionId,
      );
    }
  }

  void setUiState(PlayerUIState uiState) {
    if (state.uiState == uiState) return;
    
    // Senior Continuity Shield: Capturamos el estado de reproducción antes del cambio de modo
    // No pausamos nunca el motor al cambiar de full <-> mini, solo transferimos el GlobalKey
    final bool wasPlaying = state.engine?.state.playing ?? false;
    final AurisPlayer? playerRef = state.engine;

    try {
      state = state.copyWith(uiState: uiState);
    } catch (_) {
      // Defunct guard al notificar Consumer ya disposed (episodios -> mini -> X -> reabrir)
      return;
    }

    if (wasPlaying && playerRef != null) {
      Future.microtask(() async {
        await Future.delayed(const Duration(milliseconds: 80));
        try {
          if (playerRef.state.playing == false && state.engine == playerRef) {
            await playerRef.play();
          }
        } catch (_) {}
      });
    }
  }

  void updateSession({
    List<SearchResult>? sources,
    List<VideoTrackOption>? tracks,
    List<EpisodeInfo>? episodes,
    int? selectedIndex,
    // Título ya resuelto por el player (display): fija el campo sin esperar
    // al sync de la lista. Null = conservar el actual.
    String? episodeTitle,
  }) {
    final List<SearchResult> nextSources = (sources != null && sources.isNotEmpty) 
        ? sources 
        : state.availableSources;
         
    final List<VideoTrackOption> nextTracks = (tracks != null && tracks.isNotEmpty) 
        ? tracks 
        : state.availableTracks;

    final List<EpisodeInfo> nextEpisodes = (episodes != null && episodes.isNotEmpty)
        ? episodes
        : state.availableEpisodes;

    MediaItem? nextItem = state.currentItem;
    if (nextEpisodes.isNotEmpty && nextItem != null) {
        final thumb = episodeThumbnail(state.episode, nextEpisodes);
        if (thumb != null) {
            if (nextItem.bannerUrl != thumb) {
                nextItem = nextItem.copyWith(bannerUrl: thumb);
            }
        }
    }

    // Sincrónico para que mini/full vean datos sin delay; wrap defunct guard
    try {
      state = state.copyWith(
        availableSources: nextSources,
        availableTracks: nextTracks,
        availableEpisodes: nextEpisodes,
        selectedTrackIndex: selectedIndex ?? state.selectedTrackIndex,
        currentItem: nextItem,
        episodeTitle: episodeTitle ?? ActivePlayerState.keepField,
      );
    } catch (_) {
      // Ignora notify a Consumer defunct (race al cerrar mini y reabrir)
    }

    // [HLS Quality Discovery] Disparar descubrimiento asíncrono de variantes HLS
    // para todos los tracks que aún no tienen qualities y tienen URL HLS.
    // Cuando acaba, actualiza el track en el state → Móvil y TV se reconstruyen.
    if (nextTracks.isNotEmpty) {
      _scheduleHlsDiscovery(nextTracks);
    }
  }

  /// Descubre variantes HLS para los tracks que llegan sin `qualities`.
  /// Se ejecuta en background (unawaited) sin bloquear la UI.
  void _scheduleHlsDiscovery(List<VideoTrackOption> tracks) {
    for (int i = 0; i < tracks.length; i++) {
      final track = tracks[i];
      if (track.qualities.isEmpty && HlsVariantParser.isHlsUrl(track.url)) {
        _discoverHlsVariants(track, i);
      }
    }
  }

  Future<void> _discoverHlsVariants(VideoTrackOption track, int index) async {
    try {
      final variants = await HlsVariantParser.parseFromUrl(
        track.url,
        headers: track.headers.isEmpty ? null : track.headers,
      );
      if (variants.isEmpty) return;
      if (!mounted) return;
      // Actualizar el track en la lista actual del state (puede haber cambiado)
      final currentTracks = state.availableTracks;
      final updatedTracks = currentTracks.map((t) {
        // Matching por URL para ser robusto ante cambios de índice
        if (t.url == track.url && t.qualities.isEmpty) {
          return t.copyWith(qualities: variants);
        }
        return t;
      }).toList();
      // Solo notificar si algo cambió (evitar rebuilds innecesarios)
      final changed = updatedTracks.any((t) => t.qualities.isNotEmpty) &&
          currentTracks.any((t) => t.url == track.url && t.qualities.isEmpty);
      if (changed) {
        try {
          state = state.copyWith(availableTracks: updatedTracks);
          debugPrint('[HlsVariants] Discovered ${variants.length} variants for ${track.label}');
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[HlsVariants] Error discovering variants for ${track.label}: $e');
    }
  }

  void stop() {
    // Guarda progreso final del mini/full antes de flush (force=true evita throttle 10s)
    try {
      final pos = state.engine?.state.position.inMilliseconds ?? 0;
      final dur = state.engine?.state.duration.inMilliseconds ?? 0;
      final item = state.currentItem;
      final bool isLiveSource =
          state.source == 'live' || state.source == 'sport' || state.source == 'ppv';
      if (item != null &&
          pos > 3000 &&
          dur > 0 &&
          state.episode != 'OP' &&
          state.episode != 'ED' &&
          state.episode != 'Trailer' &&
          !isLiveSource) {
        List<SearchResult>? robustSources = state.availableSources;
        if ((robustSources == null || robustSources.isEmpty) && item.card != null) {
          robustSources = [item.card!];
        }
        // url del historial: solo URLs http reales (igual que en los ticks).
        final String? detailUrl = item.detailUrl;
        final String? historyUrl = (detailUrl != null && detailUrl.isNotEmpty)
            ? detailUrl
            : (isHttpUrl(item.id) ? item.id : null);

        ref.read(playbackHistoryStateProvider.notifier).updatePosition(
          contentId: item.id,
          season: state.season,
          episode: state.episode,
          positionMs: pos,
          durationMs: dur,
          title: item.title,
          posterUrl: item.posterUrl,
          bannerUrl: resolveEpisodeBanner(),
          logoUrl: item.logoUrl,
          category: item.type.name,
          kind: item.kind ?? item.card?.kind,
          type: item.card?.type ?? item.type.name,
          year: item.year,
          source: state.source,
          url: historyUrl,
          alternativeSources: robustSources,
          episodeTitle: state.episodeTitle ?? episodeInfoFor(state.episode)?.title,
          force: true,
        );
      }
    } catch (_) {}
    try {
      ref.read(playbackHistoryStateProvider.notifier).flush();
    } catch (_) {}
    state.engine?.stop();
    _posSubscription?.cancel();
    _posSubscription = null;
    try {
      // Senior Fix: `copyWith` no sabe limpiar con null (`url ?? this.url`),
      // así que stop() dejaba currentItem/url/episode de la sesión anterior.
      // Al volver a tocar el MISMO episodio, `isSameUrl` salía `true` y
      // `play()` se saltaba `player.open()` → el motor seguía parado, no
      // emitía ni position ni playing y la WatchScreen se quedaba en el
      // spinner para siempre (bug: 1ª vez reproduce, 2ª vez carga eterna).
      // Se reconstruye el estado limpio conservando solo el motor (aquí no se
      // dispose) y su GlobalKey (lo usan mini/full).
      state = ActivePlayerState(
        engine: state.engine,
        player: state.player,
        controller: state.controller,
        videoKey: state.videoKey,
      );
    } catch (_) {}
  }

  /// [Intelligence] Reportar abandono deliberado (skip) del contenido actual.
  /// Debe llamarse solo ante una señal explícita de "No quiero ver esto más".
  void skip() {
    final item = state.currentItem;
    if (item != null) {
      final auth = ref.read(authProvider);
      ref.read(userEventTrackerProvider).record(
        userId: auth?.activeProfileId ?? auth?.id,
        animeId: item.animeId,
        event: 'skip',
        playbackSessionId: _currentSessionId,
      );
    }
    stop();
  }

  /// Switch de episodio sin salir de mini (mantiene `uiState` actual).
  Future<void> switchEpisodeInSession(EpisodeInfo ep) async {
    if (state.currentItem == null || state.source == null) return;
    final pageUrl = ep.url.isNotEmpty ? ep.url : buildEpisodeUrl(state.url ?? '', state.source!, ep.number);
    final category = state.currentItem!.type.name;
    await play(
      item: (ep.thumbnail != null && ep.thumbnail!.isNotEmpty)
          ? state.currentItem!.copyWith(bannerUrl: ep.thumbnail)
          : state.currentItem!,
      url: pageUrl,
      episode: ep.number.toString(),
      season: state.season,
      source: state.source,
      triggerOpen: false,
    );
    // Consumir el preload vigente si es para este mismo episodio (si no,
    // extracción fresca como antes). Sin el match por url+episodio se podía
    // reproducir un preload stale (E6 precargado, salto a E8, abría E6).
    ExtractResult? preloaded;
    try {
      final target = ref.read(nextEpisodePreloadTargetProvider);
      if (target != null && target.url == pageUrl && target.episode == ep.number) {
        preloaded = ref.read(nextEpisodePreloadProvider);
      }
    } catch (_) {}
    ExtractResult extract;
    if (preloaded != null && preloaded.tracks.isNotEmpty) {
      debugPrint('[player_session] switchEpisode consume preload E${ep.number}');
      extract = preloaded;
      try {
        ref.read(playerPreloadControllerProvider).clearPreload();
      } catch (_) {}
    } else {
      try {
        final repo = ref.read(aurisRepositoryProvider);
        final settings = ref.read(settingsProvider);
        final String pref = settings.preferredLanguage.toLowerCase();
        final String targetLang = pref == 'latino' ? 'LAT' : (pref == 'castellano' ? 'CAST' : 'SUB');

        // Consumir el primer stream que llegue vía SSE de inmediato
        extract = await repo.extractVideoStream(
          pageUrl,
          state.source!,
          category: category,
          preferredLang: targetLang,
          direct: !kIsWeb,
        ).first.timeout(const Duration(seconds: 8), onTimeout: () async {
          return await repo.extractVideo(pageUrl, state.source!, category: category);
        });

        // En background, escuchar los streams que sigan llegando y actualizar las pistas
        repo.extractVideoStream(
          pageUrl,
          state.source!,
          category: category,
          preferredLang: targetLang,
          direct: !kIsWeb,
        ).listen((updatedExtract) {
          if (mounted && updatedExtract.tracks.length > state.availableTracks.length) {
            updateSession(tracks: updatedExtract.tracks);
          }
        }, onError: (_) {});
      } catch (e) {
        debugPrint('[player_session] switchEpisode fail: $e');
        return;
      }
    }
    try {
      final tracks = extract.tracks.where((t) => !t.isDownload).toList();
      String? streamUrl;
      Map<String, String> headers = const {};
      int idx = 0;
      if (tracks.isNotEmpty) {
        // Senior Fix: Usamos la lógica de idioma centralizada basada en ajustes
        // La implementación se delega al _indexForLanguage que ahora consulta settingsProvider.
        // Como estamos en el notifier, necesitamos el provider.
        final settings = ref.read(settingsProvider);
        final String pref = settings.preferredLanguage.toLowerCase();
        final String targetType = pref == 'latino' ? 'DUB' : (pref == 'castellano' ? 'CAST' : 'SUB');

        final latIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'DUB');
        final castIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'CAST');
        final subIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'SUB');

        if (targetType == 'DUB' && latIdx >= 0) idx = latIdx;
        else if (targetType == 'CAST' && castIdx >= 0) idx = castIdx;
        else if (subIdx >= 0) idx = subIdx;
        else if (latIdx >= 0) idx = latIdx;
        else if (castIdx >= 0) idx = castIdx;

        streamUrl = tracks[idx].url;
        headers = tracks[idx].headers;
        updateSession(tracks: tracks, selectedIndex: idx);
      } else if (extract.url.isNotEmpty) {
        streamUrl = extract.url;
        headers = extract.headers;
      }
      if (streamUrl != null && streamUrl.isNotEmpty) {
        await state.engine?.openUrl(streamUrl, headers: headers);
        await state.engine?.play();
      }
    } catch (e) {
      debugPrint('[player_session] switchEpisode fail: $e');
    }
  }

  Future<void> seekTo(double progress) async {
    final dur = state.engine?.state.duration.inMilliseconds ?? 0;
    if (dur <= 0) return;
    final seekMs = (progress.clamp(0.0, 1.0) * dur).toInt();
    await state.engine?.seek(Duration(milliseconds: seekMs));
  }

  Future<void> disposePlayer() async {
    stop();
    try {
      await state.engine?.dispose();
    } catch (_) {}
    state = ActivePlayerState();
  }

  @override
  void dispose() {
    _posSubscription?.cancel();
    state.engine?.dispose();
    super.dispose();
  }
}
