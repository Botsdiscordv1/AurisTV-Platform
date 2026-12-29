import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:auris_core/auris_core.dart';

import '../../../../core/utils/pip_service.dart';
import '../../../../core/utils/hls_master_quality_parser.dart';
import '../../../player/presentation/mobile_video_surface.dart';
import '../../../player/presentation/widgets/player_option_sheets.dart';
import '../../../player/exo/auris_exo_player.dart' as mobile_exo;
import '../../../player/exo/exo_video_surface.dart';
import '../../../player/exo/playback_handoff.dart';
import 'youtube_trailer_player.dart';

class MobileEmbeddedPlayer extends ConsumerStatefulWidget {
  const MobileEmbeddedPlayer({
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
    this.episodes = const <EpisodeInfo>[],
    this.isFullscreen = false,
    this.onExpand,
    this.onMinimize,
    this.onCast,
    this.onBack,
    this.onEpisodeSelected,
    this.onServerSelected,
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

  /// Episodios ya cargados por el watch (hoja de episodios del embed).
  final List<EpisodeInfo> episodes;

  /// Pantalla completa del watch: solo cambia el botón atrás y el de minimizar.
  final bool isFullscreen;

  /// Alterna la pantalla completa EN SITIO (la resuelve el watch con
  /// `AdaptiveWatchLayout`): ni navega a otra ruta ni cede el motor.
  final VoidCallback? onExpand;

  /// Minimiza al MiniPlayer global.
  final VoidCallback? onMinimize;

  /// Abre el selector de Cast de la plataforma.
  final VoidCallback? onCast;

  /// Botón atrás dentro del reproductor.
  final VoidCallback? onBack;

  /// Episodio elegido en la hoja de episodios del embed (el watch navega).
  final ValueChanged<EpisodeInfo>? onEpisodeSelected;

  /// Servidor elegido en la hoja de servidores del embed (el watch navega).
  final ValueChanged<SearchResult>? onServerSelected;

  /// Directo (canales M3U): no escribe historial ni propone reanudar.
  final bool isLive;

  /// Cabeceras que exige el CDN del stream directo (p. ej. el `Referer` de
  /// un evento lacancha). Se suman a las que devuelve el extractor.
  final Map<String, String>? initialHeaders;

  /// Variantes del manifiesto maestro del directo, ya extraídas por el
  /// resolvedor de eventos Live. Alimentan el menú de calidad.
  final List<QualityOption> liveVariants;

  /// El directo guarda segmentos detrás del borde en vivo (DVR): solo entonces
  /// se muestra timeline y se permite retroceder.
  final bool liveCanSeek;

  @override
  ConsumerState<MobileEmbeddedPlayer> createState() =>
      _MobileEmbeddedPlayerState();
}

class _MobileEmbeddedPlayerState extends ConsumerState<MobileEmbeddedPlayer> {
  Timer? _hideControlsTimer;
  String _lastOpenedUrl = '';
  /// URL que resolvió el extract (el master). Va aparte de [_lastOpenedUrl],
  /// que es la que está sonando y que los sheets de Calidad/Idioma cambian por
  /// una variante elegida a mano: si se usara el mismo campo, elegir calidad
  /// haría que este guardia "URL nueva" reabriera el master y deshiciera el
  /// cambio. En Web también viven en campos distintos (`resolvedUrl` en el
  /// watch / `sourceUrl` en el player).
  String _resolvedStreamUrl = '';
  Map<String, String> _lastOpenedHeaders = const <String, String>{};

  /// Calidad activa del track actual ('auto' = mejor disponible).
  String _currentQualityLabel = 'auto';
  final ValueNotifier<List<QualityOption>> _parsedMasterQualitiesNotifier = ValueNotifier(const []);
  List<QualityOption> get _parsedMasterQualities => _parsedMasterQualitiesNotifier.value;
  set _parsedMasterQualities(List<QualityOption> v) => _parsedMasterQualitiesNotifier.value = v;
  String _parsedMasterUrl = '';

  /// Volumen del motor 0..200. Por encima de 100 es el boost y solo se usa en
  /// fullscreen; nunca toca el volumen del sistema.
  double _playerVolume = 100.0;

  /// Subtítulo activo emitido por el motor ('' si no hay).
  String _cueText = '';
  StreamSubscription? _cueSubscription;
  StreamSubscription? _posSubscription;
  StreamSubscription? _playSubscription;
  StreamSubscription? _bufSubscription;
  StreamSubscription? _durSubscription;
  StreamSubscription? _completedSub;
  StreamSubscription? _bufferDurationSub;

  bool _showControls = false;

  /// Último ritmo de tick enviado a ExoPlayer (ms), para no repetir el canal.
  int _lastTickMs = 0;
  bool _isPlaying = false;
  bool _isCompleted = false;
  // ignore: unused_field
  bool _isBuffering = true;
  bool _hasLoadedFirstFrame = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _bufferedDuration = Duration.zero;

  int _pendingResumeMs = 0;
  bool _resumeApplied = false;

  bool _isSeeking = false;
  bool _isTimelineTouched = false;
  bool _showEpisodeCardsRow = false;
  Timer? _seekTimeoutTimer;

  int _sleepTimerMinutes = 0;
  Timer? _sleepTimer;

  bool _isLongPressSpeedActive = false;
  bool _wasPlayingBeforeLongPress = false;
  double _normalPlaybackRate = 1.0;

  /// Controller de respaldo: se crea una vez por player. Antes se creaba en
  /// cada build, lo que en Android re-monta el vídeo.
  VideoController? _fallbackController;
  Player? _fallbackControllerPlayer;
  mobile_exo.AurisExoPlayer? _exoPlayer;

  VideoController? _fallbackControllerFor(Player? player) {
    if (player == null) return null;
    if (identical(_fallbackControllerPlayer, player)) return _fallbackController;
    _fallbackControllerPlayer = player;
    _fallbackController = VideoController(
      player,
      configuration: const VideoControllerConfiguration(
        androidAttachSurfaceAfterVideoParameters: false,
      ),
    );
    return _fallbackController;
  }

  /// Título del episodio resuelto por la página (puede venir de la lista de
  /// episodios cargada async). Se usa al guardar el historial.
  String? _resolvedEpTitle;

  /// Tráiler de YouTube: se monta el iframe oficial en vez de extraer stream.
  /// El detalle navega con `source=YouTube` y la URL `watch?v=<id>`.
  String? get _youtubeTrailerId {
    final String url = widget.sourceUrl;
    final bool isYoutube = widget.source.toLowerCase() == 'youtube' ||
        url.contains('youtube.com/') ||
        url.contains('youtu.be/');
    if (!isYoutube) return null;
    return YoutubeResolver.extractVideoId(url);
  }

  @override
  void initState() {
    super.initState();
    _resolvedEpTitle = widget.episodeTitle;
    debugPrint('[PlayerEngine] MobileEmbeddedPlayer (Miniplayer) initializing with engine: ${mobile_exo.ExoPlayerConfig.useExoPlayer ? "exo (Media3)" : "media_kit (MPV)"}');
    if (_youtubeTrailerId == null && mobile_exo.ExoPlayerConfig.useExoPlayer) {
      // Vuelta de PiP: el motor que quedó en la cesión sigue sonando (el watch
      // se remontó, pero el engine nativo es el mismo). Se readopta en vez de
      // crear otro y reabrir el stream: sin recarga ni doble audio.
      final mobile_exo.AurisExoPlayer? handed = PlaybackHandoff.engine;
      if (handed != null) {
        _exoPlayer = handed;
        // Motor readoptado: el ritmo de tick se vuelve a aplicar tras el open.
        _lastTickMs = 0;
        _lastOpenedUrl = PlaybackHandoff.streamUrl.isNotEmpty
            ? PlaybackHandoff.streamUrl
            : widget.sourceUrl;
        // Lo que se readopta ya es lo que sonaba: el guardia de "URL nueva"
        // no debe volver a abrirlo.
        _resolvedStreamUrl = _lastOpenedUrl;
        _lastOpenedHeaders = PlaybackHandoff.headers;
        _position = handed.state.position;
        if (handed.state.duration > Duration.zero) {
          _duration = handed.state.duration;
        }
        _isPlaying = handed.state.playing;
        if (_position > Duration.zero || _isPlaying) {
          _hasLoadedFirstFrame = true;
        }
        PlaybackHandoff.clear();
      } else {
        // Solo se crea el motor: `widget.sourceUrl` es la página del servidor,
        // no el stream. El `open()` real lo hace `_cargarEpisodioHlsSeguro`
        // cuando el extract resuelve la URL reproducible (con sus cabeceras).
        _exoPlayer ??= mobile_exo.AurisExoPlayer();
        _lastTickMs = 0;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // El tráiler de YouTube no usa el motor nativo ni la sesión global.
      if (!mounted || _youtubeTrailerId != null) return;
      final active = ref.read(activePlayerProvider);
      if (!mobile_exo.ExoPlayerConfig.useExoPlayer) {
        ref.read(activePlayerProvider.notifier).initPlayerIfNeeded();
      }
      ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.full);
      _setupPlayerListeners();

      final bool isSameContent = active.currentItem?.id == widget.contentId ||
          active.currentItem?.title == (widget.title ?? widget.metadataTitle);
      final bool isSameEp = active.episode == widget.episode;
      if (isSameContent && isSameEp && active.player != null) {
        final pos = active.player!.state.position;
        final dur = active.player!.state.duration;
        final playing = active.player!.state.playing;
        setState(() {
          _position = pos;
          if (dur > Duration.zero) _duration = dur;
          _isPlaying = playing;
          if (pos.inMilliseconds > 0 || playing) _hasLoadedFirstFrame = true;
        });
      }
    });
  }

  @override
  void didUpdateWidget(covariant MobileEmbeddedPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.episodeTitle != oldWidget.episodeTitle) {
      _resolvedEpTitle = widget.episodeTitle;
    }
    if (oldWidget.isFullscreen && !widget.isFullscreen) {
      // El boost 200% solo vive en fullscreen: al volver al embed normal el
      // motor baja a 100% sin tocar el volumen del sistema.
      _applyEngineVolume(100.0, notify: false);
    }
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _seekTimeoutTimer?.cancel();
    _posSubscription?.cancel();
    _playSubscription?.cancel();
    _bufSubscription?.cancel();
    _bufferDurationSub?.cancel();
    _durSubscription?.cancel();
    _completedSub?.cancel();
    _cueSubscription?.cancel();
    _sleepTimer?.cancel();
    // El motor puede sobrevivir al PiP/fullscreen: el boost no debe quedarse
    // pegado al salir.
    if (_isExoEngine) unawaited(_exoPlayer?.setBoost(false));
    // Con la reproducción cedida a otra vista el motor sigue vivo y sonando
    // allí: pararlo aquí cortaba el audio del fullscreen.
    if (PlaybackHandoff.adoptedByFullscreen) {
      super.dispose();
      return;
    }
    final mobile_exo.AurisExoPlayer? exo = _exoPlayer;
    if (exo != null && PipService.isPipMode.value) {
      // PiP desmonta todo el árbol: el motor debe seguir sonando y pintando en
      // la ventana. Se deja en la cesión para que este widget lo readopte al
      // volver (initState), sin parar ni reabrir el stream.
      PlaybackHandoff.transfer(
        streamUrl:
            _lastOpenedUrl.isNotEmpty ? _lastOpenedUrl : widget.sourceUrl,
        headers: _lastOpenedHeaders,
        position: exo.state.position,
        engine: exo,
      );
    } else {
      exo?.stop();
    }
    super.dispose();
  }

