import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:auris_core/auris_core.dart';

import '../../../player/presentation/mobile_video_surface.dart';
import '../../../player/exo/auris_exo_player.dart' as mobile_exo;
import '../../../player/exo/exo_video_surface.dart';
import '../../../player/exo/playback_handoff.dart';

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
    this.isFullscreen = false,
    this.onExpand,
    this.onMinimize,
    this.onCast,
    this.onBack,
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

  /// Pantalla completa del watch: solo cambia el botón atrás y el de minimizar.
  final bool isFullscreen;

  /// Abre el reproductor a pantalla completa (ruta /player de la plataforma).
  final VoidCallback? onExpand;

  /// Minimiza al MiniPlayer global.
  final VoidCallback? onMinimize;

  /// Abre el selector de Cast de la plataforma.
  final VoidCallback? onCast;

  /// Botón atrás dentro del reproductor.
  final VoidCallback? onBack;

  @override
  ConsumerState<MobileEmbeddedPlayer> createState() =>
      _MobileEmbeddedPlayerState();
}

class _MobileEmbeddedPlayerState extends ConsumerState<MobileEmbeddedPlayer> {
  Timer? _hideControlsTimer;
  String _lastOpenedUrl = '';
  Map<String, String> _lastOpenedHeaders = const <String, String>{};
  StreamSubscription? _posSubscription;
  StreamSubscription? _playSubscription;
  StreamSubscription? _bufSubscription;
  StreamSubscription? _durSubscription;
  StreamSubscription? _completedSub;
  StreamSubscription? _bufferDurationSub;

  bool _showControls = false;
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

  @override
  void initState() {
    super.initState();
    _resolvedEpTitle = widget.episodeTitle;
    debugPrint('[PlayerEngine] MobileEmbeddedPlayer (Miniplayer) initializing with engine: ${mobile_exo.ExoPlayerConfig.useExoPlayer ? "exo (Media3)" : "media_kit (MPV)"}');
    if (mobile_exo.ExoPlayerConfig.useExoPlayer) {
      // Solo se crea el motor: `widget.sourceUrl` es la página del servidor, no
      // el stream. El `open()` real lo hace `_cargarEpisodioHlsSeguro` cuando el
      // extract resuelve la URL reproducible (con sus cabeceras).
      _exoPlayer ??= mobile_exo.AurisExoPlayer();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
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
    _sleepTimer?.cancel();
    // Con la reproducción cedida a `/player` el motor sigue vivo y sonando
    // allí: pararlo aquí cortaba el audio del fullscreen. Al volver, el player
    // grande devuelve la cesión y este widget vuelve a ser el dueño.
    if (!PlaybackHandoff.adoptedByFullscreen) _exoPlayer?.stop();
    super.dispose();
  }

  void _setupPlayerListeners() {
    if (mobile_exo.ExoPlayerConfig.useExoPlayer && _exoPlayer != null) {
      final exo = _exoPlayer!;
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
    });

    _startHideTimer();
  }

  /// Cambio a pantalla completa sin cortar nada: deja al player grande el
  /// stream ya resuelto, sus headers, la posición real y (en exo) el motor que
  /// está sonando, así no re-extrae la fuente ni muestra spinner.
  void _expandToFullscreen() {
    final String stream =
        _lastOpenedUrl.isNotEmpty ? _lastOpenedUrl : widget.sourceUrl;
    PlaybackHandoff.transfer(
      streamUrl: stream,
      headers: _lastOpenedHeaders,
      position: _isExoEngine
          ? (_exoPlayer?.state.position ?? _position)
          : _position,
      engine: _isExoEngine ? _exoPlayer : null,
    );
    widget.onExpand?.call();
  }