  void _setupPlayerListeners() {
    if (mobile_exo.ExoPlayerConfig.useExoPlayer && _exoPlayer != null) {
      final exo = _exoPlayer!;
      _cueSubscription?.cancel();
      _cueSubscription = exo.streams.cueText.stream.listen((text) {
        if (mounted && text != _cueText) setState(() => _cueText = text);
      });
      _playSubscription?.cancel();
      _playSubscription = exo.streams.playing.stream.listen((playing) {
        if (!mounted) return;
        setState(() {
          _isPlaying = playing;
          if (playing) {
            _hasLoadedFirstFrame = true;
          }
        });
      });

      _bufSubscription?.cancel();
      _bufSubscription = exo.streams.buffering.stream.listen((buffering) {
        if (!mounted) return;
        if (_isSeeking) return;
        setState(() => _isBuffering = buffering);
      });

      _bufferDurationSub?.cancel();
      _bufferDurationSub = exo.streams.buffer.stream.listen((buf) {
        if (mounted) {
          setState(() {
            _bufferedDuration = buf;
          });
        }
      });

      _posSubscription?.cancel();
      _posSubscription = exo.streams.position.stream.listen((pos) {
        if (!mounted) return;
        if (_isSeeking && pos.inMilliseconds > 0) {
          _seekTimeoutTimer?.cancel();
          _isSeeking = false;
          if (mounted) setState(() => _isBuffering = false);
        }
        setState(() {
          if (!_isSeeking) _position = pos;
          if (pos.inMilliseconds > 0) _hasLoadedFirstFrame = true;
        });

        if (pos.inSeconds > 0 && pos.inSeconds % 5 == 0 && _duration.inSeconds > 0) {
          _updateHistory(pos.inMilliseconds, _duration.inMilliseconds);
        }
      });

      _durSubscription?.cancel();
      _durSubscription = exo.streams.duration.stream.listen((dur) {
        if (mounted) setState(() => _duration = dur);
      });

      _completedSub?.cancel();
      _completedSub = exo.streams.completed.stream.listen((completed) {
        if (!mounted) return;
        setState(() {
          _isCompleted = completed;
        });
      });

      // Paridad con media_kit: el mismo arranque del temporizador que oculta
      // los controles (antes el modo exo salía sin programarlo).
      _startHideTimer();
      return;
    }

    final active = ref.read(activePlayerProvider);
    final player = active.player;
    if (player == null) return;

    _playSubscription?.cancel();
    _playSubscription = player.stream.playing.listen((playing) {
      if (mounted) {
        setState(() {
          _isPlaying = playing;
          if (playing) {
            _hasLoadedFirstFrame = true;
          }
        });
      }
    });

    _bufSubscription?.cancel();
    _bufSubscription = player.stream.buffering.listen((buffering) {
      if (!mounted) return;
      // Bug 2 fix: si estamos en medio de un seek manual, NO mostramos el
      // spinner de buffering; el _seekTimeoutTimer lo limpiará en 2.5 s.
      if (_isSeeking) return;
      setState(() => _isBuffering = buffering);
    });

    _bufferDurationSub?.cancel();
    _bufferDurationSub = player.stream.buffer.listen((buf) {
      if (mounted) {
        setState(() {
          _bufferedDuration = buf;
        });
      }
    });
    if (player.state.buffer > Duration.zero) {
      _bufferedDuration = player.state.buffer;
    }

    _posSubscription?.cancel();
    _posSubscription = player.stream.position.listen((pos) {
      if (!mounted) return;

      // Bug 2 fix: cuando la posición avanza después de un seek, apagamos el
      // flag de seek y cancelamos el timeout de seguridad.
      if (_isSeeking && pos.inMilliseconds > 0) {
        _seekTimeoutTimer?.cancel();
        _isSeeking = false;
        if (mounted) setState(() => _isBuffering = false);
      }

      setState(() {
        if (!_isSeeking) _position = pos;
        if (pos.inMilliseconds > 0) _hasLoadedFirstFrame = true;
      });

      // Bug 1 fix: aplicar resume pendiente en cuanto el demuxer reporta
      // duración > 0 (pipeline lista). Solo se aplica una vez por carga.
      if (!_resumeApplied && _pendingResumeMs > 3000) {
        final dur = player.state.duration;
        if (dur > Duration.zero) {
          _resumeApplied = true;
          final target = Duration(milliseconds: _pendingResumeMs);
          debugPrint('[WatchScreen] Resume seek → ${_pendingResumeMs}ms (dur=${dur.inSeconds}s)');
          player.seek(target);
        }
      }

      // Guardar progreso en el historial cada 5 segundos de reproducción
      if (pos.inSeconds > 0 && pos.inSeconds % 5 == 0 && _duration.inSeconds > 0) {
        _updateHistory(pos.inMilliseconds, _duration.inMilliseconds);
      }
    });

    _durSubscription?.cancel();
    if (player.state.duration > Duration.zero) {
      _duration = player.state.duration;
    }
    _durSubscription = player.stream.duration.listen((dur) {
      if (mounted) setState(() => _duration = dur);

      // Bug 1 fix: en cuanto llega la duración real (demuxer listo), aplicamos
      // el resume pendiente si aún no se aplicó desde el listener de posición.
      if (!_resumeApplied && _pendingResumeMs > 3000 && dur > Duration.zero) {
        _resumeApplied = true;
        final target = Duration(milliseconds: _pendingResumeMs);
        debugPrint('[WatchScreen] Resume seek (dur trigger) → ${_pendingResumeMs}ms');
        player.seek(target);
      }
    });

    _completedSub?.cancel();
    _completedSub = player.stream.completed.listen((completed) {
      if (!mounted) return;
      setState(() {
        _isCompleted = completed;
        if (completed) {
          _isPlaying = false;
          _showControls = true;
        }
      });
      _syncExoTickRate();
    });

    _startHideTimer();
  }

  /// Alterna la pantalla completa EN SITIO. El watch solo cambia el estado de
  /// layout (`AdaptiveWatchLayout.isFullscreen`), así que este widget, su motor
  /// y su superficie siguen montados: ni push a `/player` ni segundo audio.
  void _toggleFullscreen() {
    widget.onExpand?.call();
  }

  /// Vuelve al último segmento del directo (borde en vivo). Solo tiene sentido
  /// cuando la playlist guarda segmentos detrás (DVR).
  void _goToLiveEdge() {
    if (!widget.isLive || !widget.liveCanSeek) return;
    final active = ref.read(activePlayerProvider);
    Duration? target;
    if (_duration > const Duration(seconds: 3)) {
      target = _duration - const Duration(seconds: 1);
    } else if (_bufferedDuration > Duration.zero) {
      target = _bufferedDuration;
    }
    if (target == null) return;
    _performSeek(active, target);
  }

  /// Cápsula LIVE del directo. Es un botón solo si se puede retroceder; si el
  /// directo vive en el borde, es un indicador estático (no hay "último
  /// segmento" al que volver).
  Widget _buildLiveCapsule() {
    final Widget content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.30),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.12),
          width: 0.5,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: const BoxDecoration(
              color: Color(0xFFE53935),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          const Text(
            'EN VIVO',
            style: TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
              shadows: [
                Shadow(offset: Offset(0, 0), blurRadius: 2, color: Colors.black54),
              ],
            ),
          ),
        ],
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: widget.liveCanSeek
            ? InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: _goToLiveEdge,
                child: content,
              )
            : content,
      ),
    );
  }

  void _startHideTimer() {
    _hideControlsTimer?.cancel();
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isPlaying) {
        setState(() => _showControls = false);
        _syncExoTickRate();
      }
    });
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    _syncExoTickRate();
    if (_showControls) _startHideTimer();
  }

  /// Tick del motor según lo que se vea: 4 Hz con controles (timeline fluido),
  /// 1 Hz con la pantalla limpia (nada que refrescar y menos CPU/GPU despierta).
  void _syncExoTickRate() {
    final mobile_exo.AurisExoPlayer? exo = _exoPlayer;
    // Antes del primer `open()` el motor nativo aún no existe y el canal
    // devolvería NO_ENGINE: se deja el valor por defecto (1000 ms).
    if (!_isExoEngine || exo == null || !exo.isCreated) return;
    final int ms = _showControls ? 250 : 1000;
    if (ms == _lastTickMs) return;
    _lastTickMs = ms;
    unawaited(exo.setTickMs(ms));
  }

  /// Puente al motor activo: los controles de la UI deben hablar con el motor
  /// que realmente pinta y suena (ExoPlayer con PLAYER_ENGINE=exo) y no con el
  /// Player de media_kit, que en ese modo no reproduce nada.
  bool get _isExoEngine =>
      mobile_exo.ExoPlayerConfig.useExoPlayer && _exoPlayer != null;

  double get _engineRate => _isExoEngine
      ? (_exoPlayer?.state.rate ?? 1.0)
      : (ref.read(activePlayerProvider).player?.state.rate ?? 1.0);

  void _engineSeek(Duration target) {
    if (_isExoEngine) {
      unawaited(_exoPlayer!.seek(target));
    } else {
      ref.read(activePlayerProvider).player?.seek(target);
    }
  }

  void _enginePlay() {
    if (_isExoEngine) {
      unawaited(_exoPlayer!.play());
    } else {
      ref.read(activePlayerProvider).player?.play();
    }
  }

  void _enginePause() {
    if (_isExoEngine) {
      unawaited(_exoPlayer!.pause());
    } else {
      ref.read(activePlayerProvider).player?.pause();
    }
  }

  void _engineSetRate(double rate) {
    if (_isExoEngine) {
      unawaited(_exoPlayer!.setRate(rate));
    } else {
      ref.read(activePlayerProvider).player?.setRate(rate);
    }
  }

  void _skipOpEd() {
    final active = ref.read(activePlayerProvider);
    // El salto debe partir de la posición del motor activo: en exo `active`
    // (media_kit) no reproduce y reportaría 0.
    final Duration current = _isExoEngine
        ? (_exoPlayer?.state.position ?? _position)
        : (active.player?.state.position ?? _position);
    final Duration engineDuration = _isExoEngine
        ? (_exoPlayer?.state.duration ?? _duration)
        : (active.player?.state.duration ?? _duration);
    final target = current + const Duration(seconds: 85);
    _engineSeek(target);
    _startHideTimer();
    _updateHistory(target.inMilliseconds, engineDuration.inMilliseconds);
  }

  /// Volumen del motor 0..200. >100 es el boost: solo en fullscreen y sin
  /// tocar el volumen del sistema (exo usa LoudnessEnhancer; media_kit el
  /// propio volumen del motor).
  void _applyEngineVolume(double percent, {bool notify = true}) {
    final double value = percent.clamp(0.0, 200.0);
    if (notify && mounted) {
      setState(() => _playerVolume = value);
    } else {
      _playerVolume = value;
    }
    if (_isExoEngine) {
      final exo = _exoPlayer;
      if (exo == null) return;
      if (value > 100) {
        unawaited(exo.setVolume(1.0));
        unawaited(exo.setBoost(
          true,
          gainMb: (((value - 100) / 100) * 600).round(),
        ));
      } else {
        unawaited(exo.setBoost(false));
        unawaited(exo.setVolume(value / 100));
      }
    } else {
      ref.read(activePlayerProvider).player?.setVolume(value);
    }
  }

  List<QualityOption> get _currentQualities {
    // Live: las variantes que el resolvedor extrajo del manifiesto maestro.
    if (widget.isLive && widget.liveVariants.isNotEmpty) {
      return widget.liveVariants;
    }
    final active = ref.read(activePlayerProvider);
    final tracks = active.availableTracks;
    final idx = active.selectedTrackIndex;
    final track =
        tracks.isNotEmpty ? tracks[idx < tracks.length ? idx : 0] : null;

    // Variantes que el propio extractor adjuntó a la pista (SSE).
    if (track != null && track.qualities.isNotEmpty) return track.qualities;

    // Master del stream que se está reproduciendo: se parsea AUNQUE la sesión
    // no tenga tracks. El embedded de Web hace lo mismo en
    // `_parseHlsVariantsIfNeeded`, por eso allí Calidad nunca sale vacía.
    final String targetUrl =
        (track != null && track.url.isNotEmpty) ? track.url : _lastOpenedUrl;
    if (targetUrl.isNotEmpty) {
      _parsePlayingMaster(
        targetUrl,
        (track != null && track.headers.isNotEmpty)
            ? track.headers
            : _lastOpenedHeaders,
      );
    }
    if (_parsedMasterQualities.isNotEmpty) return _parsedMasterQualities;

    // Sin master multibitrate: en ExoPlayer quedan las variantes que el
    // propio motor nativo reporta para la pista en curso.
    if (_isExoEngine) {
      final exoTracks = (_exoPlayer?.state.videoTracks ?? const [])
          .where((v) => v.height > 0)
          .toList()
        ..sort((a, b) => b.height.compareTo(a.height));
      if (exoTracks.length > 1) {
        final seen = <int>{};
        return [
          for (final v in exoTracks)
            if (seen.add(v.height))
              QualityOption(
                key: 'exo_${v.groupId}_${v.index}',
                label: '${v.height}p',
                url: targetUrl,
                headers: (track != null && track.headers.isNotEmpty)
                    ? track.headers
                    : _lastOpenedHeaders,
                bandwidth: v.bitrate > 0 ? v.bitrate : null,
              ),
        ];
      }
    }
    return const <QualityOption>[];
  }

  /// Descubre las variantes del manifiesto maestro del stream en reproducción.
  ///
  /// No depende de `activePlayerProvider.availableTracks`: si el extract
  /// emitió un solo evento y `play()` limpió las pistas, el menú de Calidad
  /// sigue poblándose con el master real (mismo criterio que
  /// `CleanEmbeddedPlayer._loadSource` en Web). El resultado se publica en el
  /// [ValueNotifier] para que el tile se repinta solo si el parse termina
  /// con el panel de ajustes abierto.
  void _parsePlayingMaster(String url, Map<String, String> headers) {
    if (url.isEmpty || !url.toLowerCase().contains('.m3u8')) return;
    if (_parsedMasterUrl == url) return;
    _parsedMasterUrl = url;
    HlsMasterQualityParser.parse(url, headers: headers).then((parsed) {
      if (!mounted || parsed.isEmpty || _parsedMasterUrl != url) return;
      _parsedMasterQualities = parsed;
    });
  }

  void _openQualitySheet() {
    final active = ref.read(activePlayerProvider);
    final tracks = active.availableTracks;
    final idx = active.selectedTrackIndex;
    final track = tracks.isNotEmpty ? tracks[idx < tracks.length ? idx : 0] : null;
    final options = _currentQualities;
    // "Automática" reabre el maestro (de la pista en curso o el que resolvió
    // el extract): si se usara _lastOpenedUrl, tras elegir 1080p se reabriría
    // la propia variante y "Automática" no surtiría efecto. Es lo que hace el
    // embedded de Web con `_masterStreamUrl`.
    final baseUrl = track?.url ??
        (_resolvedStreamUrl.isNotEmpty ? _resolvedStreamUrl : _lastOpenedUrl);
    final baseHeaders = track?.headers ?? _lastOpenedHeaders;
    PlayerSheets.show(
      context,
      title: 'Calidad de video',
      leading: PlayerSheetOption(
        title: 'Automático',
        subtitle: 'Mejor calidad disponible',
        icon: AurisIcons.hd,
        isCurrent: _currentQualityLabel == 'auto',
        onTap: () => _applyQualityStream(baseUrl, baseHeaders, 'auto'),
      ),
      options: options
          .map((q) => PlayerSheetOption(
                title: q.label.isNotEmpty ? q.label : q.key,
                subtitle: q.bandwidth != null
                    ? '${(q.bandwidth! / 1000).round()} Kbps'
                    : q.key,
                icon: AurisIcons.hd,
                isCurrent: _currentQualityLabel == q.key,
                onTap: () => _applyQualityStream(
                  q.url,
                  q.headers.isNotEmpty ? q.headers : _lastOpenedHeaders,
                  q.key,
                ),
              ))
          .toList(),
    );
  }

  /// Cambia de calidad reabriendo el motor en la posición actual. No re-extrae
  /// la fuente ni navega: el mismo player sigue montado.
  void _applyQualityStream(
    String url,
    Map<String, String> headers,
    String key,
  ) {
    if (url.isEmpty) return;
    _lastOpenedUrl = url;
    _lastOpenedHeaders = headers;
    setState(() => _currentQualityLabel = key);
    if (_isExoEngine) {
      final exo = _exoPlayer;
      if (exo == null) return;
      unawaited(exo.open(
        url,
        headers: headers,
        // En Live la posición del DVR no se traslada entre calidades: se
        // reabre en el borde en vivo.
        startAt: widget.isLive ? Duration.zero : exo.state.position,
        autoplay: true,
      ).then((_) {
        _lastTickMs = 0;
        _syncExoTickRate();
      }));
      // Reaplica volumen/boost por si el motor se recreó al reabrir.
      _applyEngineVolume(_playerVolume, notify: false);
      return;
    }
    final player = ref.read(activePlayerProvider).player;
    if (player == null) return;
    final pos = widget.isLive ? Duration.zero : player.state.position;
    unawaited(() async {
      await player.open(Media(url, httpHeaders: headers));
      if (pos > Duration.zero) await player.seek(pos);
      _applyEngineVolume(_playerVolume, notify: false);
    }());
  }

  void _openAudioSheet() {
    final tracks =
        _exoPlayer?.state.audioTracks ?? const <mobile_exo.ExoPlayerTrack>[];
    if (tracks.isEmpty) return;
    PlayerSheets.show(
      context,
      title: 'Audio',
      options: tracks
          .map((t) => PlayerSheetOption(
                title: t.displayLabel,
                subtitle: [t.language.toUpperCase(), t.codec]
                    .where((e) => e.isNotEmpty)
                    .join(' · '),
                icon: AurisIcons.volumeHigh,
                isCurrent: t.selected,
                onTap: () => unawaited(_exoPlayer!.selectAudioTrack(t)),
              ))
          .toList(),
    );
  }

  void _openSubtitleSheet() {
    final state = _exoPlayer?.state;
    final tracks =
        state?.subtitleTracks ?? const <mobile_exo.ExoPlayerTrack>[];
    PlayerSheets.show(
      context,
      title: 'Subtítulos',
      leading: PlayerSheetOption(
        title: 'Desactivados',
        subtitle: 'Sin subtítulos',
        icon: AurisIcons.subtitles,
        isCurrent: state?.selectedSubtitle == null,
        onTap: () => unawaited(_exoPlayer!.disableSubtitles()),
      ),
      options: tracks
          .map((t) => PlayerSheetOption(
                title: t.displayLabel,
                subtitle: [t.language.toUpperCase(), t.codec]
                    .where((e) => e.isNotEmpty)
                    .join(' · '),
                icon: AurisIcons.subtitles,
                isCurrent: t.selected,
                onTap: () => unawaited(_exoPlayer!.selectSubtitleTrack(t)),
              ))
          .toList(),
    );
  }

  void _openServerSheet() {
    final active = ref.read(activePlayerProvider);
    if (active.availableSources.isEmpty) return;
    // Un servidor puede aparecer varias veces (una por calidad/idioma): se
    // muestra una entrada por nombre y se usa la primera opción.
    final Map<String, SearchResult> servers = <String, SearchResult>{};
    for (final s in active.availableSources) {
      servers.putIfAbsent(simplifySourceName(s.source), () => s);
    }
    final current = simplifySourceName(widget.source);
    final names = servers.keys.toList()
      ..sort((a, b) => sourceDisplayRank(a).compareTo(sourceDisplayRank(b)));
    PlayerSheets.show(
      context,
      title: 'Servidores',
      options: names
          .map((name) => PlayerSheetOption(
                title: name,
                subtitle: servers[name]!.quality.isNotEmpty
                    ? servers[name]!.quality.toUpperCase()
                    : 'Disponible',
                icon: AurisIcons.server,
                isCurrent: name == current,
                onTap: () => widget.onServerSelected?.call(servers[name]!),
              ))
          .toList(),
    );
  }

  void _openLanguageSheet() {
    final active = ref.read(activePlayerProvider);
    final tracks = active.availableTracks;
    if (tracks.isEmpty) return;

    PlayerSheets.show(
      context,
      title: 'Idioma / Streams SSE',
      options: tracks
          .map((t) => PlayerSheetOption(
                title: t.label.isNotEmpty ? t.label : widget.source,
                subtitle: t.quality.isNotEmpty ? 'Versión: ${t.quality.toUpperCase()}' : 'Stream directo',
                icon: AurisIcons.language,
                isCurrent: t.url == _lastOpenedUrl || t.url == widget.sourceUrl,
                onTap: () => _applyQualityStream(t.url, t.headers, t.quality.isNotEmpty ? t.quality : 'auto'),
              ))
          .toList(),
    );
  }

  void _openEpisodesSheet() {
    final episodes = widget.episodes.isNotEmpty
        ? widget.episodes
        : ref.read(activePlayerProvider).availableEpisodes;
    if (episodes.isEmpty) return;
    final int current = int.tryParse(widget.episode ?? '') ?? -1;
    PlayerSheets.show(
      context,
      title: 'Episodios',
      options: episodes
          .map((ep) => PlayerSheetOption(
                title: 'E${ep.number}'
                    '${(ep.title != null && ep.title!.isNotEmpty) ? ' · ${ep.title}' : ''}',
                subtitle: ep.duration ??
                    (ep.runtime != null ? '${ep.runtime} min' : ''),
                icon: AurisIcons.episodes,
                isCurrent: ep.number == current,
                onTap: () => widget.onEpisodeSelected?.call(ep),
              ))
          .toList(),
    );
  }

  Widget _settingsTile(
    BuildContext sheetContext, {
    required String icon,
    required String title,
    required String trailing,
    required VoidCallback onTap,
  }) {
    return ListTile(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      leading: AurisIcon(icon, color: Colors.white, size: 22),
      title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 15)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(trailing, style: const TextStyle(color: Colors.white54, fontSize: 13)),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right, color: Colors.white54, size: 18),
        ],
      ),
      onTap: () {
        Navigator.pop(sheetContext);
        // Dejar que la hoja de ajustes cierre antes de abrir la siguiente.
        Future.microtask(onTap);
      },
    );
  }

  Future<void> _cargarEpisodioHlsSeguro(String urlStream, Map<String, String> headers) async {
    try {
      final notifier = ref.read(activePlayerProvider.notifier);
      final bool isExo = mobile_exo.ExoPlayerConfig.useExoPlayer;
      // Con ExoPlayer el motor que suena es el Kotlin: crear (y abrir) el
      // Player de media_kit reproduciría el stream por mpv en paralelo, con el
      // audio saliendo del motor equivocado y el vídeo nunca pintado.
      if (!isExo) notifier.initPlayerIfNeeded();

      final String seriesTitle = widget.title ?? widget.metadataTitle ?? widget.contentId;
      final hist = ref.read(playbackHistoryStateProvider.notifier).getProgress(
        seriesTitle,
        widget.season ?? 1,
        widget.episode ?? '1',
      );
      // Directos y tráilers arrancan siempre en vivo/desde cero: no heredan la
      // posición guardada de una sesión anterior.
      final bool canResume = !widget.isLive && widget.episode != 'Trailer';
      final int resumeMs = !canResume
          ? 0
          : (widget.startPosition ?? (hist?.positionInMilliseconds ?? 0));
      final bool shouldResume = resumeMs > 3000 && !(hist?.isCompleted ?? false);

      // Bug 1 fix: guardamos la posición pendiente ANTES de llamar a play().
      // Los listeners en _setupPlayerListeners() aplicarán el seek en cuanto
      // el demuxer reporte duration > 0 (pipeline lista). Así nunca se hace
      // un seek a ciegas sobre un pipeline sin inicializar.
      if (shouldResume) {
        _pendingResumeMs = resumeMs;
        _resumeApplied = false;
      } else {
        _pendingResumeMs = 0;
        _resumeApplied = true; // nada que aplicar
      }

      // Inyección automática de cabeceras de seguridad Referer / User-Agent para Streamtape, Voe, etc.
      final Map<String, String> effectiveHeaders = Map.from(headers);
      if (urlStream.contains('streamtape.com')) {
        effectiveHeaders['Referer'] = 'https://streamtape.com/';
        effectiveHeaders['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
      } else if (urlStream.contains('voe.sx')) {
        effectiveHeaders['Referer'] = 'https://voe.sx/';
        effectiveHeaders['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
      } else if (urlStream.contains('animethemes.moe') && !effectiveHeaders.containsKey('Referer')) {
        effectiveHeaders['Referer'] = 'https://animethemes.moe/';
      }

      // La sesión (historial, fuentes, remote) se registra igual; el motor que
      // abre el stream lo elige la bandera PLAYER_ENGINE.
      await notifier.play(
        item: MediaItem(
          id: seriesTitle,
          title: seriesTitle,
          posterUrl: widget.posterUrl ?? widget.bannerUrl ?? '',
          bannerUrl: widget.bannerUrl,
          detailUrl: widget.sourceUrl,
          type: widget.category == 'movie' ? MediaType.movie : MediaType.series,
        ),
        url: urlStream,
        episode: widget.episode ?? '1',
        season: widget.season ?? 1,
        source: widget.source,
        episodeTitle: _resolvedEpTitle ?? widget.episodeTitle,
        headers: effectiveHeaders,
        // ExoPlayer: el stream lo abre el motor nativo justo abajo; media_kit
        // no debe tocarlo.
        triggerOpen: !isExo,
        createPlayer: !isExo,
      );

      _lastOpenedHeaders = effectiveHeaders;

      if (isExo) {
        _exoPlayer ??= mobile_exo.AurisExoPlayer();
        _lastTickMs = 0;
        // Listeners antes de `open()`: el motor nativo emite su primer estado
        // (playing/buffering) en cuanto prepara el medio y no se puede perder.
        _setupPlayerListeners();
        await _exoPlayer!.open(
          urlStream,
          headers: effectiveHeaders,
          startAt: Duration(milliseconds: shouldResume ? resumeMs : 0),
          autoplay: true,
        );
        _resumeApplied = true; // el nativo ya arrancó en la posición pedida
        // El motor acaba de crearse: reaplica el ritmo que toca (250 ms con
        // controles en pantalla; 1000 ms si están ocultos).
        _lastTickMs = 0;
        _syncExoTickRate();
        return;
      }

      _setupPlayerListeners();

      // Ya no llamamos seek aquí; lo hace _setupPlayerListeners cuando el
      // stream de duration/position emite su primer valor real.
    } catch (e) {
      debugPrint('[WatchScreen] Error al cargar HLS seguro: $e');
    }
  }

  void _updateHistory(int posMs, int durMs) {
    if (widget.isLive || widget.episode == 'Trailer' || posMs <= 0 || durMs <= 0) {
      return;
    }
    final String seriesTitle = widget.title ?? widget.metadataTitle ?? widget.contentId;
    // Leer todas las fuentes activas descubiertas por ContentScreen para este título.
    // Así el historial preserva la lista completa y "Continuar Viendo" puede
    // reconstruir todos los source pills sin perder ninguna URL canónica.
    final List<SearchResult> allSources = ref.read(activeContentSourcesProvider);

    // [Continuar Viendo] Guardar el thumb del EPISODIO en curso, no el hero
    // del detalle: la tarjeta se sirve de bannerUrl ?? posterUrl y, sin esta
    // resolución, Movil persistía el póster del detalle (en retrato el hero
    // es el póster vertical 1000×1500). Misma cadena que TV (player_screen:
    // "episodeThumb ?? widget.bannerUrl") y Web (content_screen: "bannerUrl:
    // episodeThumb"), resuelta con el helper público de Core.
    final List<EpisodeInfo> eps = widget.episodes.isNotEmpty
        ? widget.episodes
        : ref.read(activePlayerProvider).availableEpisodes;
    final String? episodeThumb = ref
        .read(activePlayerProvider.notifier)
        .episodeThumbnail(widget.episode, eps);

    ref.read(playbackHistoryStateProvider.notifier).updatePosition(
      contentId: seriesTitle,
      season: widget.season,
      episode: widget.episode,
      positionMs: posMs,
      durationMs: durMs,
      title: seriesTitle,
      posterUrl: widget.posterUrl,
      // Thumb del episodio si la lista lo sabe; si no (película/OP/ED o
      // lista aún sin cargar), el hero recibido en la ruta.
      bannerUrl: episodeThumb ?? widget.bannerUrl,
      category: widget.category,
      source: widget.source,
      url: widget.sourceUrl,
      episodeTitle: _resolvedEpTitle ?? widget.episodeTitle,
      alternativeSources: allSources.isNotEmpty ? allSources : null,
    );
  }



  String _formatDuration(Duration d, {bool includeHours = false}) {
    final int hours = d.inHours;
    final int minutes = d.inMinutes % 60;
    final int seconds = d.inSeconds % 60;
    if (includeHours || hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    } else {
      return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
  }

  String get _formattedTimeString {
    final bool showHours = _duration.inHours > 0;
    return '${_formatDuration(_position, includeHours: showHours)} / ${_formatDuration(_duration, includeHours: showHours)}';
  }

  void _rewind10() {
    final active = ref.read(activePlayerProvider);
    final target = _position - const Duration(seconds: 10);
    final clamped = target < Duration.zero ? Duration.zero : target;
    _performSeek(active, clamped);
  }

  void _fastForward10() {
    final active = ref.read(activePlayerProvider);
    final target = _position + const Duration(seconds: 10);
    final maxDur = _duration > Duration.zero ? _duration : const Duration(hours: 10);
    final clamped = target > maxDur ? maxDur : target;
    _performSeek(active, clamped);
  }

  /// Bug 2 fix: seek robusto compartido por slider, +10/-10 y drag.
  /// - Actualiza la UI de forma optimista.
  /// - Activa _isSeeking para silenciar el spinner de buffering durante el seek.
  /// - Arranca un timeout de seguridad de 2.5 s por si el stream de position
  ///   no llega (HLS: algunos segments tardan más).
  void _performSeek(dynamic active, Duration target) {
    setState(() {
      _position = target;
      _isSeeking = true;
      _isBuffering = false; // no mostrar spinner mientras esperamos
    });
    _engineSeek(target);
    _seekTimeoutTimer?.cancel();
    _seekTimeoutTimer = Timer(const Duration(milliseconds: 2500), () {
      if (mounted) setState(() { _isSeeking = false; _isBuffering = false; });
    });
    _startHideTimer();
  }

  void _showSettingsSheet() {
    final String currentSpeedLabel = '${_engineRate}x';

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (bottomSheetContext) {
        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xE61C1C1C), // rgba(28, 28, 28, 0.90) - YouTube Popup
                borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.12), width: 0.5),
                ),
              ),
              child: Consumer(
                builder: (context, consumerRef, _) {
                  // Observar el provider para que el sheet se reconstruya cuando
                  // lleguen los tracks SSE o el discovery HLS rellene las
                  // qualities del track (en Web el panel es igual de reactivo).
                  final sheetActive = consumerRef.watch(activePlayerProvider);
                  final sheetTracks = sheetActive.availableTracks;
                  final sheetCurrentTrack = sheetTracks.where(
                    (t) => t.url == _lastOpenedUrl || t.url == widget.sourceUrl,
                  ).firstOrNull;
                  final String sheetTrailingLang = sheetCurrentTrack != null
                      ? '${sheetCurrentTrack.label.isNotEmpty ? sheetCurrentTrack.label : widget.source}${sheetCurrentTrack.quality.isNotEmpty ? ' - ${sheetCurrentTrack.quality.toUpperCase()}' : ''}'
                      : (widget.source.isNotEmpty ? widget.source : 'Automático');

                return StatefulBuilder(
                builder: (context, setSheetState) {
                  return SafeArea(
                    // Con calidad/audio/subs/servidores/episodios/volumen la
                    // hoja crece: en landscape debe poder desplazarse.
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(context).size.height * 0.85,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(
                            vertical: 12, horizontal: 8),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                          // Top Pill Handle (YouTube Style)
                          Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: Colors.white24,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(height: 14),
                          const Text(
                            'Ajustes de Reproducción',
                            style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 10),

                          // 1. Velocidad de Reproducción (YouTube Speed Icon).
                          // En Live no se ofrece cambiar la velocidad.
                          if (!widget.isLive)
                          ListTile(
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            leading: AurisIcon(AurisIcons.playbackSpeed, color: Colors.white, size: 22),
                            title: const Text('Velocidad de reproducción', style: TextStyle(color: Colors.white, fontSize: 15)),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(currentSpeedLabel, style: const TextStyle(color: Colors.white54, fontSize: 13)),
                                const SizedBox(width: 4),
                                const Icon(Icons.chevron_right, color: Colors.white54, size: 18),
                              ],
                            ),
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              _showSpeedSheet();
                            },
                          ),

                          // Calidad de video: mismo criterio que en Web
                          // (`if (_discoveredQualities.isNotEmpty)`), solo se
                          // pinta cuando hay lista real que ofrecer. El
                          // ValueListenableBuilder la repinta sola si el parse
                          // del master termina con el panel abierto.
                          ValueListenableBuilder<List<QualityOption>>(
                            valueListenable: _parsedMasterQualitiesNotifier,
                            builder: (_, __, ___) {
                              final opts = _currentQualities;
                              if (opts.isEmpty) {
                                return const SizedBox.shrink();
                              }
                              return _settingsTile(
                                bottomSheetContext,
                                icon: AurisIcons.hd,
                                title: 'Calidad',
                                trailing: _currentQualityLabel == 'auto'
                                    ? 'Auto'
                                    : _currentQualityLabel,
                                onTap: _openQualitySheet,
                              );
                            },
                          ),


                          if (_isExoEngine &&
                              (_exoPlayer?.state.subtitleTracks.isNotEmpty ?? false))
                            _settingsTile(
                              bottomSheetContext,
                              icon: AurisIcons.subtitles,
                              title: 'Subtítulos',
                              trailing: _exoPlayer?.state.selectedSubtitle?.displayLabel ??
                                  'Desactivados',
                              onTap: _openSubtitleSheet,
                            ),

                          // Idioma / Tracks streams de WebWatch SSE con quality (ej. SUB-ES, LAT, etc.)
                          if (sheetTracks.isNotEmpty)
                            _settingsTile(
                              bottomSheetContext,
                              icon: AurisIcons.language,
                              title: 'Idioma',
                              trailing: sheetTrailingLang,
                              onTap: _openLanguageSheet,
                            ),

                          // Servidores y episodios: la sesión ya los tiene cargados.
                          if (ref
                              .read(activePlayerProvider)
                              .availableSources
                              .isNotEmpty)
                            _settingsTile(
                              bottomSheetContext,
                              icon: AurisIcons.server,
                              title: 'Servidores',
                              trailing: simplifySourceName(widget.source),
                              onTap: _openServerSheet,
                            ),
                          if (widget.episodes.isNotEmpty ||
                              ref
                                  .read(activePlayerProvider)
                                  .availableEpisodes
                                  .isNotEmpty)
                            _settingsTile(
                              bottomSheetContext,
                              icon: AurisIcons.episodes,
                              title: 'Episodios',
                              trailing: 'E${widget.episode ?? '1'}',
                              onTap: _openEpisodesSheet,
                            ),

                          // Volumen del motor, con boost 200% SOLO en fullscreen
                          // (el embed normal sigue usando el volumen del sistema).
                          if (widget.isFullscreen)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      AurisIcon(AurisIcons.volumeHigh,
                                          color: Colors.white, size: 22),
                                      const SizedBox(width: 16),
                                      const Expanded(
                                        child: Text('Volumen',
                                            style: TextStyle(
                                                color: Colors.white,
                                                fontSize: 15)),
                                      ),
                                      Text(
                                        '${_playerVolume.round()}%'
                                        '${_playerVolume > 100 ? ' · Boost' : ''}',
                                        style: TextStyle(
                                          color: _playerVolume > 100
                                              ? AurisPalette.brand
                                              : Colors.white54,
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                  Slider(
                                    value: _playerVolume,
                                    min: 0,
                                    max: 200,
                                    divisions: 40,
                                    activeColor: AurisPalette.brand,
                                    label: '${_playerVolume.round()}%',
                                    onChanged: (value) {
                                      _applyEngineVolume(value);
                                      setSheetState(() {});
                                    },
                                  ),
                                ],
                              ),
                            ),

                          // 2. Modo Ambiente (YouTube Ambient Mode Icon)
                          SwitchListTile(
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            secondary: AurisIcon(AurisIcons.ambientMode, color: Colors.white, size: 22),
                            title: const Text('Modo ambiente', style: TextStyle(color: Colors.white, fontSize: 15)),
                            activeThumbColor: AurisPalette.brand,
                            activeTrackColor: AurisPalette.brand.withValues(alpha: 0.5),
                            value: ref.watch(settingsProvider.select((s) => s.ambientModeEnabled)),
                            onChanged: (val) {
                              setSheetState(() {});
                              ref.read(settingsProvider.notifier).setAmbientModeEnabled(val);
                            },
                          ),

                          // 3. Temporizador de Apagado (YouTube Sleep Timer Icon)
                          ListTile(
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            leading: AurisIcon(AurisIcons.sleepTimer, color: Colors.white, size: 22),
                            title: const Text('Temporizador de apagado', style: TextStyle(color: Colors.white, fontSize: 15)),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _sleepTimerMinutes > 0 ? '${_sleepTimerMinutes}m' : 'Desactivado',
                                  style: const TextStyle(color: Colors.white54, fontSize: 13),
                                ),
                                const SizedBox(width: 4),
                                const Icon(Icons.chevron_right, color: Colors.white54, size: 18),
                              ],
                            ),
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              _showSleepTimerSheet();
                            },
                          ),

                          const Divider(color: Colors.white12, height: 1),
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 10, horizontal: 16),
                            child: Text(
                              'AurisTV Player Engine',
                              style: TextStyle(color: Colors.white38, fontSize: 12),
                              textAlign: TextAlign.center,
                            ),
                          ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  void _showSpeedSheet() {
    final presetRows = [
      [0.25, 0.5, 0.75, 1.0, 1.25],
      [1.5, 1.75, 2.0, 2.5, 3.0],
    ];

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) {
        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xE61C1C1C),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.12), width: 0.5),
                ),
              ),
              child: StatefulBuilder(
                builder: (context, setSpeedState) {
                  final double currentRate = _engineRate;
                  return SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: Colors.white24,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              AurisIcon(AurisIcons.playbackSpeed, color: Colors.white, size: 20),
                              const SizedBox(width: 8),
                              const Text(
                                'x',
                                style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          ...presetRows.map((row) {
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                children: row.map((r) {
                                  final bool isSel = (currentRate - r).abs() < 0.01;
                                  return InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () {
                                      _engineSetRate(r);
                                      setSpeedState(() {});
                                      setState(() {});
                                      Navigator.pop(context);
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                      decoration: BoxDecoration(
                                        color: isSel ? AurisPalette.brand : Colors.white.withValues(alpha: 0.08),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        'x',
                                        style: TextStyle(
                                          color: isSel ? Colors.white : Colors.white,
                                          fontWeight: isSel ? FontWeight.bold : FontWeight.normal,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                            );
                          }),
                          const SizedBox(height: 8),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  void _showSleepTimerSheet() {
    final options = [
      {'minutes': 0, 'label': 'Desactivado'},
      {'minutes': 15, 'label': '15 minutos'},
      {'minutes': 30, 'label': '30 minutos'},
      {'minutes': 45, 'label': '45 minutos'},
      {'minutes': 60, 'label': '60 minutos'},
    ];

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) {
        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xE61C1C1C),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.12), width: 0.5),
                ),
              ),
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(height: 14),
                      const Text('Temporizador de Apagado', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 10),
                      ...options.map((opt) {
                        final int mins = opt['minutes'] as int;
                        final String label = opt['label'] as String;
                        final bool isSelected = _sleepTimerMinutes == mins;

                        return ListTile(
                          leading: SizedBox(
                            width: 24,
                            child: isSelected ? const Icon(Icons.check, color: AurisPalette.brand, size: 20) : null,
                          ),
                          title: Text(label, style: TextStyle(color: Colors.white, fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                          onTap: () {
                            _sleepTimer?.cancel();
                            setState(() => _sleepTimerMinutes = mins);
                            if (mins > 0) {
                              _sleepTimer = Timer(Duration(minutes: mins), () {
                                _enginePause();
                                if (mounted) setState(() => _sleepTimerMinutes = 0);
                              });
                            }
                            Navigator.pop(context);
                          },
                        );
                      }),
                      const SizedBox(height: 8),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
  Widget _buildEmbeddedPlayer() {
    final active = ref.watch(activePlayerProvider);
    final bool isTheme = widget.source == 'Themes' ||
        widget.source == 'YouTube' ||
        widget.sourceUrl.contains('animethemes.moe');
    final String currentSourceLower = (widget.source.toLowerCase()) + (widget.serverName?.toLowerCase() ?? '');
    final bool isZillaHls = currentSourceLower.contains('zilla') &&
        ((active.url ?? '').contains('.m3u8') || (active.url ?? '').contains('/hls/'));

    final bool useSurface = VideoSurfaceConfig.nativeAndroidSurface &&
        isZillaHls &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android;

    final controller =
        useSurface ? null : (active.controller ?? _fallbackControllerFor(active.player));

    final bool isInitialLoading = !_hasLoadedFirstFrame;

    return GestureDetector(
      // Con ExoPlayer el vídeo es una PlatformView con hit-test transparente:
      // sin un área propia, ninguno de los hijos del Stack recibe el toque y el
      // `deferToChild` por defecto deja el player sin controles (tap y 2X mudos).
      behavior: HitTestBehavior.opaque,
      onTap: () {
        debugPrint('Embedded player tap received');
        if (!isInitialLoading) {
          _toggleControls();
        }
      },
      onLongPressStart: (_) {
        // En Live no se ofrece el 2X al mantener pulsado.
        if (isInitialLoading || widget.isLive) return;
        final mpvPlayer = ref.read(activePlayerProvider).player;
        if (!_isExoEngine && mpvPlayer == null) return;

        _wasPlayingBeforeLongPress = _isExoEngine
            ? (_exoPlayer?.state.playing ?? false)
            : mpvPlayer!.state.playing;
        _normalPlaybackRate = _engineRate;
        _engineSetRate(2.0);
        if (!_wasPlayingBeforeLongPress) {
          _enginePlay();
        }
        setState(() {
          _isLongPressSpeedActive = true;
          _showControls = false;
        });
        _syncExoTickRate();
        HapticFeedback.heavyImpact();
      },
      onLongPressEnd: (_) {
        if (!_isLongPressSpeedActive) return;
        _engineSetRate(_normalPlaybackRate);
        if (!_wasPlayingBeforeLongPress) {
          _enginePause();
        }
        setState(() {
          _isLongPressSpeedActive = false;
        });
      },
      onLongPressCancel: () {
        if (!_isLongPressSpeedActive) return;
        _engineSetRate(_normalPlaybackRate);
        if (!_wasPlayingBeforeLongPress) {
          _enginePause();
        }
        setState(() {
          _isLongPressSpeedActive = false;
        });
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Capa de Video real: SurfaceView exclusivo para ZILLA HLS, Textura para todo lo demás
          if (mobile_exo.ExoPlayerConfig.useExoPlayer && _exoPlayer != null)
            // Fondo negro del letterbox, igual que `Video(fill: Colors.black)`
            // de media_kit: sin él las barras 16:9 dejan ver el halo del modo
            // ambiente (o el fondo de la página) detrás del vídeo.
            ColoredBox(
              color: Colors.black,
              child: RepaintBoundary(
                child: FittedExoVideoSurface(
                  player: _exoPlayer!,
                  fit: BoxFit.contain,
                ),
              ),
            )
          else if (useSurface && active.player != null)
            RepaintBoundary(

              child: FittedMobileVideoSurface(
                player: active.player!,
                onSurface: (viewId, wid, width, height) {
                  unawaited(NativeVideoSurfaceBinder.attach(
                    player: active.player!,
                    viewId: viewId,
                    wid: wid,
                    width: width,
                    height: height,
                  ));
                },
                onSurfaceDestroyed: (viewId, wid) {
                  unawaited(NativeVideoSurfaceBinder.detach(
                    active.player!,
                    viewId: viewId,
                    wid: wid,
                  ));
                },
              ),
            )
          else if (controller != null)
            RepaintBoundary(

              child: Video(
                controller: controller,
                controls: NoVideoControls,
                fit: BoxFit.contain,
              ),
            )
          else
            Container(color: Colors.black),

          // Subtítulos emitidos por el motor (pista de texto activa).
          if (_cueText.isNotEmpty)
            Positioned(
              left: 24,
              right: 24,
              bottom: widget.isFullscreen ? 96 : 56,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      _cueText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        shadows: [
                          Shadow(
                            offset: Offset(0, 1),
                            blurRadius: 3,
                            color: Colors.black87,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // 1. Fase de Carga Inicial Única (Spinner sobre el video)
          if (isInitialLoading)
            const Center(
              child: CircularProgressIndicator(color: AurisPalette.brand),
            ),

          // 2. Cápsula Indicadora de Velocidad 2X al mantener pulsado (no en Live)
          if (_isLongPressSpeedActive && !widget.isLive)
            Positioned(
              top: 14,
              left: 0,
              right: 0,
              child: Center(
                child: IgnorePointer(
                  child: _buildSpeedIndicator(),
                ),
              ),
            ),

          // 3. Overlay de Controles (Disponible cuando el primer frame ya cargó)
          AnimatedOpacity(
            opacity: (_showControls && !isInitialLoading && !(_showEpisodeCardsRow && widget.isFullscreen)) ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 200),
            child: IgnorePointer(
              ignoring: !(_showControls && !isInitialLoading),
              child: Stack(
                children: [
                  // Gradiente Sombrío Superior (YouTube ytp-gradient-top)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 72,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0x99000000), // rgba(0,0,0, 0.60)
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),



                  // Botones Centrales: Retroceder 10s, Play/Pausa, Adelantar 10s
                  Center(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // Bezel Izquierdo (-10s)
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              iconSize: 26,
                              icon: AurisIcon(AurisIcons.backward10Seconds, color: Colors.white, size: 26),
                              onPressed: _rewind10,
                            ),
                          ),
                        ),
                        const SizedBox(width: 36),
                        // Bezel Central (YouTube Bezel Overlay)
                        Container(
                          width: 58,
                          height: 58,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              iconSize: 34,
                              icon: AurisIcon(
                                _isCompleted
                                    ? AurisIcons.restart
                                    : (_isPlaying ? AurisIcons.pauseFilled : AurisIcons.playFilled),
                                color: Colors.white,
                                size: 34,
                              ),
                              onPressed: () {
                                if (_isCompleted) {
                                  setState(() {
                                    _isCompleted = false;
                                    _position = Duration.zero;
                                    _isPlaying = true;
                                  });
                                  _engineSeek(Duration.zero);
                                  _enginePlay();
                                } else if (_isPlaying) {
                                  _enginePause();
                                } else {
                                  _enginePlay();
                                }
                                _startHideTimer();
                              },
                            ),
                          ),
                        ),
                        const SizedBox(width: 36),
                        // Bezel Derecho (+10s)
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              iconSize: 26,
                              icon: AurisIcon(AurisIcons.forward10Seconds, color: Colors.white, size: 26),
                              onPressed: _fastForward10,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                    // Botón Atrás en la esquina superior izquierda (Dentro del Reproductor)
                    Positioned(
                      top: 8,
                      left: 8,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: AurisIcon(AurisIcons.chevronDown, color: Colors.white, size: 24),
                            onPressed: widget.onBack,
                          ),
                          if (widget.isFullscreen) ...[
                            const SizedBox(width: 8),
                            Text(
                              '${widget.title ?? widget.metadataTitle ?? "AurisTV"} - ${widget.episodeTitle ?? "Episodio ${widget.episode ?? "1"}"}',
                              style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ],
                      ),
                    ),

                    // Botones Cast, Miniplayer y Ajustes en la Esquina Superior Derecha
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Botón MiniPlayer / Picture-in-Picture voluntario
                          if (!widget.isFullscreen) ...[
                            IconButton(
                              icon: AurisIcon(AurisIcons.toPip, color: Colors.white, size: 22),
                              tooltip: 'Minimizar',
                              onPressed: widget.onMinimize,
                            ),
                            const SizedBox(width: 2),
                          ],
                          IconButton(
                            icon: AurisIcon(AurisIcons.cast, color: Colors.white, size: 22),
                            onPressed: widget.onCast,
                          ),
                          const SizedBox(width: 2),
                          IconButton(
                            icon: AurisIcon(AurisIcons.settings, color: Colors.white, size: 22),
                            onPressed: _showSettingsSheet,
                          ),
                        ],
                      ),
                    ),

                    // Acciones Inferiores Derecha: Cápsula "Saltar OP/ED" + Botón Circular de Pantalla Completa
                    Positioned(
                      right: widget.isFullscreen ? 16 : 12,
                      bottom: widget.isFullscreen ? 90 : 22,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // Cápsula "Saltar OP/ED" (adaptable: compacto en móvil, completo en tablet/fullscreen).
                          // En Live no aplica: no hay opening/ending que saltar.
                          if (!isTheme && !widget.isLive) ...[
                            Builder(
                              builder: (context) {
                                final bool isLargeScreen = widget.isFullscreen || MediaQuery.of(context).size.width >= 600;
                                return ClipRRect(
                                  borderRadius: BorderRadius.circular(20),
                                  child: BackdropFilter(
                                    filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                                    child: InkWell(
                                      onTap: _skipOpEd,
                                      borderRadius: BorderRadius.circular(20),
                                      child: Container(
                                        padding: EdgeInsets.symmetric(
                                          horizontal: isLargeScreen ? 14 : 10,
                                          vertical: 7,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(alpha: 0.30),
                                          borderRadius: BorderRadius.circular(20),
                                          border: Border.all(
                                            color: Colors.white.withValues(alpha: 0.12),
                                            width: 0.5,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            AurisIcon(
                                              AurisIcons.fastForward,
                                              color: Colors.white,
                                              size: 14,
                                            ),
                                            const SizedBox(width: 5),
                                            Text(
                                              isLargeScreen ? 'Saltar OP/ED' : 'OP/ED',
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                                letterSpacing: 0.2,
                                                shadows: [
                                                  Shadow(
                                                    offset: Offset(0, 0),
                                                    blurRadius: 2,
                                                    color: Colors.black54,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 8),
                          ],

                          // Cápsula LIVE: vuelve al último segmento del directo.
                          if (widget.isLive) ...[
                            _buildLiveCapsule(),
                            const SizedBox(width: 8),
                          ],

                          // Botón Circular de Pantalla Completa (YouTube Pill Frosted Glass)
                          ClipOval(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: InkWell(
                                onTap: _toggleFullscreen,
                                borderRadius: BorderRadius.circular(20),
                                child: Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(alpha: 0.30),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withValues(alpha: 0.12),
                                      width: 0.5,
                                    ),
                                  ),
                                  child: Center(
                                    child: AurisIcon(
                                      widget.isFullscreen
                                          ? AurisIcons.minimize
                                          : AurisIcons.expand,
                                      color: Colors.white,
                                      size: 18,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    // Barra Inferior: Slider (con márgenes en fullscreen, borde a borde en normal).
                    // En Live solo si la playlist permite retroceder (DVR).
                    if (!widget.isLive || widget.liveCanSeek)
                    Positioned(
                      left: widget.isFullscreen ? 16 : 0,
                      right: widget.isFullscreen ? 16 : 0,
                      bottom: widget.isFullscreen ? 70 : 0,
                      child: Listener(
                        onPointerDown: (_) => setState(() => _isTimelineTouched = true),
                        onPointerUp: (_) => setState(() => _isTimelineTouched = false),
                        onPointerCancel: (_) => setState(() => _isTimelineTouched = false),
                        child: SliderTheme(
                          data: SliderThemeData(
                            trackHeight: _isTimelineTouched ? 4.5 : 3.0,
                            trackShape: _YouTubeSliderTrackShape(
                              bufferValue: _duration.inMilliseconds > 0
                                  ? (_bufferedDuration.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0)
                                  : 0.0,
                              isTouched: _isTimelineTouched,
                            ),
                            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                            thumbColor: AurisPalette.brand,
                            overlayColor: AurisPalette.brand.withValues(alpha: 0.2),
                          ),
                          child: Slider(
                            padding: EdgeInsets.zero,
                            value: _position.inSeconds.toDouble().clamp(0, (_duration.inSeconds > 0 ? _duration.inSeconds : 1).toDouble()),
                            max: (_duration.inSeconds > 0 ? _duration.inSeconds : 1).toDouble(),
                            onChangeStart: (_) {
                              setState(() {
                                _isSeeking = true;
                                _isTimelineTouched = true;
                              });
                              _seekTimeoutTimer?.cancel();
                            },
                            onChanged: (value) {
                              final target = Duration(seconds: value.toInt());
                              setState(() => _position = target);
                              _startHideTimer();
                            },
                            onChangeEnd: (value) {
                              final target = Duration(seconds: value.toInt());
                              final active = ref.read(activePlayerProvider);
                              setState(() => _isTimelineTouched = false);
                              _performSeek(active, target);
                            },
                          ),
                        ),
                      ),
                    ),

                    // Cápsula de Duración en la esquina inferior izquierda.
                    // En Live solo con DVR (si no, no hay duración que mostrar).
                    if (!widget.isLive || widget.liveCanSeek)
                    Positioned(
                      left: widget.isFullscreen ? 16 : 12,
                      bottom: widget.isFullscreen ? 90 : 22,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.30),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                                width: 0.5,
                              ),
                            ),
                            child: Text(
                              _formattedTimeString,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                shadows: [
                                  Shadow(
                                    offset: Offset(0, 0),
                                    blurRadius: 2,
                                    color: Colors.black54,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // Cápsula de Accesos Rápidos (Servidores, Idioma, Episodios) - A la izquierda en Fullscreen.
                    // En Live se oculta: los accesos no aplican a un directo.
                    if (widget.isFullscreen && !widget.isLive)
                      Positioned(
                        left: 16,
                        bottom: 12,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(20),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.30),
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  width: 0.5,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  InkWell(
                                    onTap: _openServerSheet,
                                    borderRadius: BorderRadius.circular(16),
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: AurisIcon(AurisIcons.server, color: Colors.white, size: 20),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  InkWell(
                                    onTap: _openAudioSheet,
                                    borderRadius: BorderRadius.circular(16),
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: AurisIcon(AurisIcons.volumeHigh, color: Colors.white, size: 20),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  InkWell(
                                    onTap: () {
                                      setState(() {
                                        _showEpisodeCardsRow = !_showEpisodeCardsRow;
                                      });
                                    },
                                    borderRadius: BorderRadius.circular(16),
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: AurisIcon(AurisIcons.episodes, color: Colors.white, size: 20),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),

          // Máscara degradada oscura inferior (Fondo para los episodios al revelarse)
          if (widget.isFullscreen)
            AnimatedPositioned(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              left: 0,
              right: 0,
              bottom: 0,
              height: 240,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 250),
                opacity: _showEpisodeCardsRow ? 1.0 : 0.0,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black.withValues(alpha: 0.85)],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Carrusel animado de episodios (Fuera del AnimatedOpacity de controles para fundido cruzado perfecto)
          AnimatedPositioned(
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
            left: 0,
            right: 0,
            bottom: (widget.isFullscreen && _showEpisodeCardsRow) ? 60 : -230,
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 250),
              opacity: (widget.isFullscreen && _showEpisodeCardsRow) ? 1.0 : 0.0,
              child: IgnorePointer(
                ignoring: !(widget.isFullscreen && _showEpisodeCardsRow),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Botón superior para cerrar (chevronDown en círculo)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Center(
                        child: InkWell(
                          onTap: () => setState(() => _showEpisodeCardsRow = false),
                          borderRadius: BorderRadius.circular(14),
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.60),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.2),
                                width: 0.5,
                              ),
                            ),
                            child: Center(
                              child: AurisIcon(AurisIcons.chevronDown, color: Colors.white, size: 16),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Lista horizontal de tarjetas con máscara horizontal en los extremos (títulos intactos abajo)
                    SizedBox(
                      height: 185,
                      child: ShaderMask(
                        shaderCallback: (Rect rect) {
                          return const LinearGradient(
                            begin: Alignment.centerLeft,
                            end: Alignment.centerRight,
                            colors: [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
                            stops: [0.0, 0.04, 0.96, 1.0],
                          ).createShader(rect);
                        },
                        blendMode: BlendMode.dstIn,
                        child: ListView.builder(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          itemCount: (widget.episodes.isNotEmpty
                              ? widget.episodes
                              : ref.read(activePlayerProvider).availableEpisodes)
                              .length,
                          itemBuilder: (context, index) {
                            final episodesList = widget.episodes.isNotEmpty
                                ? widget.episodes
                                : ref.read(activePlayerProvider).availableEpisodes;
                            final ep = episodesList[index];
                            final bool isCurrent = ep.number.toString() == widget.episode;
                            final String epTitle = (ep.title != null && ep.title!.isNotEmpty)
                                ? ep.title!
                                : 'Episodio ${ep.number}';
                            final String thumbUrl = ep.thumbnail ?? widget.bannerUrl ?? widget.posterUrl ?? '';
                            final String durationStr = ep.duration ?? (ep.runtime != null ? '${ep.runtime}m' : '');
                            final String epDate = (ep.airDate != null && ep.airDate!.isNotEmpty)
                                ? formatDisplayDate(ep.airDate!)
                                : '';

                            return GestureDetector(
                              onTap: () {
                                setState(() => _showEpisodeCardsRow = false);
                                widget.onEpisodeSelected?.call(ep);
                              },
                              child: Container(
                                width: 260,
                                margin: const EdgeInsets.only(right: 14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(4),
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            if (thumbUrl.isNotEmpty)
                                              Image.network(
                                                thumbUrl,
                                                fit: BoxFit.cover,
                                                errorBuilder: (_, __, ___) => Container(color: Colors.grey[900]),
                                              )
                                            else
                                              Container(color: Colors.grey[900]),

                                            if (durationStr.isNotEmpty)
                                              Positioned(
                                                bottom: 6,
                                                right: 6,
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                                  decoration: BoxDecoration(
                                                    color: Colors.black87,
                                                    borderRadius: BorderRadius.circular(2),
                                                  ),
                                                  child: Text(
                                                    durationStr,
                                                    style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.bold,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            if (isCurrent)
                                              Positioned(
                                                top: 6,
                                                left: 6,
                                                child: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                                  decoration: BoxDecoration(
                                                    color: AurisPalette.brand,
                                                    borderRadius: BorderRadius.circular(2),
                                                  ),
                                                  child: const Text(
                                                    'Reproduciendo',
                                                    style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      'E${ep.number} · $epTitle',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: isCurrent ? AurisPalette.brand : Colors.white,
                                        fontSize: 12,
                                        fontWeight: isCurrent ? FontWeight.bold : FontWeight.w500,
                                      ),
                                    ),
                                    if (epDate.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        epDate,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 10,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSpeedIndicator() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.60),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.15),
              width: 0.5,
            ),
            boxShadow: const [
              BoxShadow(color: Colors.black38, blurRadius: 10, spreadRadius: 1),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                "2X VELOCIDAD",
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1,
                  shadows: [
                    Shadow(
                      offset: Offset(0, 0),
                      blurRadius: 2,
                      color: Colors.black54,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              AurisIcon(AurisIcons.fastForwardFilled, color: AurisPalette.brand, size: 16),
            ],
          ),
        ),
      ),
    );
  }


  @override
  Widget build(BuildContext context) {
    final String? youtubeId = _youtubeTrailerId;
    if (youtubeId != null) {
      // Tráiler de YouTube: iframe oficial; el motor nativo no interviene.
      return YoutubeTrailerPlayer(
        videoId: youtubeId,
        title: widget.title ?? widget.metadataTitle,
        isFullscreen: widget.isFullscreen,
        onExpand: widget.onExpand,
        onBack: widget.onBack,
      );
    }

    // Extracción y resolución automática del stream HLS/MP4
    final extractAsync = ref.watch(extractStreamProvider(ExtractParams(
      url: widget.sourceUrl,
      source: widget.source,
      category: widget.category,
    )));

    extractAsync.whenData((extractRes) {
      final String resolvedUrl = extractRes.url.isNotEmpty
          ? extractRes.url
          : (extractRes.tracks.firstOrNull?.url ?? '');
      final Map<String, String> resolvedHeaders = {
        ...(extractRes.headers.isNotEmpty
            ? extractRes.headers
            : (extractRes.tracks.firstOrNull?.headers ?? const {})),
        ...?widget.initialHeaders,
      };

      if (resolvedUrl.isNotEmpty && _resolvedStreamUrl != resolvedUrl) {
        _resolvedStreamUrl = resolvedUrl;
        _lastOpenedUrl = resolvedUrl;

        // Si el player ya está activo reproduciendo esta misma URL (ej: venimos del MiniPlayer)
        final active = ref.read(activePlayerProvider);
        final bool isAlreadyPlayingThisStream = active.url == resolvedUrl &&
            active.player != null &&
            (active.player!.state.playing || active.player!.state.position.inMilliseconds > 0);

        if (isAlreadyPlayingThisStream) {
          final activeDur = active.player!.state.duration;
          setState(() {
            _hasLoadedFirstFrame = true;
            _position = active.player!.state.position;
            if (activeDur > Duration.zero) _duration = activeDur;
            _isPlaying = active.player!.state.playing;
          });
          return;
        }

        setState(() {
          _hasLoadedFirstFrame = false;
          _showControls = false;
          _position = Duration.zero;
        });
        _syncExoTickRate();
        final bool isHls = resolvedUrl.contains('.m3u8') || resolvedUrl.contains('/hls/');
        debugPrint('====================================================');
        debugPrint('[WatchScreen STREAM LOG] Fuente/Servidor: ${widget.source} (${widget.serverName ?? ""})');
        debugPrint('[WatchScreen STREAM LOG] URL Stream: $resolvedUrl');
        debugPrint('[WatchScreen STREAM LOG] HLS = $isHls');
        debugPrint('====================================================');

        // Senior Fix (Riverpod 2.x): modificar providers dentro de build() está prohibido.
        // Usar Future.microtask para retrasar la carga después de que el árbol de widgets
        // termine de construirse.
        //
        // El empujón de tracks va DESPUÉS de la carga: `play()` limpia
        // `availableTracks` al cambiar de contenido (active_player_provider.dart:451)
        // y, como esto corre en un microtask (después del postFrame que usa el
        // `ref.listen` de abajo), sin este segundo `updateSession` la hoja de
        // ajustes se quedaría sin "Idioma" y sin calidades de pista. Es el
        // mismo remarque que hace el watch de Web en su bloque `whenData`.
        Future.microtask(() async {
          if (!mounted) return;
          // Descartar las variantes del stream anterior: el embed no se
          // remonta al cambiar de episodio o de servidor.
          _parsedMasterUrl = '';
          _parsedMasterQualities = const <QualityOption>[];
          _currentQualityLabel = 'auto';
          // Master HLS del stream que va a sonar: se parsea aunque la sesión
          // no tenga tracks (patrón de CleanEmbeddedPlayer._loadSource).
          _parsePlayingMaster(resolvedUrl, resolvedHeaders);
          await _cargarEpisodioHlsSeguro(resolvedUrl, resolvedHeaders);
          if (!mounted) return;
          final playableTracks =
              extractRes.tracks.where((t) => !t.isDownload).toList();
          if (playableTracks.isNotEmpty) {
            ref
                .read(activePlayerProvider.notifier)
                .updateSession(tracks: playableTracks);
          }
        });
      }
    });

    // Senior Fix (SSE): ref.listen para capturar CADA evento SSE del StreamProvider
    // y actualizar activePlayerProvider con los tracks acumulados. Sin esto, cuando
    // llegan más streams después del primero, los tracks se ignoran y el reproductor
    // fullscreen no los ve.
    ref.listen(extractStreamProvider(ExtractParams(
      url: widget.sourceUrl,
      source: widget.source,
      category: widget.category,
    )), (prev, next) {
      if (!mounted) return;
      next.whenData((result) {
        final playableTracks = result.tracks.where((t) => !t.isDownload).toList();
        final prevCount = prev?.value?.tracks.where((t) => !t.isDownload).length ?? 0;
        if (playableTracks.length > prevCount) {
          debugPrint('[WatchScreen SSE] Tracks actualizados: $prevCount → ${playableTracks.length}');
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ref.read(activePlayerProvider.notifier).updateSession(tracks: playableTracks);
          });
        }
      });
    });

    return _buildEmbeddedPlayer();
  }
}

class _YouTubeSliderTrackShape extends SliderTrackShape with BaseSliderTrackShape {
  const _YouTubeSliderTrackShape({
    required this.bufferValue,
    required this.isTouched,
  });

  final double bufferValue;
  final bool isTouched;

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isEnabled = true,
    bool isDiscrete = false,
    required TextDirection textDirection,
  }) {
    final Rect trackRect = getPreferredRect(
      parentBox: parentBox,
      offset: offset,
      sliderTheme: sliderTheme,
      isEnabled: isEnabled,
      isDiscrete: isDiscrete,
    );

    final Paint basePaint = Paint()
      ..color = const Color(0xFF757575).withValues(alpha: 0.60)
      ..style = PaintingStyle.fill;

    final Paint bufferPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.60)
      ..style = PaintingStyle.fill;

    final Paint activePaint = Paint()
      ..color = AurisPalette.brand
      ..style = PaintingStyle.fill;

    final double trackHeight = isTouched ? 4.5 : 3.0;
    final double verticalCenter = trackRect.center.dy;
    final Rect rect = Rect.fromLTRB(
      trackRect.left,
      verticalCenter - trackHeight / 2,
      trackRect.right,
      verticalCenter + trackHeight / 2,
    );

    final Radius radius = Radius.circular(trackHeight / 2);

    // 1. Fondo Inactivo
    context.canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), basePaint);

    // 2. Barra de Buffer
    if (bufferValue > 0) {
      final double bufferRight = trackRect.left + (trackRect.width * bufferValue.clamp(0.0, 1.0));
      final Rect bufferRect = Rect.fromLTRB(
        trackRect.left,
        verticalCenter - trackHeight / 2,
        bufferRight,
        verticalCenter + trackHeight / 2,
      );
      context.canvas.drawRRect(RRect.fromRectAndRadius(bufferRect, radius), bufferPaint);
    }

    // 3. Barra Activa (Reproducción)
    final double activeRight = thumbCenter.dx.clamp(trackRect.left, trackRect.right);
    final Rect activeRect = Rect.fromLTRB(
      trackRect.left,
      verticalCenter - trackHeight / 2,
      activeRight,
      verticalCenter + trackHeight / 2,
    );
    context.canvas.drawRRect(RRect.fromRectAndRadius(activeRect, radius), activePaint);
  }
}