  void _startHideTimer() {
    _hideControlsTimer?.cancel();
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) _startHideTimer();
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
      final int resumeMs = widget.startPosition ?? (hist?.positionInMilliseconds ?? 0);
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
    if (posMs <= 0 || durMs <= 0) return;
    final String seriesTitle = widget.title ?? widget.metadataTitle ?? widget.contentId;
    // Leer todas las fuentes activas descubiertas por ContentScreen para este título.
    // Así el historial preserva la lista completa y "Continuar Viendo" puede
    // reconstruir todos los source pills sin perder ninguna URL canónica.
    final List<SearchResult> allSources = ref.read(activeContentSourcesProvider);
    ref.read(playbackHistoryStateProvider.notifier).updatePosition(
      contentId: seriesTitle,
      season: widget.season,
      episode: widget.episode,
      positionMs: posMs,
      durationMs: durMs,
      title: seriesTitle,
      posterUrl: widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      category: widget.category,
      source: widget.source,
      url: widget.sourceUrl,
      episodeTitle: _resolvedEpTitle ?? widget.episodeTitle,
      alternativeSources: allSources.isNotEmpty ? allSources : null,
    );
  }



  String _formatDuration(Duration d) {
    final int minutes = d.inMinutes;
    final int seconds = d.inSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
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
              child: StatefulBuilder(
                builder: (context, setSheetState) {
                  return SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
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

                          // 1. Velocidad de Reproducción (YouTube Speed Icon)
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
        if (isInitialLoading) return;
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

          // 1. Fase de Carga Inicial Única (Spinner sobre el video)
          if (isInitialLoading)
            const Center(
              child: CircularProgressIndicator(color: AurisPalette.brand),
            ),

          // 2. Cápsula Indicadora de Velocidad 2X al mantener pulsado
          if (_isLongPressSpeedActive)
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
            opacity: (_showControls && !isInitialLoading) ? 1.0 : 0.0,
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

                  // Gradiente Sombrío Inferior (YouTube ytp-gradient-bottom)
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    height: 98,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Color(0xB3000000), // rgba(0,0,0, 0.70)
                            Color(0x59000000), // rgba(0,0,0, 0.35)
                            Colors.transparent,
                          ],
                          stops: [0.0, 0.6, 1.0],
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
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              iconSize: 22,
                              icon: AurisIcon(AurisIcons.backward10Seconds, color: Colors.white, size: 22),
                              onPressed: _rewind10,
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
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
                        const SizedBox(width: 16),
                        // Bezel Derecho (+10s)
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              iconSize: 22,
                              icon: AurisIcon(AurisIcons.forward10Seconds, color: Colors.white, size: 22),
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
                            icon: const Icon(Icons.arrow_back, color: Colors.white, size: 24),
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
                              style: IconButton.styleFrom(
                                padding: const EdgeInsets.all(6),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              icon: AurisIcon(AurisIcons.toPip, color: Colors.white, size: 22),
                              tooltip: 'Minimizar',
                              onPressed: widget.onMinimize,
                            ),
                            const SizedBox(width: 2),
                          ],
                          IconButton(
                            style: IconButton.styleFrom(
                              padding: const EdgeInsets.all(6),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            icon: AurisIcon(AurisIcons.cast, color: Colors.white, size: 22),
                            onPressed: widget.onCast,
                          ),
                          const SizedBox(width: 2),
                          IconButton(
                            style: IconButton.styleFrom(
                              padding: const EdgeInsets.all(6),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            icon: AurisIcon(AurisIcons.settings, color: Colors.white, size: 22),
                            onPressed: _showSettingsSheet,
                          ),
                        ],
                      ),
                    ),

                    // Acciones Inferiores Derecha: Cápsula "Saltar OP/ED" + Botón Circular de Pantalla Completa
                    Positioned(
                      right: 12,
                      bottom: 30,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // Cápsula "Saltar OP/ED" (YouTube Delhi Pill con Frosted Glass) - solo en episodios regulares
                          if (!isTheme) ...[
                            ClipRRect(
                              borderRadius: BorderRadius.circular(20),
                              child: BackdropFilter(
                                filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                                child: InkWell(
                                  onTap: _skipOpEd,
                                  borderRadius: BorderRadius.circular(20),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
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
                                        const SizedBox(width: 6),
                                        const Text(
                                          'Saltar OP/ED',
                                          style: TextStyle(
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
                            ),
                            const SizedBox(width: 8),
                          ],

                          // Botón Circular de Pantalla Completa (YouTube Pill Frosted Glass)
                          ClipOval(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: InkWell(
                                onTap: _expandToFullscreen,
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
                                      AurisIcons.expand,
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

                    // Barra Inferior: Tiempo y Slider de Progreso Pegados al Borde
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(left: 12, bottom: 0),
                            child: Text(
                              '${_formatDuration(_position)} / ${_formatDuration(_duration)}',
                              style: const TextStyle(color: Colors.white70, fontSize: 11, fontWeight: FontWeight.bold),
                            ),
                          ),
                          SliderTheme(
                            data: SliderThemeData(
                              trackHeight: 4.5,
                              trackShape: _YouTubeSliderTrackShape(
                                bufferValue: _duration.inMilliseconds > 0
                                    ? (_bufferedDuration.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0)
                                    : 0.0,
                              ),
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                              thumbColor: AurisPalette.brand,
                              overlayColor: AurisPalette.brand.withValues(alpha: 0.2),
                            ),
                            child: Slider(
                              value: _position.inSeconds.toDouble().clamp(0, (_duration.inSeconds > 0 ? _duration.inSeconds : 1).toDouble()),
                              max: (_duration.inSeconds > 0 ? _duration.inSeconds : 1).toDouble(),
                              onChangeStart: (_) {
                                // Iniciar modo seek: silencia el buffering listener durante el arrastre
                                setState(() => _isSeeking = true);
                                _seekTimeoutTimer?.cancel();
                              },
                              onChanged: (value) {
                                // Solo actualizar UI (preview optimista), sin llamar seek()
                                final target = Duration(seconds: value.toInt());
                                setState(() => _position = target);
                                _startHideTimer();
                              },
                              onChangeEnd: (value) {
                                // Seek real solo al soltar el slider
                                final target = Duration(seconds: value.toInt());
                                final active = ref.read(activePlayerProvider);
                                _performSeek(active, target);
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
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
      final Map<String, String> resolvedHeaders = extractRes.headers.isNotEmpty
          ? extractRes.headers
          : (extractRes.tracks.firstOrNull?.headers ?? const {});

      if (resolvedUrl.isNotEmpty && _lastOpenedUrl != resolvedUrl) {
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
        final bool isHls = resolvedUrl.contains('.m3u8') || resolvedUrl.contains('/hls/');
        debugPrint('====================================================');
        debugPrint('[WatchScreen STREAM LOG] Fuente/Servidor: ${widget.source} (${widget.serverName ?? ""})');
        debugPrint('[WatchScreen STREAM LOG] URL Stream: $resolvedUrl');
        debugPrint('[WatchScreen STREAM LOG] HLS = $isHls');
        debugPrint('====================================================');

        // Senior Fix (Riverpod 2.x): modificar providers dentro de build() está prohibido.
        // Usar Future.microtask para retrasar la carga después de que el árbol de widgets
        // termine de construirse.
        Future.microtask(() {
          if (!mounted) return;
          _cargarEpisodioHlsSeguro(resolvedUrl, resolvedHeaders);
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
  const _YouTubeSliderTrackShape({required this.bufferValue});

  final double bufferValue;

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
      ..color = const Color(0xFF282828).withValues(alpha: 0.60)
      ..style = PaintingStyle.fill;

    final Paint bufferPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.40)
      ..style = PaintingStyle.fill;

    final Paint activePaint = Paint()
      ..color = AurisPalette.brand
      ..style = PaintingStyle.fill;

    const double trackHeight = 4.5;
    final double verticalCenter = trackRect.center.dy;
    final Rect rect = Rect.fromLTRB(
      trackRect.left,
      verticalCenter - trackHeight / 2,
      trackRect.right,
      verticalCenter + trackHeight / 2,
    );

    const Radius radius = Radius.circular(2.25);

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
