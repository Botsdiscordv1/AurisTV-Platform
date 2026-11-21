import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:youtube_player_iframe/youtube_player_iframe.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:collection/collection.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';
import 'package:go_router/go_router.dart';

import 'package:auris_core/auris_core.dart';
import '../../../core/utils/app_fullscreen.dart';
import '../../../core/utils/pip_service.dart';
import '../../../core/utils/responsive_utils.dart';
import '../../../core/utils/screen_brightness.dart';
import '../../../core/utils/web_utils.dart';

import 'mobile_video_surface.dart';
import 'package:auris_core/presentation/watch/widgets/ambient_glow.dart';
import '../exo/auris_exo_player.dart' as mobile_exo;
import '../exo/exo_video_surface.dart';
import '../exo/playback_handoff.dart';
import '../../remote_control/presentation/providers/remote_control_provider.dart';
import '../data/audio_handler.dart';
import '../../remote_control/data/models/remote_device.dart';
import '../../remote_control/presentation/widgets/dpad_remote_sheet.dart';
import '../../cast/data/models/cast_state.dart';
import '../../cast/data/providers/local_cast_provider.dart';
import '../../cast/presentation/providers/cast_provider.dart';
import '../../cast/presentation/widgets/cast_picker_sheet.dart';
import '../../cast/presentation/widgets/cast_mode_view.dart';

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

class PlayerScreen extends ConsumerStatefulWidget {
  final String contentId;
  final String sourceUrl;
  final String source;
  final String? episode;
  final int? season;
  final String? serverName;
  final int? startPosition;
  final String? category;
  /// Kind granular ('anime','series','movie',...) para historial fiel.
  final String? kind;
  final int? year;
  final int? totalEpisodes;
  final String? title;
  final String? metadataTitle;
  final String? episodeTitle;
  final String? posterUrl;
  final String? bannerUrl;
  final String? logoUrl;
  final String? video720;
  final String? video1080;
  final bool skipResume;

  /// Reproducción en vivo (canales de listas M3U). Un directo no debe
  /// escribir en "Continuar viendo" ni proponer reanudar: el player desactiva
  /// el guardado de historial cuando es true.
  final bool isLive;

  /// Headers HTTP iniciales para un stream directo (p. ej. el `Referer` que
  /// exige el CDN del m3u8 de un evento lacancha). Se pasan a media_kit vía
  /// `Media(url, httpHeaders:)`.
  final Map<String, String>? initialHeaders;

  /// Stream ya resuelto por el watch embebido al expandir a pantalla completa.
  /// Con esto el player no vuelve a extraer la fuente: arranca directamente.
  final String? initialStreamUrl;
  final Map<String, String>? initialStreamHeaders;

  /// Target de cast elegido en la ficha de contenido (antes de abrir el
  /// player). Al resolverse el stream, el player dispara el mismo
  /// `_beginAurisCast` del botón de cast con url + headers reales.
  final String? castTargetId;

  const PlayerScreen({
    super.key,
    required this.contentId,
    required this.sourceUrl,
    this.source = '',
    this.episode,
    this.season,
    this.serverName,
    this.startPosition,
    this.category,
    this.kind,
    this.year,
    this.totalEpisodes,
    this.title,
    this.metadataTitle,
    this.episodeTitle,
    this.posterUrl,
    this.bannerUrl,
    this.logoUrl,
    this.video720,
    this.video1080,
    this.skipResume = false,
    this.isLive = false,
    this.initialHeaders,
    this.initialStreamUrl,
    this.initialStreamHeaders,
    this.castTargetId,
  });

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

enum PlayerOverlay { none, language, server, quality, episodes, cast, settings, speedSubMenu, qualitySubMenu, sleepTimerSubMenu }

class _PlayerScreenState extends ConsumerState<PlayerScreen> with WidgetsBindingObserver {
  bool get _isMovie => widget.category == 'movie' || widget.category == 'movie_anime' || widget.kind == 'movie_anime' || widget.episode == 'Trailer';
  Player? _player;

  /// Motor nativo Media3 (PLAYER_ENGINE=exo). Cuando esta activo es el unico
  /// que reproduce: `_player` (media_kit) queda en null y toda la UI lee y
  /// escribe a traves de los getters/metodos `_engine*`.
  mobile_exo.AurisExoPlayer? _exoPlayer;

  /// El motor llegó cedido por el watch: al salir se devuelve en vez de
  /// liberarlo, así volver atrás sigue reproduciendo sin cortes.
  bool _adoptedExoEngine = false;
  String _adoptedStreamUrl = '';

  /// El motor adoptado lo creó esta pantalla (no el watch): se libera al
  /// terminar la sesión en vez de devolverlo a un watch inexistente.
  bool _exoEngineOwnedBySession = false;
  VideoController? _controller;
  int _selectedTrackIndex = 0;

  String get _currentTrackQuality {
    if (_allTracks.isEmpty) return '';
    final i = _selectedTrackIndex < _allTracks.length ? _selectedTrackIndex : 0;
    return _allTracks[i].quality;
  }

  WebViewController? _webViewController;
  bool _hasInitialized = false;
  /// Indica que el SSE de extracción aún está activo (emitiendo más tracks).
  bool _isTrackStreaming = false;

  bool _showControls = true;
  bool _isLocked = false;
  bool _isLandscapeOnly = true;
  bool _hasResetPosition = false;
  int _resumePosition = 0;

  /// EXPERIMENTO A/B (temporal): replica los props de mpv del player TV y
  /// desactiva el gate/re-seek de arranque para ver si el offset inicial
  /// 0:05-0:20 desaparece sin ayuda del guard. Se puede volver al
  /// comportamiento anterior compilando con
  /// `--dart-define=TV_MPV_PARITY=false`.
  static const bool _tvMpvParityTest =
      bool.fromEnvironment('TV_MPV_PARITY', defaultValue: true);

  /// Render nativo (SurfaceView + vo=mediacodec_embed).
  /// Modo por defecto: Textura GPU (media_kit) por su bajo consumo y fluidez.
  /// SurfaceView se conserva como fallback de último recurso si la textura falla.
  bool get _useNativeMobileSurface =>
      !kIsWeb &&
      Platform.isAndroid &&
      VideoSurfaceConfig.nativeAndroidSurface &&
      _isRecoveryFallback;

  bool _isRecoveryFallback = false;
  bool _isWebM = false;
  bool _isHls = false;

  final GlobalKey _mobileSurfaceKey = GlobalKey();
  int? _mobileViewId;
  int? _mobileWid;
  int _mobileSurfaceW = 0;
  int _mobileSurfaceH = 0;
  bool _mobileSurfaceMounted = false;
  /// `true` cuando la SurfaceView del player grande ya entregó un `wid` válido
  /// y tuvo margen para presentar contenido. Mientras sea `false`, el overlay
  /// nativo cubre el arranque aunque `_isLoading` se haya reutilizado de una
  /// sesión activa (mini player / mismo episodio).
  bool _nativeSurfaceReady = false;
  bool? _lastShowNativeLoading;
  Timer? _nativeSurfaceReadyTimer;
  StreamSubscription<int?>? _mobileWidthSub;
  StreamSubscription<int?>? _mobileHeightSub;
  /// Generación del seek de resume: cada _initPlayer la incrementa para que
  /// los loops de reintento del episodio/fuente anterior se aborten y no
  /// apliquen su seek tardío sobre el nuevo stream (episodios abriendo
  /// adelantados 8-14s = el resume viejo aterrizando tarde).
  int _resumeSeekGen = 0;
  /// Gate de primer frame (solo videos nuevos): oculta el video hasta
  /// verificar posición sana (0..elapsed+2.5s). Sin esto se veía el salto
  /// inicial (14s) antes de que el vigía lo corrigiera.
  bool _holdingFirstFrame = false;
  int _holdingGen = -1;
  DateTime? _resumeGuardUntil;
  int _resumeGuardRetries = 0;
  Timer? _hideTimer;
  double _playbackSpeed = 1.0;
  StreamSubscription? _posSubscription;
  StreamSubscription? _completedSubscription;
  ProviderSubscription<PlayerUIState>? _uiStateSub;
  bool _isStabilizing = false;
  Timer? _stabilizationTimer;
  bool _isMobileDevice = false;
  bool _isFullscreen = false;
  bool _isExiting = false;
  bool _webNeedsInteraction = false; // Senior Web Fix: Autoplay blocker
  YoutubePlayerController? _ytController;
  PlayerOverlay _activeOverlay = PlayerOverlay.none;
  bool _isVolumePillHovered = false;
  Timer? _volumeExitTimer;
  String _selectedQuality = 'auto';
  bool _userHasPaused = false;
  bool _showCenterIndicator = false;
  String _centerIndicatorIcon = AurisIcons.play;
  Timer? _centerIndicatorTimer;
  final GlobalKey _sliderKey = GlobalKey();
  final ValueNotifier<Offset?> _hoverInfoNotifier = ValueNotifier<Offset?>(null);

  // Senior Pro Gestures State
  double? _gestureStartX;
  int _lastSkipValue = 0;
  Timer? _skipVisualTimer;
  bool _showLeftSkip = false;
  bool _showRightSkip = false;
  double _lastGestureValue = 0.0;
  bool? _isBrightnessGesture;
  double _lastAppliedBrightness = 0.5; // Senior Fix: Inicializar a 0.5 para coincidir con el default de _brightness
  double _lastAppliedVolume = -1.0;
  bool _showSeekIndicator = false;
  bool _isLongPressSpeedActive = false;
  bool _wasPlayingBeforeLongPress = false;
  bool _wasPlayingBeforeSeek = false;
  Duration _seekTargetDuration = Duration.zero;
  Duration _seekDiff = Duration.zero;
  Timer? _historySaveTimer;
  int? _lastSeekPosMs;

  /// En móvil/tablet el player ya ocupa toda la pantalla, así que el botón
  /// "fullscreen" no cambia la ventana sino el formato/ajuste del video:
  /// contain (default) → fill (estira a los bordes) → cover (rellena sin
  /// estirar) → contain.
  int _sleepTimerMinutes = 0;
  Timer? _sleepTimer;

  BoxFit _videoFit = BoxFit.contain;

  bool get _useVideoFitCycle => true;

  bool _isLoading = true;
  bool _isCompleted = false;
  StreamSubscription<bool>? _bufferingSubscription;
  StreamSubscription<double>? _volumeSubscription;
  DateTime? _lastManualVolumeTime;

  List<VideoTrackOption> _extractTracks = [];
  List<VideoTrackOption> _allTracks = [];

  /// Calidades disponibles de la pista actual (parseadas del master HLS).
  List<QualityOption> _qualityOptions = [];

  /// Stream base de la pista actual (para volver a "Automático").
  String _currentStreamUrl = '';
  Map<String, String> _currentStreamHeaders = const {};

  double _volume = 1.0;
  double _brightness = 0.5;
  bool _showVolumeIndicator = false;
  bool _showBrightnessIndicator = false;
  Timer? _indicatorTimer;

  late String _currentSourceUrl;
  late String _currentSource;
  String? _currentServerName;
  String? _currentLanguage;
  String? _currentEpisode;
  Map<String, List<SearchResult>> _groupedSources = {};
  DateTime? _lastPopEventTime;
  bool _ignoreNextPop = false;

  /// Episodio activo: se actualiza al navegar entre episodios.
  String? get _activeEpisode => _currentEpisode ?? widget.episode;

  bool get _isSpecial => widget.season == 0;
  String get _displayTitle {    if (_isOpEd && widget.title != null) return widget.title!;
    if (_isTrailer) return 'Tráiler: ${widget.title ?? widget.contentId}';
    if (_isSpecial && widget.episodeTitle?.isNotEmpty == true) return widget.episodeTitle!;
    return widget.title ?? widget.contentId;
  }

  /// Subtítulo del episodio en formato `T1:E1 "Título"` (igual en las 3
  /// plataformas). Observa la lista sincronizada: el título aparece en cuanto
  /// llega, y al mostrarse ya queda cargado para el guardado.
  String _episodeLabel() {
    if (_isSpecial) return 'Temporada 0';
    String? title;
    try {
      final synced = ref.watch(activePlayerProvider.select((s) => s.availableEpisodes));
      final notifier = ref.read(activePlayerProvider.notifier);
      title = notifier.episodeInfoFor(_activeEpisode, _enrichedEpisodes(synced ?? const []))?.title;
      // En directo (listas M3U) no hay episodios: no consultar /api/episodes.
      if (!widget.isLive && (title == null || title.isEmpty)) {
        final eps = ref
            .read(episodesProvider(EpisodesParams(
              url: _seriesListUrl,
              source: widget.source,
              title: widget.title,
              season: widget.season,
            )))
            .valueOrNull
            ?.episodes;
        title = notifier.episodeInfoFor(_activeEpisode, _enrichedEpisodes(eps ?? const []))?.title;
      }
    } catch (_) {}
    return episodeDisplayLabel(_activeEpisode, season: widget.season, title: title);
  }

  /// Hereda la metadata enriquecida de la ficha (títulos ES, thumbnails TMDB)
  /// desde el caché de serie del core. El player consulta episodesProvider
  /// con la URL del episodio y recibe la respuesta cruda (números/URLs); sin
  /// esto la lista queda sin metadata. Si la ficha no se visitó devuelve la
  /// lista intacta.
  /// URL de SERIE para listar episodios. El player recibe la URL del
  /// episodio y con ella el backend devuelve lista incompleta (a veces solo
  /// ese episodio); la ficha usa la URL de serie y ve todo. Se resuelve
  /// desde las fuentes sincronizadas; fallback a la URL actual.
  String get _seriesListUrl {
    try {
      final sources = ref.read(activeContentSourcesProvider);
      final match = findSourceByName(sources, _currentSource) ??
          (sources.isNotEmpty ? sources.first : null);
      final url = match?.url ?? '';
      if (url.isNotEmpty) return url;
    } catch (_) {}
    return widget.sourceUrl;
  }

  List<EpisodeInfo> _enrichedEpisodes(List<EpisodeInfo> episodes) {
    if (episodes.isEmpty) return episodes;
    return ProgressiveContentNotifier.enrichWithSeriesMetadata(
      title: widget.title ?? widget.contentId,
      metadataTitle: widget.metadataTitle,
      season: widget.season ?? 1,
      episodes: episodes,
    );
  }

  /// Si el contenido actual es un Opening (OP) o Ending (ED).
  bool get _isOpEd => widget.episode == 'OP' || widget.episode == 'ED';
  bool get _isTrailer => widget.episode == 'Trailer';

  /// Stream directo en vivo: canal de lista M3U o evento lacancha (m3u8).
  /// En este modo no hay episodios, servidores ni idiomas que cambiar, así
  /// que la UI oculta el overlay "Siguiente episodio", los iconos prev/next
  /// y los botones de servidor e idioma.
  bool get _isLiveStream =>
      widget.isLive ||
      (widget.source.isEmpty &&
          widget.sourceUrl.isNotEmpty &&
          (widget.sourceUrl.contains('.m3u8') ||
              widget.sourceUrl.contains('.m3u')));

  /// Al navegar al siguiente/anterior episodio, el nuevo stream debe arrancar
  /// desde cero y NO reaplicar el startPosition/resume del episodio anterior.
  bool _skipResumeOnNextInit = false;

  void _forceSoftwareRestart(String url, Map<String, String> headers) {
    if (_resetRetryCount >= 4) return; // Evitar bucles infinitos
    _resetRetryCount = 4; // El valor 4 activa el modo 'hwdec: no'
    _isRecoveryFallback = true; // Activar fallback a SurfaceView si falla la textura
    _diagPosCount = 0;
    _hasResetPosition = false; // Bloqueamos historial
    
    // Capturamos la última posición buena o la de reanudación
    final currentPos = _enginePosition.inMilliseconds;
    if (currentPos > 3000) _resumePosition = currentPos;
    
    Future.delayed(const Duration(milliseconds: 300), () {
      if (mounted) _initPlayer(url, headers);
    });
  }

  void _initRemoteControl() {
    // Escuchar comandos y cambios de estado remoto
    Future.delayed(Duration.zero, () {
      if (!mounted) return;
      
      // 1. Escuchar comandos entrantes (cuando somos el RECEPTOR/TARGET)
      ref.listenManual(
        remoteControlProvider.select((s) => s.lastReceivedCommand),
        (previous, next) {
          if (next != null && next != previous) {
            _handleRemoteCommand(next);
          }
        },
      );

      // 2. Escuchar si empezamos a transmitir (cuando somos el EMISOR/CONTROLADOR)
      ref.listenManual(
        remoteControlProvider.select((s) => s.activeTargetDeviceId),
        (previous, next) {
          if (next != null && previous == null) {
            // Empezamos a transmitir: Parar local para ahorrar recursos y evitar eco
            _enginePause();
            _userHasPaused = true;
            debugPrint('[AurisRemote] Local playback paused. Entering remote mode.');
          }
        },
      );
    });
  }

  void _handleRemoteCommand(Map<String, dynamic> command) {
    if (!mounted) return;
    
    final action = command['action'];
    debugPrint('[AurisRemote] Executing action: $action');

    switch (action) {
      case RemoteAction.play:
        _enginePlay();
        break;
      case RemoteAction.pause:
        _enginePause();
        break;
      case RemoteAction.seek:
        final pos = command['position_ms'];
        if (pos != null) {
          _engineSeek(Duration(milliseconds: pos));
        }
        break;
      case RemoteAction.setVolume:
        final vol = command['volume'];
        if (vol != null) {
          setState(() {
            _volume = (vol as num).toDouble().clamp(0.0, 2.0);
            if (_volume > 0) _lastAppliedVolume = _volume;
            _applyVolume();
          });
        }
        break;
      case RemoteAction.stop:
        Navigator.of(context).pop();
        break;
      case RemoteAction.skipOpEd:
        _skipOpEd();
        break;
      case RemoteAction.switchTrack:
        final index = command['index'];
        if (index != null && index is int) {
          _switchTrack(index);
        }
        break;
      case RemoteAction.dpadUp:
        _handleVolumeStep(0.1);
        break;
      case RemoteAction.dpadDown:
        _handleVolumeStep(-0.1);
        break;
      case RemoteAction.dpadLeft:
        _skipBackward();
        break;
      case RemoteAction.dpadRight:
        _skipForward();
        break;
      case RemoteAction.dpadCenter:
        if (_engineAlive) {
          if (_enginePlaying) _enginePause(); else _enginePlay();
        }
        break;
      case RemoteAction.back:
        if (context.canPop()) context.pop();
        break;
      case RemoteAction.home:
        if (context.canPop()) {
          context.pop();
        } else {
          context.go('/');
        }
        break;
      case RemoteAction.volumeUp:
        _handleVolumeStep(0.1);
        break;
      case RemoteAction.volumeDown:
        _handleVolumeStep(-0.1);
        break;
      case RemoteAction.mute:
        // Igual que el botón local: guarda/restaura el volumen previo.
        _toggleMute();
        break;
    }
  }

  void _reportStatusToRemote() {
    if (!_engineAlive || !mounted) return;
    
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastRemoteUpdateMs < 3000) return;
    _lastRemoteUpdateMs = now;

    ref.read(remoteControlProvider.notifier).updateStatus(
      mediaTitle: widget.title,
      mediaSource: _currentSource,
      mediaUrl: _currentSourceUrl,
      metadataTitle: widget.metadataTitle,
      posterUrl: widget.posterUrl,
      bannerUrl: widget.bannerUrl,
      logoUrl: widget.logoUrl,
      category: widget.category,
      year: null, 
      positionMs: _enginePosition.inMilliseconds,
      durationMs: _engineDuration.inMilliseconds,
      isPlaying: _enginePlaying,
      volume: _volume,
      availableTracks: _allTracks.map((t) => {
        'label': t.label,
        'url': t.url,
        'quality': t.quality,
      }).toList(),
      selectedTrackIndex: _selectedTrackIndex,
    );
  }

  Widget _buildCastIcon(double iconSize, {Color? color}) {
    final remoteState = ref.watch(remoteControlProvider);
    final castState = ref.watch(chromecastProvider);
    final activeTargetId = remoteState.activeTargetDeviceId;
    final isCasting = activeTargetId != null || castState.isCasting;
    
    Color iconColor = color ?? Colors.white;
    if (isCasting) {
      iconColor = AurisPalette.brand;
    }

    return _buildCircularButton(
      icon: AurisIcons.cast,
      onTap: _showCastPicker,
      size: _isMobileDevice ? iconSize + 16 : 44, // Senior Fix: Unificado a 44px con Play
      fill: isCasting,
      backgroundColor: _isMobileDevice ? Colors.transparent : null,
      iconSize: _isMobileDevice ? iconSize : 30, // Unificado a 30px
      iconColor: iconColor,
    );
  }

  // ==================================================================
  // Chromecast NATIVO (Google Cast SDK Android) — sesión del receptor
  // ==================================================================

  void _initCast() {
    Future.delayed(Duration.zero, () {
      if (!mounted || _isDisposed) return;
      ref.listenManual(
        chromecastProvider,
        (previous, next) => _handleCastStateChanged(previous, next),
      );
    });
  }

  void _handleCastStateChanged(CastState? previous, CastState next) {
    if (!mounted || _isDisposed) return;
    final bool wasCasting = previous?.phase == CastPhase.casting;
    final bool isCasting = next.phase == CastPhase.casting;

    if (isCasting && !wasCasting) {
      _enforcePortraitOrientation();
      _beginChromecastSession(next.device);
    } else if (wasCasting && !isCasting) {
      _enforceLandscapeOrientation();
      // La sesión nativa terminó (disconnect/stop desde Google o el app).
      _endChromecastSession(next.finalPositionMs, next.finalDurationMs);
    } else if (isCasting) {
      // Sync de progreso remoto → "Continuar viendo" sigue contando.
      final media = next.media;
      if (media.loaded && media.durationMs > 0) {
        _lastCastDurationMs = media.durationMs;
        _updateHistory(positionMs: media.positionMs, durationMs: media.durationMs);
      }
    }
  }

  Future<void> _beginChromecastSession(CastDeviceInfo? device) async {
    if (!mounted || _isDisposed) return;
    debugPrint('[AurisCast] Session started: ${device?.name}');

    // Streams con cabeceras no son castables directamente: se re-sirven por el
    // proxy HTTP local del móvil, así que usamos el stream YA RESUELTO (con
    // sus headers) en vez de la URL fuente (que puede ser una página HTML).
    final url = _currentStreamUrl.isNotEmpty ? _currentStreamUrl : _currentSourceUrl;
    final headers = _currentStreamUrl.isNotEmpty
        ? _currentStreamHeaders
        : const <String, String>{};
    final canCast = url.isNotEmpty &&
        _engineAlive &&
        !_isCurrentTrackEmbed(_allTracks) &&
        _currentSource != 'YouTube';

    if (!canCast) {
      ref.read(chromecastProvider.notifier).stopCasting();
      if (mounted && !_isDisposed) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            backgroundColor: AurisPalette.brand,
            content: Text(
                'La fuente actual no se puede transmitir. Abre una fuente directa para castear.',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        );
      }
      return;
    }

    final wasPlaying = _enginePlaying;
    _castWasPlaying = wasPlaying;
    // El player local queda en pausas mientras castea (como el modo remoto).
    _userHasPaused = true;
    await _enginePause();

    final startMs = _enginePosition.inMilliseconds;
    final subtitle = _episodeLabel();
    final artwork = widget.bannerUrl ?? widget.posterUrl;

    await ref.read(chromecastProvider.notifier).loadMedia(
      url: url,
      headers: headers.isEmpty ? null : headers,
      startMs: startMs,
      title: _displayTitle,
      subtitle: subtitle,
      imageUrl: (artwork != null && artwork.isNotEmpty)
          ? ApiEndpoints.proxyImage(artwork)
          : null,
    );

    await _wakeLockChannel.invokeMethod('acquire');

    // Durante el cast nativo la notificación la gestiona el SDK de Cast (incluye
    // el botón de cast para cambiar de dispositivo); la nuestra se oculta.
    audioHandler.detach();

  }

  /// Handback: el Chromecast terminó/desconectó → retomar local desde la
  /// Handback: el Chromecast terminó/desconectó → retomar local desde la
  /// última posición remota (si estaba reproduciendo, con autoplay).
  void _endChromecastSession(int positionMs, int durationMs) {
    if (!mounted || _isDisposed) return;
    debugPrint('[AurisCast] Session ended at $positionMs');

    _chromecastStatusSub?.close();
    _chromecastStatusSub = null;
    audioHandler.detach();
    _wakeLockChannel.invokeMethod('release');

    _enforceLandscapeOrientation();

    final resume = positionMs > 3000 ? positionMs : _resumePosition;
    final duration = durationMs > 0 ? durationMs : _lastCastDurationMs;
    if (resume > 3000) {
      _updateHistory(positionMs: resume, durationMs: duration, force: true);
    }

    if (_engineAlive) {
      setState(() {
        _resumePosition = resume;
        _userHasPaused = !_castWasPlaying;
      });
      if (resume > 3000) {
        _engineSeek(Duration(milliseconds: resume)).then((_) {
          if (_castWasPlaying && mounted && !_isDisposed) {
            _enginePlay();
          }
        });
      } else if (_castWasPlaying) {
        _enginePlay();
      }
    } else {
      setState(() {
        _resumePosition = resume;
        _hasInitialized = false;
        _isLoading = true;
        _userHasPaused = !_castWasPlaying;
      });
    }

    // Al terminar el cast nativo, la reproducción local se reanuda: volver a
    // mostrar la notificación media propia.
    if (_player != null) {
      audioHandler.attach(
        _player!,
        title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
        artist: widget.category,
        artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
            ? widget.bannerUrl
            : widget.posterUrl,
      );
    } else if (_exoPlayer != null) {
      audioHandler.attachExo(
        _exoPlayer!,
        title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
        artist: widget.category,
        artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
            ? widget.bannerUrl
            : widget.posterUrl,
      );
    }

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        backgroundColor: AurisPalette.brand,
        content: Text('Transmisión terminada. Recuperando reproducción local...',
            style: TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  /// Sheet / TwoPanel unificado: Chromecast nativo + dispositivos AurisTV.
  void _showCastPicker() {
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    if (isLandscape || _isMobileDevice) {
      setState(() {
        _activeOverlay = _activeOverlay == PlayerOverlay.cast
            ? PlayerOverlay.none
            : PlayerOverlay.cast;
        _showControls = true;
        _startHideTimer();
      });
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastPickerSheet(
        onConnectAurisDevice: (device) => _beginAurisCast(device),
      ),
    );
  }

  Widget _buildCastSelectorContent({bool isSidebar = true}) {
    return CastPickerContent(
      isSidebar: isSidebar,
      onConnectAurisDevice: (device) {
        setState(() => _activeOverlay = PlayerOverlay.none);
        _beginAurisCast(device);
      },
      onClose: () {
        setState(() => _activeOverlay = PlayerOverlay.none);
        _startHideTimer();
      },
    );
  }

  // ==================================================================
  // Cast a dispositivo AurisTV (receptor propio vía Supabase)
  // ==================================================================

  /// Cast elegido en la ficha de contenido (el picker abrió este player con
  /// `castTarget`). El stream ya está resuelto: se reutiliza exactamente el
  /// flujo del botón de cast para mandar url + headers reales a la TV.
  Future<void> _maybeAutoCast() async {
    final targetId = widget.castTargetId;
    if (targetId == null || _autoCastHandled || !mounted || _isDisposed) return;
    _autoCastHandled = true;

    RemoteDevice? device;
    try {
      device = ref
          .read(remoteControlProvider)
          .availableDevices
          .firstWhere((d) => d.id == targetId);
    } catch (_) {
      device = null;
    }
    // LAN: el listado fusionado puede no tenerlo aún; se reconstruye del beacon.
    device ??= ref.read(localCastProvider.notifier).remoteDeviceFor(targetId);
    if (device == null) return;

    await _beginAurisCast(device);
  }

  /// Conecta el stream RESUELTO actual al dispositivo destino: envía
  /// `open_media` con url + headers + posición para que su player (media_kit/mpv)
  /// reproduzca la MISMA fuente con las mismas cabeceras HTTP (Referer/UA).
  /// Luego pausa el player local y entra en modo remoto (overlay existente).
  Future<void> _beginAurisCast(RemoteDevice device) async {
    if (!mounted || _isDisposed) return;

    // FIX AURI1000: `_currentSourceUrl` puede ser la PÁGINA fuente (p.ej.
    // https://ww3.gnulahd.nu/ver/sonrie-2022/), que mpv recibe como HTML →
    // "Failed to recognize file format". El stream directo que mpv realmente
    // reproduce es `_currentStreamUrl` (con `_currentStreamHeaders`); solo
    // caemos a la fuente si el stream resuelto quedó vacío.
    final url = _currentStreamUrl.isNotEmpty ? _currentStreamUrl : _currentSourceUrl;
    final canCast = url.isNotEmpty &&
        _engineAlive &&
        !_isCurrentTrackEmbed(_allTracks) &&
        _currentSource != 'YouTube';

    if (!canCast) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: AurisPalette.brand,
          content: Text(
              'La fuente actual no se puede transmitir. Abre una fuente directa.',
              style: TextStyle(fontWeight: FontWeight.bold)),
        ),
      );
      return;
    }

    final posMs = _enginePosition.inMilliseconds;
    final wasPlaying = _enginePlaying;

    ref.read(remoteControlProvider.notifier).setActiveTarget(device.id);
    _sendRemoteAction(device, RemoteAction.openMedia, {
      'params': {
        'contentId': widget.contentId,
        // Stream ya resuelto: el receptor NO re-extrae; reproduce exactamente
        // la misma pista con las mismas cabeceras (direct=1 en el receptor).
        'url': url,
        'headers': jsonEncode(_currentStreamHeaders),
        'direct': '1',
        // Marca de sesión espejo: la TV no escribe historial aunque la fuente
        // deje de llegar resuelta (cae a re-extracción).
        'cast': '1',
        'source': _currentSource,
        if (_currentEpisode != null) 'episode': _currentEpisode!,
        if (widget.season != null) 'season': widget.season.toString(),
        'metadataTitle': widget.metadataTitle ?? '',
        'banner': widget.bannerUrl ?? '',
        'category': widget.category ?? '',
        'title': widget.title ?? '',
        'posterUrl': widget.posterUrl ?? '',
        'startPosition': posMs > 3000 ? posMs.toString() : '0',
      },
    });

    _enforcePortraitOrientation();
    setState(() {
      _aurisCastTargetId = device.id;
      _aurisWasPlaying = wasPlaying;
      _userHasPaused = true;
    });

    _wakeLockChannel.invokeMethod('acquire');

    final aurisSub = ref.listenManual(remoteControlProvider, (prev, next) {
      if (_aurisCastTargetId == null) return;
      RemoteDevice? dev;
      try {
        dev = next.availableDevices.firstWhere((d) => d.id == _aurisCastTargetId);
      } catch (_) {
        dev = null;
      }
      if (dev == null) return;
      audioHandler.updateRemoteState(
        playing: dev.isPlaying,
        position: Duration(milliseconds: dev.positionMs),
        duration: Duration(milliseconds: dev.durationMs),
      );
    });
    _aurisCastStatusSub = aurisSub;
    audioHandler.attachRemote(
      title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
      artist: widget.category,
      artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
          ? widget.bannerUrl
          : widget.posterUrl,
      playing: _aurisWasPlaying,
      position: Duration(milliseconds: posMs),
      duration: _engineDuration,
      onPlay: () async => _sendRemoteAction(device, RemoteAction.play),
      onPause: () async => _sendRemoteAction(device, RemoteAction.pause),
      onSeek: (pos) async => _sendRemoteAction(
          device, RemoteAction.seek, {'position_ms': pos.inMilliseconds}),
      onStop: () async => _endAurisCastSession(),
    );
    // Emitter owns the history: mientras la sesión viva, el progreso que
    // reporta el receptor alimenta el historial del emisor (10 s cadencia,
    // el propio _updateHistory throttling a 1 s el persist al provider).
    _aurisHistorySyncTimer?.cancel();
    _aurisHistorySyncTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted || _isDisposed || _aurisCastTargetId == null) return;
      RemoteDevice? t;
      try {
        t = ref
            .read(remoteControlProvider)
            .availableDevices
            .firstWhere((d) => d.id == _aurisCastTargetId);
      } catch (_) {
        t = null;
      }
      // Sin posición aún (receptor abriendo el player): nada que guardar.
      if (t == null || t.positionMs < 1000) return;
      _updateHistory(positionMs: t.positionMs, durationMs: t.durationMs);
    });
    await _enginePause();
  }

  /// Handback: el cast a la TV terminó (desvinculación/stop del receptor) →
  /// retomar la reproducción local desde la última posición reportada por el
  /// receptor. El stream local sigue cargado (solo lo pausamos), así que basta
  /// seek + play sin re-inicializar nada.
  void _endAurisCastSession() {
    _enforceLandscapeOrientation();
    _aurisCastStatusSub?.close();
    _aurisCastStatusSub = null;
    audioHandler.detach();
    _wakeLockChannel.invokeMethod('release');
    final targetId = _aurisCastTargetId;
    _aurisCastTargetId = null;
    _aurisHistorySyncTimer?.cancel();
    _aurisHistorySyncTimer = null;
    if (!mounted || _isDisposed) return;

    final devices = ref.read(remoteControlProvider).availableDevices;
    RemoteDevice? target;
    try {
      target = devices.firstWhere((d) => d.id == targetId);
    } catch (_) {
      target = null;
    }

    final resume = (target != null && target.positionMs > 3000)
        ? target.positionMs
        : _resumePosition;
    final duration = (target != null && target.durationMs > 0)
        ? target.durationMs
        : _engineDuration.inMilliseconds;

    if (resume > 3000) {
      _updateHistory(positionMs: resume, durationMs: duration, force: true);
    }

    if (_engineAlive) {
      setState(() => _userHasPaused = !_aurisWasPlaying);
      final resumeFuture = resume > 3000
          ? _engineSeek(Duration(milliseconds: resume))
          : Future<void>.value();
      resumeFuture.then((_) {
        if (_aurisWasPlaying && mounted && !_isDisposed) {
          _enginePlay();
        }
      });
    }

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        backgroundColor: AurisPalette.brand,
        content: Text('Transmisión terminada. Retomando reproducción local...',
            style: TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  /// Observa la desvinculación del target del cast propio para hacer handback.
  void _initAurisCastHandback() {
    Future.delayed(Duration.zero, () {
      if (!mounted || _isDisposed) return;
      ref.listenManual(
        remoteControlProvider.select((s) => s.activeTargetDeviceId),
        (previousTargetId, nextTargetId) {
          if (!mounted || _isDisposed || _aurisCastTargetId == null) return;
          if (previousTargetId == _aurisCastTargetId &&
              nextTargetId != _aurisCastTargetId) {
            _endAurisCastSession();
          }
        },
      );
    });
  }

  void _applyVolume() {
    if (kIsWeb) {
      if (_volume <= 1.0) {
        // Modo Estándar: Usar volumen nativo y ganancia neutra
        _engineSetVolume(_volume * 100);
        WebUtils.applyAudioBoost(1.0);
      } else {
        // Modo Boost: Volumen nativo al máximo y usar GainNode para el extra
        _engineSetVolume(100.0);
        WebUtils.applyAudioBoost(_volume);
      }
      return;
    }

    if (_volume <= 1.0) {
      final double safeVol = double.parse(_volume.toStringAsFixed(2));
      VolumeController().setVolume(safeVol);
      _engineSetVolume(100.0);
    } else {
      VolumeController().setVolume(1.0);
      _engineSetVolume(_volume * 100);
    }
  }

  void _updateHistory({required int positionMs, required int durationMs, bool force = false}) {
    if (_isDisposed) return;
    if (widget.contentId.isEmpty || _historyNotifier == null || _isOpEd || _isTrailer) return;

    // Senior Performance Fix: Throttling de guardado en base de datos.
    // Solo guardamos si es 'force' o si han pasado 1s desde el último movimiento.
    if (!force) {
      _historySaveTimer?.cancel();
      _historySaveTimer = Timer(const Duration(seconds: 1), () {
        if (!mounted || _isDisposed) return;
        _performHistoryUpdate(positionMs, durationMs, force: false);
      });
      return;
    }

    _performHistoryUpdate(positionMs, durationMs, force: true);
  }

  void _performHistoryUpdate(int positionMs, int durationMs, {bool force = false}) {
    // Tras dispose el ref muere (StateError en _assertNotDisposed): el guardado
    // final usa _finalSaveOnDispose (sin ref). Esto reventaba el frame al
    // entrar a PiP nativo (el árbol entero se desmonta a PipVideoContainer).
    if (_isDisposed) return;
    // Banner del episodio: 1) lista sincronizada del provider global, 2) estado
    // directo de episodios (no depende del timing del sync), 3) backdrop.
    // Sin el paso 2, si los episodios aún no se sincronizaban al guardar, la
    // tarjeta quedaba con backdrop aunque la lista ya estaba cargada.
    String? episodeThumb;
    String? episodeTitle;
    try {
      final notifier = ref.read(activePlayerProvider.notifier);
      episodeThumb = notifier.resolveEpisodeBanner();
      if (episodeThumb == null || episodeThumb == widget.bannerUrl) {
        final epsData = ref
            .read(episodesProvider(EpisodesParams(
              url: _seriesListUrl,
              source: widget.source,
              title: widget.title,
              season: widget.season,
            )))
            .valueOrNull;
        final info = notifier.episodeInfoFor(_activeEpisode,
            _enrichedEpisodes(epsData?.episodes ?? const []));
        if (info?.thumbnail != null && info!.thumbnail!.isNotEmpty) {
          episodeThumb = info.thumbnail;
        }
        episodeTitle = info?.title;
      } else {
        episodeTitle =
            notifier.episodeInfoFor(_activeEpisode)?.title;
      }
    } catch (_) {}
    // Cachear lo resuelto para el guardado final en dispose (sin ref).
    // Solo se pisa con valores reales: un null posterior (lista aún no
    // cargada) no debe borrar el título ya resuelto.
    if (episodeTitle != null && episodeTitle.isNotEmpty) {
      _lastResolvedEpisodeTitle = episodeTitle;
    }
    final _resolvedBanner = episodeThumb ?? widget.bannerUrl;
    if (_resolvedBanner != null && _resolvedBanner.isNotEmpty) {
      _lastResolvedEpisodeBanner = _resolvedBanner;
    }
    _historyNotifier!.updatePosition(
      contentId: widget.contentId,
      season: widget.season,
      episode: _activeEpisode,
      positionMs: positionMs,
      durationMs: durationMs,
      title: widget.title,
      metadataTitle: widget.metadataTitle,
      posterUrl: widget.posterUrl,
      // Banner del episodio en curso (no el backdrop crudo): ver arriba.
      bannerUrl: episodeThumb ?? widget.bannerUrl,
      episodeTitle: episodeTitle,
      kind: widget.kind,
      year: widget.year,
      logoUrl: widget.logoUrl,
      category: widget.category,
      source: widget.source,
      url: _currentSourceUrl,
      alternativeSources: ref.read(activeContentSourcesProvider),
      totalEpisodes: widget.totalEpisodes,
      force: force,
    );
  }

  /// Guardado final en dispose SIN usar ref (el ref muere con el widget y
  /// cualquier ref.read lanza StateError). Usa el notifier capturado (vive en
  /// el container global) y los últimos valores resueltos cacheados.
  void _finalSaveOnDispose(int positionMs, int durationMs) {
    try {
      final hn = _historyNotifier;
      if (hn == null) return;
      hn.updatePosition(
        contentId: widget.contentId,
        season: widget.season,
        episode: _activeEpisode,
        positionMs: positionMs,
        durationMs: durationMs,
        title: widget.title,
        metadataTitle: widget.metadataTitle,
        posterUrl: widget.posterUrl,
        bannerUrl: _lastResolvedEpisodeBanner ?? widget.bannerUrl,
        episodeTitle: _lastResolvedEpisodeTitle,
        kind: widget.kind,
        year: widget.year,
        logoUrl: widget.logoUrl,
        category: widget.category,
        source: widget.source,
        url: _currentSourceUrl,
        alternativeSources: _groupedSources.values.expand((e) => e).toList(),
        totalEpisodes: widget.totalEpisodes,
        force: true,
      );
      hn.flush();
    } catch (_) {}
  }

  PlaybackHistoryNotifier? _historyNotifier;
  // Tras dispose el ref muere: estas banderas/datos permiten el guardado
  // final sin ref (ver _finalSaveOnDispose). Sin esto, entrar a PiP nativo
  // (desmonta todo el árbol) lanzaba StateError en finalizeTree.
  bool _isDisposed = false;
  String? _lastResolvedEpisodeTitle;
  String? _lastResolvedEpisodeBanner;
  late PlaybackPolicy _policy;
  final ValueNotifier<bool> _showNextNotifier = ValueNotifier<bool>(false);
  late DateTime _screenInitTime;
  int _autoplayCountdown = -1;
  bool _isAutoplayResume = false;
  /// Hay un historial pendiente de reanudar, pero el countdown no se muestra
  /// hasta que `open()`/seek terminan. Si se muestra antes, el usuario pulsa
  /// "Reanudar" sobre un player que aún no está listo y la UI queda congelada.
  bool _resumeCountdownPending = false;
  Timer? _autoplayTimer;
  int _lastFrameMs = 0;
  DateTime? _lastManualSeekTime;
  int _lastStablePositionMs = 0;
  int _lastUiPersistenceMs = 0;
  int _lastRemoteUpdateMs = 0;

  // Senior Chromecast: estado del handback nativo (Google Cast).
  // Si el usuario estaba reproduciendo localmente antes de conectar el
  // Chromecast, al cortar la sesión se retoma autoplay desde la posición
  // remota; si estaba en pausa, la local queda en pausa.
  bool _castWasPlaying = false;
  int _lastCastDurationMs = 0;

  // Cast propio a dispositivo AurisTV (receptor vía Supabase). Si el usuario
  // estaba reproduciendo localmente, al desvincular el target se retoma con
  // autoplay desde la última posición reportada por el receptor.
  String? _aurisCastTargetId;
  ProviderSubscription<CastState>? _chromecastStatusSub;
  ProviderSubscription<RemoteControlState>? _aurisCastStatusSub;
  bool _aurisWasPlaying = false;
  /// Cast pedido desde la ficha de contenido: se dispara una sola vez, cuando
  /// el player ya tiene el stream resuelto.
  bool _autoCastHandled = false;
  /// Sync de historial durante el cast propio: el EMISOR es dueño del
  /// progreso (la TV solo espeja), así que mientras la sesión viva el móvil
  /// persiste periódicamente la posición reportada por el receptor
  /// (polling /cast/status o Supabase, según transporte).
  Timer? _aurisHistorySyncTimer;
  Timer? _bufferingDebounceTimer;
  // Senior Continuity Shield: Usar la llave global del provider para evitar reconstrucciones del hardware
  late final GlobalKey _videoKey;
  
  // Senior Recovery State
  int _resetRetryCount = 0;
  int _diagPosCount = 0;

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription<PlayerLog>? _logSubscription;
  StreamSubscription<bool>? _playingSubscription;
  StreamSubscription<Tracks>? _tracksSubscription;
  /// Marca el stream para el que ya elegimos audio (evita re-forzar si el
  /// usuario cambia de pista manualmente).
  String? _audioAutoSelectedForUrl;
  Timer? _loadWatchdogTimer;
  String? _playbackError;
  String _lastVideoUrl = '';
  Map<String, String> _lastVideoHeaders = const {};
  // Contador de refreshes de extract por URLs firmadas expiradas (vimeos rota
  // host+tokens por extract). Máx 2 re-extracciones con backoff; después, UI error.
  int _extractRefreshCount = 0;
  static const int _kMaxExtractRefresh = 2;

  static const _volumeControlChannel = MethodChannel('auristv/volume');
  static const _wakeLockChannel = MethodChannel('auristv/wakelock');
  static const _orientationChannel = MethodChannel('auristv/orientation');

  bool get _isCastOrRemoteActive {
    final castState = ref.read(chromecastProvider);
    final bool isCasting = castState.phase == CastPhase.casting && castState.device != null;
    final bool isAurisRemote = _aurisCastTargetId != null;
    return isCasting || isAurisRemote;
  }

  void _enforcePortraitOrientation() {
    if (!_isMobileDevice) return;
    try {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);
      if (Platform.isAndroid) {
        _orientationChannel.invokeMethod('setOrientationPortrait');
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } catch (_) {}
  }

  void _enforceLandscapeOrientation() {
    if (!_isMobileDevice) return;
    try {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      if (Platform.isAndroid) {
        _orientationChannel.invokeMethod('setOrientationLandscape');
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (_) {}
  }

  void _syncOrientationForCurrentMode() {
    if (!_isMobileDevice) return;
    if (_isCastOrRemoteActive) {
      _enforcePortraitOrientation();
    } else {
      _enforceLandscapeOrientation();
    }
  }

  /// Adquiere el wake lock para mantener la pantalla encendida.
  /// Solo funciona en Android, en otras plataformas es un no-op.
  Future<void> _acquireWakeLock() async {
    if (!_isMobileDevice || !Platform.isAndroid) return;
    try {
      await _wakeLockChannel.invokeMethod('acquire');
    } catch (e) {
      debugPrint('[WakeLock] Error acquiring: $e');
    }
  }

  /// Libera el wake lock para permitir que la pantalla se apague.
  /// Solo funciona en Android, en otras plataformas es un no-op.
  Future<void> _releaseWakeLock() async {
    if (!_isMobileDevice || !Platform.isAndroid) return;
    try {
      await _wakeLockChannel.invokeMethod('release');
    } catch (e) {
      debugPrint('[WakeLock] Error releasing: $e');
    }
  }
  
  @override
  void initState() {
    super.initState();
    // listenManual (no ref.listen): en initState el ref aún no admite listen
    // (StateError en finalizeTree). Se cierra en dispose.
    _uiStateSub = ref.listenManual(
        activePlayerProvider.select((s) => s.uiState), (previous, next) {
      if (next == PlayerUIState.full && mounted) {
        _syncOrientationForCurrentMode();
      }
    });
    _syncOrientationForCurrentMode();
    // PiP lo gobierna SOLO el overlay (pipReady: mini/full + item + url).
    // Forzar true aquí abría PiP sin stream (player recién abierto / sin url).
    PipService.setPlayerActive(true);
    _videoKey = ref.read(activePlayerProvider).videoKey;
    _screenInitTime = DateTime.now();
    WidgetsBinding.instance.addObserver(this);
    
    _isMobileDevice = true;

    final activePlayer = ref.read(activePlayerProvider);
    final bool isSameEpisode = activePlayer.currentItem?.id == widget.contentId && activePlayer.episode == widget.episode;

    // Cambio desde el watch embebido: llega el stream ya resuelto y, con
    // ExoPlayer, el motor que está sonando. Adoptarlo evita re-extraer la
    // fuente, reabrir el stream y mostrar el spinner de "Conectando...".
    final bool hasRouteStream = widget.initialStreamUrl?.isNotEmpty == true;
    // Al volver de PiP el motor que dejó esta misma pantalla sigue siendo el
    // activo: se adopta aunque dentro del fullscreen se hubiera cambiado de
    // calidad (stream distinto al de la ruta), en vez de dejar dos motores
    // sonando a la vez.
    final bool handoffEngineLive = PlaybackHandoff.engine != null &&
        identical(
            PlaybackHandoff.engine, mobile_exo.AurisExoPlayer.active.value);
    // Con el motor vivo se usa el stream que realmente está sonando (pudo
    // cambiar de calidad dentro del fullscreen), no el de la ruta original.
    final String handoffStream =
        (handoffEngineLive && PlaybackHandoff.streamUrl.isNotEmpty)
            ? PlaybackHandoff.streamUrl
            : (widget.initialStreamUrl ?? '');
    // Solo se adopta si la cesión corresponde a ESTE stream (una cesión vieja
    // de otro episodio no debe reutilizarse).
    final bool handoffMatches = hasRouteStream &&
        (PlaybackHandoff.streamUrl.isEmpty ||
            PlaybackHandoff.streamUrl == handoffStream ||
            handoffEngineLive);
    final mobile_exo.AurisExoPlayer? adoptedEngine =
        (_useExoEngine && handoffMatches) ? PlaybackHandoff.engine : null;
    // Cesión de un player que no venía del watch (p. ej. dejada al entrar a
    // PiP): el motor es de esta sesión y se libera al cerrarla.
    final bool handoffOwnedBySession =
        handoffMatches && PlaybackHandoff.disposeWhenReleased;
    final Map<String, String> handoffHeaders = handoffMatches
        ? (widget.initialStreamHeaders ?? PlaybackHandoff.headers)
        : const <String, String>{};
    PlaybackHandoff.clear();

    final bool isResumingSession = activePlayer.uiState != PlayerUIState.none &&
        ((activePlayer.player != null && (isSameEpisode || activePlayer.url == widget.sourceUrl)) ||
            adoptedEngine != null ||
            (handoffMatches && activePlayer.player != null && activePlayer.url == handoffStream));
    final currentSources = ref.read(activeContentSourcesProvider);

    // Senior Fix: uiState full sincrónico para que primer build ya sea isFull y dispare extract
    Future.microtask(() {
      if (mounted) {
        try { ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.full); } catch (_) {}
      }
    });

    // Senior Restoration Logic: Sincronizar con el Player Global de forma segura (Post Frame)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;

      if (isResumingSession) {
        // Sincronizar el idioma y calidades finales para la UI
        if (_allTracks.isNotEmpty) {
          final track = _allTracks[_selectedTrackIndex < _allTracks.length ? _selectedTrackIndex : 0];
          setState(() {
             _currentLanguage = trackQualityType(track.quality) == 'SUB' ? 'SUB' : 'LAT';
             _qualityOptions = track.qualities;
          });
        }

        // Sincronizar el provider de fuentes para que otras pantallas lo vean si es necesario
        if (activePlayer.availableSources.isNotEmpty) {
           ref.read(activeContentSourcesProvider.notifier).state = activePlayer.availableSources;
        }

        ref.read(activePlayerProvider.notifier).setUiState(PlayerUIState.full);
      } else {
        // Solo inicialización directa para fuentes directas (YouTube/Themes) o sin source
        // Para fuentes normales (JKAnime etc) el extract en _buildMainContent se encarga
        final bool isDirect = widget.source.isEmpty && widget.sourceUrl.isNotEmpty;
        if (isDirect) {
          ref.read(activePlayerProvider.notifier).initPlayerIfNeeded();
          final newState = ref.read(activePlayerProvider);
          if (mounted) {
            setState(() {
              _player = newState.player;
              _controller = newState.controller;
            });
            _initPlayer(widget.sourceUrl, widget.initialHeaders ?? const {});
          }
        }
      }
    });

    // En directo (listas M3U) no se persiste historial: sin "Continuar viendo".
    _historyNotifier = widget.isLive
        ? null
        : ref.read(playbackHistoryStateProvider.notifier);

    _syncOrientationForCurrentMode();
    
    // Senior Immersive Fix: Usar immersiveSticky para máxima compatibilidad con notch
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ));
    
    ScreenBrightnessController.getBrightness().then((b) {
      if (mounted) {
        setState(() {
          // Senior Fix: Si el usuario ya está moviendo el dedo, no pisamos su valor.
          // Pero si todavía no ha tocado, sincronizamos con el sistema real.
          if (_isBrightnessGesture == null) {
            _brightness = b;
            _lastAppliedBrightness = b;
          }
        });
      }
    });

    VolumeController().getVolume().then((v) {
      if (mounted) setState(() => _volume = v);
    });
    VolumeController().showSystemUI = false;
    
    _volumeControlChannel.invokeMethod('setIntercept', {'enabled': true});

    _volumeSubscription = VolumeController().listener((v) {
      if (_lastManualVolumeTime != null && 
          DateTime.now().difference(_lastManualVolumeTime!).inMilliseconds < 1500) return;

      if (mounted) {
        // Ignorar eventos iniciales de sincronización del sistema (cooldown de 2s)
        if (DateTime.now().difference(_screenInitTime).inSeconds < 2) {
          _volume = v;
          return;
        }

        if (_volume > 1.0 && v >= 0.99) return;

        setState(() {
          _volume = v;
          _showVolumeIndicator = true;
          _showBrightnessIndicator = false;
        });
        _indicatorTimer?.cancel();
        _indicatorTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => _showVolumeIndicator = false);
        });
        _engineSetVolume(100.0);
      }
    });
    
    _currentSourceUrl = widget.sourceUrl;
    _currentSource = widget.source;
    _currentServerName = widget.serverName;
    _currentEpisode = widget.episode;

    _policy = PlaybackPolicyResolver.resolve(
      PlaybackPolicyResolver.fromString(widget.category ?? 'anime')
    );

    _initRemoteControl();
    _initCast();
    _initAurisCastHandback();

    // Senior Bridge Listener: Escuchar señales de botones físicos desde Android
    _volumeControlChannel.setMethodCallHandler((call) async {
      if (call.method == 'volumeUp') _handleVolumeStep(0.05);
      else if (call.method == 'volumeDown') _handleVolumeStep(-0.05);
    });

    // Senior Restoration: Si ya venimos de una sesión activa, marcamos inicialización
    // síncronamente para bloquear extracciones redundantes en el primer build.
    // Clave del miniplayer continuo: reusa player/tracks/episodios/servidores sin pausa.
    if (isResumingSession) {
      _hasInitialized = true;
      _isLoading = false;
      _player = activePlayer.player;
      _controller = activePlayer.controller;

      // Motor cedido por el watch: se enganchan sus streams y la notificación
      // y el vídeo sigue pintando en la superficie nueva sin reabrir nada.
      if (adoptedEngine != null) {
        _exoPlayer = adoptedEngine;
        _adoptedExoEngine = true;
        _exoEngineOwnedBySession = handoffOwnedBySession;
        _adoptedStreamUrl = handoffStream;
        PlaybackHandoff.adoptedByFullscreen = true;
        _setupExoListeners();
        audioHandler.attachExo(
          adoptedEngine,
          title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
          artist: widget.category,
          artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
              ? widget.bannerUrl
              : widget.posterUrl,
        );
      }
      if (handoffStream.isNotEmpty) {
        _currentStreamUrl = handoffStream;
        _currentStreamHeaders = handoffHeaders;
        _lastVideoUrl = handoffStream;
        _lastVideoHeaders = handoffHeaders;
      }
      if (widget.startPosition != null && widget.startPosition! > 0) {
        _resumePosition = widget.startPosition!;
      }
      // Nada que cargar: el frame ya está en pantalla.
      _hasResetPosition = true;
      _holdingFirstFrame = false;
      if (_useNativeMobileSurface) {
        // Al volver de mini/PiP la superficie anterior se destruyó; la nueva
        // debe montarse ya para que su callback reenganche el wid.
        _controller = null;
        _mobileSurfaceMounted = true;
      }
      _allTracks = activePlayer.availableTracks;
      _selectedTrackIndex = activePlayer.selectedTrackIndex;
      _extractTracks = _allTracks.where((t) => !t.isEmbed).toList();

      if (_allTracks.isNotEmpty) {
        final t = _allTracks[_selectedTrackIndex < _allTracks.length ? _selectedTrackIndex : 0];
        _currentLanguage = trackQualityType(t.quality) == 'SUB' ? 'SUB' : 'LAT';
        if (trackQualityType(t.quality) == 'CAST') _currentLanguage = 'CAST';
      }
      final Map<String, List<SearchResult>> grouped = {};
      for (final r in activePlayer.availableSources) {
        final sName = simplifySourceName(r.source);
        grouped.putIfAbsent(sName, () => []).add(r);
      }
      _groupedSources = grouped;
      if (_allTracks.isNotEmpty) {
        final cur = _allTracks[_selectedTrackIndex < _allTracks.length ? _selectedTrackIndex : 0];
        _qualityOptions = cur.qualities;
        _currentStreamUrl = cur.url;
        _currentStreamHeaders = cur.headers;
        if (_qualityOptions.length <= 1) _selectedQuality = 'auto';
      }
      if (activePlayer.source != null && activePlayer.source!.isNotEmpty) {
        _currentSource = activePlayer.source!;
        _currentServerName = simplifySourceName(activePlayer.source!);
      }
      if (activePlayer.url != null && activePlayer.url!.isNotEmpty) {
        _currentSourceUrl = activePlayer.url!;
      }
    }

    // Senior Restoration: Si el provider de fuentes está vacío (viniendo de "Continuar Viendo"),
    // intentamos restaurarlo desde el historial persistido para permitir cambio de servidor.
    // [Trailer Fix] Los tráilers no necesitan buscar alternativas ni restaurar fuentes.
    if (!isResumingSession && currentSources.isEmpty && !_isTrailer) {
      final history = _historyNotifier?.getProgress(widget.contentId, widget.season, _activeEpisode);
      if (history?.alternativeSources != null && history!.alternativeSources!.isNotEmpty) {
        // Senior Fix: Usar addPostFrameCallback para evitar errores de modificación durante build
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ref.read(activeContentSourcesProvider.notifier).state = history.alternativeSources!;
            // Senior Fix: Regenerar la lista de servidores una vez restaurados del historial
            _findAlternatives();
          }
        });
      }
    }

    if (!isResumingSession) {
      if (widget.sourceUrl.isNotEmpty && widget.source.isEmpty) {
        _hasInitialized = true;
        _initPlayer(widget.sourceUrl, widget.initialHeaders ?? const {});
      }
      if (!_isTrailer) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _findAlternatives();
        });
      }
    }
    
    _startHideTimer();
  }

  void _findAlternatives() {
    final sources = ref.read(activeContentSourcesProvider);
    List<SearchResult> effective = sources;

    // Senior Fix: Si no hay fuentes en el provider (abierto desde "Continuar Viendo"
    // o deep link) pero conocemos el servidor actual, al menos mostramos ese para
    // que la lista de servidores no quede vacía.
    if (effective.isEmpty && widget.source.isNotEmpty) {
      effective = [
        SearchResult(
          title: widget.title ?? widget.serverName ?? widget.source,
          url: widget.sourceUrl,
          quality: '',
          thumbnail: '',
          source: widget.source,
        ),
      ];
    }

    if (effective.isEmpty) return;

    final Map<String, List<SearchResult>> grouped = {};
    for (final r in effective) {
      final sName = simplifySourceName(r.source);
      grouped.putIfAbsent(sName, () => []).add(r);
    }

    setState(() {
      _groupedSources = grouped;
    });

    // Senior Session Sync: Persistir fuentes en el provider global
    ref.read(activePlayerProvider.notifier).updateSession(sources: effective);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isMobileDevice) return;

    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      // Senior Shield: Si el usuario minimiza la app o apaga la pantalla, 
      // restauramos la UI del sistema para no "secuestrar" los botones de volumen fuera del player.
      VolumeController().showSystemUI = true;
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': false});
      ScreenBrightnessController.resetBrightness();
    } else if (state == AppLifecycleState.resumed) {
      // Al volver al player, retomamos el control total de la interfaz de volumen.
      VolumeController().showSystemUI = false;
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': true});
      ScreenBrightnessController.setBrightness(_brightness);
      _syncOrientationForCurrentMode();

      // FIX Screen Off/On: al volver a foreground (pantalla encendida) si el
      // player no está reproduciendo y no fue pausa manual del usuario, retomamos
      // la reproducción. Sin esto, tras apagar/encender la pantalla el player queda
      // en negro con overlay de loading hasta que el video responde.
      if (_engineAlive && !_userHasPaused && !_isAutoplayResume) {
        _enginePlay();
      }
    }
  }

  void _switchTrack(int index) {
    if (index >= _allTracks.length) return;

    // Senior Hybrid Fix: Obtener posición actual según el motor activo
    final int currentPosMs = _enginePosition.inMilliseconds;

    final int durationMs = _engineDuration.inMilliseconds;

    // Senior Surface Fix: NO llamamos player.stop() antes del reinit. stop()
    // destruye el contexto de video (vo/EGL) y, al recrear el player, el wid
    // de la Surface no está listo cuando llega el attach -> video negro al
    // cambiar de idioma. El provider play() gestiona la transición interna
    // sin destruir el contexto (mismo camino que _switchSource, que sí
    // funciona). La TextureView se mantiene viva mientras el widget esté
    // montado, así que su wid y tamaño siguen siendo válidos.
    final int savedViewId = _mobileViewId ?? -1;
    final int savedWid = _mobileWid ?? 0;
    final int savedW = _mobileSurfaceW;
    final int savedH = _mobileSurfaceH;

    final track = _allTracks[index];

    setState(() {
      _selectedTrackIndex = index; // Senior Fix: Actualizamos el índice para marcarlo como seleccionado
      _currentLanguage = trackQualityType(track.quality) == 'SUB' ? 'SUB' : 'LAT';
      _resumePosition = currentPosMs;
      _isAutoplayResume = false;
      _hasResetPosition = false;
      _isStabilizing = true;
      // Senior Quality Fix: Actualizar las calidades disponibles de la nueva pista.
      _qualityOptions = track.qualities;
      if (_qualityOptions.length <= 1) _selectedQuality = 'auto';
    });

    final newLang = trackQualityType(track.quality) == 'SUB' ? 'SUB' : trackQualityType(track.quality) == 'CAST' ? 'CAST' : 'LAT';
    ref.read(activePlayerProvider.notifier).updateSession(selectedIndex: index);

    if (track.isEmbed) {
      _initEmbedPlayer(track.url, track.headers);
    } else {
      _initPlayer(track.url, track.headers);
    }
    // Senior Surface Fix: reenganchar la misma superficie nativa al nuevo
    // player. Sin esto el video queda negro al cambiar de fuente. El delay
    // da tiempo a que el nuevo decoder inicialice antes de vencer el wid.
    if (_useNativeMobileSurface && savedWid > 0 && savedW > 0 && savedH > 0) {
      _reattachMobileSurfaceDelayed(savedViewId, savedWid, savedW, savedH);
    }
    _startHideTimer();
  }

  void _switchSource(SearchResult newSource) async {
    // Inmediatamente ocultar la superficie nativa previa y activar la capa negra de carga
    if (mounted) {
      setState(() {
        _nativeSurfaceReady = false;
        _holdingFirstFrame = true;
        _isLoading = true;
      });
    }

    // Senior Hybrid Fix: Obtener posición actual según el motor activo
    final int currentPosMs = _enginePosition.inMilliseconds;

    final int durationMs = _engineDuration.inMilliseconds;

    final qualityLower = newSource.quality.toLowerCase();
    final epNum = _activeEpisode != null ? int.tryParse(_activeEpisode!) ?? 1 : 1;

    // Senior Stability Fix: Parar el reproductor INMEDIATAMENTE y desacoplar
    // la superficie activa en NativeVideoSurfaceBinder para forzar a re-vincular
    // wid y vo=mediacodec_embed en el nuevo stream.
    if (_useNativeMobileSurface) {
      unawaited(NativeVideoSurfaceBinder.detach(
        _player,
        viewId: _mobileViewId,
        wid: _mobileWid,
      ));
    }
    _engineStop();
    _controller = null;
    _mobileViewId = null;
    _mobileWid = null;

    String resolvedUrl = _activeEpisode != null
        ? buildEpisodeUrl(newSource.url, newSource.source, epNum)
        : newSource.url;

    if (_activeEpisode != null && newSource.source == 'Aniyae') {
      try {
        final repo = ref.read(aurisRepositoryProvider);
        final episodeUrl = await repo.resolveEpisodeUrl(newSource.url, newSource.source, epNum, category: widget.category);
        if (episodeUrl.isNotEmpty) resolvedUrl = episodeUrl;
      } catch (e) {
        debugPrint('[SwitchSource] Resolve failed for ${newSource.source}: $e');
      }
    }

    if (!mounted) return;

    setState(() {
      _currentSourceUrl = resolvedUrl;
      _currentSource = newSource.source;
      _currentServerName = newSource.source;
      // Senior Language Fix: Mantener el idioma que se venía reproduciendo al
      // cambiar de fuente (p.ej. DUB desde AnimeJara). El fallback a SUB solo
      // ocurre si la nueva fuente no expone pista DUB, lo resuelve
      // _indexForLanguage al inicializar el extract. Si no hay idioma previo,
      // derivarlo de la calidad declarada por la fuente.
      if (_currentLanguage == null) {
        _currentLanguage = trackQualityType(newSource.quality) == 'SUB' ? 'SUB' : 'LAT';
      }
      _hasInitialized = false;
      _mobileSurfaceMounted = false; // Forzar desmontaje de la superficie para que la nueva fuente genere un SurfaceView limpio
      _mobileViewId = null;
      _mobileWid = null;
      _resumePosition = currentPosMs;
      _isAutoplayResume = false;
      _hasResetPosition = false;
      _isStabilizing = true;
      _holdingFirstFrame = true;
      // Senior Quality Fix: Resetear calidades hasta que el nuevo extract las aporte.
      _qualityOptions = const [];
      _selectedQuality = 'auto';
    });
    ref.read(activePlayerProvider.notifier).updateSession(
      sources: _groupedSources.values.expand((e) => e).toList(),
    );
    final curItem2 = ref.read(activePlayerProvider).currentItem;
    if (curItem2 != null) {
      ref.read(activePlayerProvider.notifier).play(
        item: curItem2,
        url: resolvedUrl,
        episode: _activeEpisode,
        season: widget.season,
        source: newSource.source,
        triggerOpen: false,
      );
    }
    _startHideTimer();
  }

  void _resolveEpisodeUrl(SearchResult source, int episode) async {
    try {
      final repo = ref.read(aurisRepositoryProvider);
      final episodeUrl = await repo.resolveEpisodeUrl(source.url, source.source, episode, category: widget.category);
      if (mounted && episodeUrl.isNotEmpty) {
        setState(() {
          _currentSourceUrl = episodeUrl;
        });
      }
    } catch (e) {
      debugPrint('[Resolve-Episode] Failed: $e');
    }
  }

  Widget _buildServerSelectorContent({bool isSidebar = false}) {
    final isMobile = ResponsiveUtils.isMobile(context);
    final screenHeight = MediaQuery.of(context).size.height;
    final bool isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final bool useCompact = isMobile && isLandscape && screenHeight < 500;

    final servers = _groupedSources.keys.toList()
      ..sort((a, b) => sourceDisplayRank(a).compareTo(sourceDisplayRank(b)));
    if (servers.isEmpty) {
      return const Center(child: Padding(
        padding: EdgeInsets.all(32.0),
        child: Text('No se encontraron otros servidores', style: TextStyle(color: Colors.white54)),
      ));
    }

    return ListView.builder(
      shrinkWrap: !isSidebar,
      padding: isSidebar ? const EdgeInsets.only(bottom: 8) : EdgeInsets.zero,
      itemCount: servers.length,
      itemBuilder: (context, index) {
        final sName = servers[index];
        final isCurrent = sName == simplifySourceName(_currentSource);

        return AurisOptionCard(
          title: sName,
          subtitle: '${_groupedSources[sName]!.length} opciones disponibles',
          icon: AurisIcons.server,
          isCurrent: isCurrent,
          autofocus: index == 0,
          onTap: () {
            if (!isSidebar) Navigator.pop(context);
            else setState(() => _activeOverlay = PlayerOverlay.none);

            if (!isCurrent) {
              _switchSource(_groupedSources[sName]!.first);
            }
          },
        );
      },
    );
  }

  Widget _buildYouTubeStyleServerDialog() {
    final servers = _groupedSources.keys.toList()
      ..sort((a, b) => sourceDisplayRank(a).compareTo(sourceDisplayRank(b)));

    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 380,
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.8,
          ),
          decoration: BoxDecoration(
            color: const Color(0xFF212121),
            borderRadius: BorderRadius.circular(16),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 16,
                spreadRadius: 2,
              )
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              // Top Pill Handle (YouTube Style)
              Container(
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 12),

              const Text(
                'Servidores Disponibles',
                style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),

              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  itemCount: servers.length,
                  itemBuilder: (context, index) {
                    final sName = servers[index];
                    final isCurrent = sName == simplifySourceName(_currentSource);

                    return InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        setState(() => _activeOverlay = PlayerOverlay.none);
                        if (!isCurrent) {
                          _switchSource(_groupedSources[sName]!.first);
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 24,
                              child: isCurrent
                                  ? const Icon(Icons.check, color: Colors.white, size: 20)
                                  : const SizedBox.shrink(),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                sName,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),

              const Divider(color: Colors.white12, height: 1),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12, horizontal: 16),
                child: Text(
                  'Servidores de alta velocidad para AurisTV',
                  style: TextStyle(color: Colors.white38, fontSize: 12),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showServerSelector() {
    setState(() {
      _activeOverlay = _activeOverlay == PlayerOverlay.server ? PlayerOverlay.none : PlayerOverlay.server;
      _showControls = true;
      _startHideTimer();
    });
  }

  void _showSettingsDialog() {
    setState(() {
      _activeOverlay = _activeOverlay == PlayerOverlay.settings ? PlayerOverlay.none : PlayerOverlay.settings;
      _showControls = true;
      _startHideTimer();
    });
  }

  Widget _buildYouTubeStyleSettingsDialog() {
    final active = ref.read(activePlayerProvider);
    final String currentSpeedLabel = '${(active.player?.state.rate ?? 1.0)}x';
    final String currentQualityLabel = _selectedQuality == 'auto'
        ? 'Auto (${_currentTrackQuality.isNotEmpty ? _currentTrackQuality : "1080p"})'
        : _selectedQuality;

    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 380,
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.85,
          ),
          decoration: BoxDecoration(
            color: const Color(0xFF212121),
            borderRadius: BorderRadius.circular(16),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 16,
                spreadRadius: 2,
              )
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              // Top Pill Handle (YouTube Style)
              Container(
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 12),

              const Text(
                'Ajustes del Reproductor',
                style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),

              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  children: [
                    // 1. Calidad
                    if (_hasQualityOptions)
                      ListTile(
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        leading: const Icon(Icons.tune_outlined, color: Colors.white, size: 22),
                        title: const Text('Calidad', style: TextStyle(color: Colors.white, fontSize: 15)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(currentQualityLabel, style: const TextStyle(color: Colors.white54, fontSize: 13)),
                            const SizedBox(width: 4),
                            const Icon(Icons.chevron_right, color: Colors.white54, size: 18),
                          ],
                        ),
                        onTap: () {
                          setState(() => _activeOverlay = PlayerOverlay.qualitySubMenu);
                        },
                      ),

                    // 2. Velocidad de Reproducción
                    ListTile(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      leading: const Icon(Icons.speed_outlined, color: Colors.white, size: 22),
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
                        setState(() => _activeOverlay = PlayerOverlay.speedSubMenu);
                      },
                    ),

                    // 3. Modo Ambiente (Switch sincronizado con settingsProvider)
                    SwitchListTile(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      secondary: const Icon(Icons.vignette_outlined, color: Colors.white, size: 22),
                      title: const Text('Modo ambiente', style: TextStyle(color: Colors.white, fontSize: 15)),
                      activeColor: AurisPalette.brand,
                      value: ref.watch(settingsProvider.select((s) => s.ambientModeEnabled)),
                      onChanged: (val) {
                        ref.read(settingsProvider.notifier).setAmbientModeEnabled(val);
                      },
                    ),

                    // 4. Temporizador de Apagado
                    ListTile(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      leading: const Icon(Icons.bedtime_outlined, color: Colors.white, size: 22),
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
                        setState(() => _activeOverlay = PlayerOverlay.sleepTimerSubMenu);
                      },
                    ),
                  ],
                ),
              ),

              const Divider(color: Colors.white12, height: 1),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12, horizontal: 16),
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
  }

  Widget _buildSpeedSubMenuDialog() {
    final active = ref.read(activePlayerProvider);
    final double currentRate = active.player?.state.rate ?? 1.0;

    final presetRows = [
      [0.25, 0.5, 0.75, 1.0, 1.25],
      [1.5, 1.75, 2.0, 2.5, 3.0],
      [4.0, 5.0, 6.0, 7.0, 8.0],
    ];

    void setRate(double newRate) {
      final clamped = newRate.clamp(0.25, 8.0);
      active.player?.setRate(clamped);
      setState(() {});
    }

    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 380,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xFF212121),
            borderRadius: BorderRadius.circular(16),
            boxShadow: const [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 16,
                spreadRadius: 2,
              )
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Top Pill Handle
              Container(
                width: 32,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 12),

              // Speed Icon + Speed Text
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.speed_outlined, color: Colors.white, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    '${currentRate.toStringAsFixed(currentRate % 1 == 0 ? 1 : 2)}x',
                    style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Precision Slider with (-) and (+) buttons
              Row(
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => setRate((currentRate - 0.25).clamp(0.25, 8.0)),
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: const BoxDecoration(
                        color: Colors.white12,
                        shape: BoxShape.circle,
                      ),
                      child: const Center(child: Icon(Icons.remove, color: Colors.white, size: 20)),
                    ),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: const SliderThemeData(
                        trackHeight: 2,
                        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 6),
                        activeTrackColor: Colors.white,
                        inactiveTrackColor: Colors.white24,
                        thumbColor: Colors.white,
                      ),
                      child: Slider(
                        value: currentRate.clamp(0.25, 8.0),
                        min: 0.25,
                        max: 8.0,
                        onChanged: (val) {
                          final rounded = (val * 4).round() / 4;
                          setRate(rounded);
                        },
                      ),
                    ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => setRate((currentRate + 0.25).clamp(0.25, 8.0)),
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: const BoxDecoration(
                        color: Colors.white12,
                        shape: BoxShape.circle,
                      ),
                      child: const Center(child: Icon(Icons.add, color: Colors.white, size: 20)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),

              // Preset Speed Chips Grid
              ...presetRows.map((row) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: row.map((r) {
                      final bool isSelected = (currentRate - r).abs() < 0.05;
                      final bool isNormal = r == 1.0;

                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            borderRadius: BorderRadius.circular(20),
                            onTap: () => setRate(r),
                            child: Container(
                              width: 58,
                              height: 34,
                              decoration: BoxDecoration(
                                color: isSelected ? AurisPalette.brand : Colors.white12,
                                borderRadius: BorderRadius.circular(17),
                              ),
                              child: Center(
                                child: Text(
                                  '${r == r.toInt() ? r.toInt() : r}x',
                                  style: TextStyle(
                                    color: isSelected ? Colors.black : Colors.white,
                                    fontSize: 13,
                                    fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (isNormal) ...[
                            const SizedBox(height: 2),
                            const Text(
                              'Normal',
                              style: TextStyle(color: Colors.white54, fontSize: 10),
                            ),
                          ],
                        ],
                      );
                    }).toList(),
                  ),
                );
              }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQualitySubMenuDialog() {
    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 380,
          decoration: BoxDecoration(
            color: const Color(0xFF212121),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 16),
              const Text('Calidad de Video', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              ..._qualityMenuOptions.map((opt) {
                final String key = opt['key'] as String;
                final String label = opt['label'] as String;
                final bool isSelected = _selectedQuality == key;

                return ListTile(
                  leading: SizedBox(
                    width: 24,
                    child: isSelected ? const Icon(Icons.check, color: Colors.white, size: 20) : null,
                  ),
                  title: Text(label, style: TextStyle(color: Colors.white, fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                  onTap: () {
                    _changeQuality(key);
                    setState(() => _activeOverlay = PlayerOverlay.settings);
                  },
                );
              }),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSleepTimerSubMenuDialog() {
    final options = [
      {'minutes': 0, 'label': 'Desactivado'},
      {'minutes': 15, 'label': '15 minutos'},
      {'minutes': 30, 'label': '30 minutos'},
      {'minutes': 45, 'label': '45 minutos'},
      {'minutes': 60, 'label': '60 minutos'},
    ];

    return Center(
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: 380,
          decoration: BoxDecoration(
            color: const Color(0xFF212121),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 16),
              const Text('Temporizador de Apagado', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              ...options.map((opt) {
                final int mins = opt['minutes'] as int;
                final String label = opt['label'] as String;
                final bool isSelected = _sleepTimerMinutes == mins;

                return ListTile(
                  leading: SizedBox(
                    width: 24,
                    child: isSelected ? const Icon(Icons.check, color: Colors.white, size: 20) : null,
                  ),
                  title: Text(label, style: TextStyle(color: Colors.white, fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                  onTap: () {
                    _sleepTimer?.cancel();
                    setState(() {
                      _sleepTimerMinutes = mins;
                      _activeOverlay = PlayerOverlay.settings;
                    });
                    if (mins > 0) {
                      _sleepTimer = Timer(Duration(minutes: mins), () {
                        _enginePause();
                        setState(() => _sleepTimerMinutes = 0);
                      });
                    }
                  },
                );
              }),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  void _changeQuality(String quality) {
    if (_selectedQuality == quality) return;

    String? targetUrl;
    Map<String, String> targetHeaders = const {};
    if (quality == 'auto') {
      targetUrl = _isOpEd ? widget.sourceUrl : _currentStreamUrl;
      targetHeaders = _isOpEd ? const <String, String>{} : _currentStreamHeaders;
    } else if (_isOpEd) {
      targetUrl = quality == '720' ? widget.video720 : quality == '1080' ? widget.video1080 : null;
    } else {
      final q = _qualityOptions.firstWhereOrNull((o) => o.key == quality);
      if (q != null) {
        targetUrl = q.url;
        targetHeaders = q.headers;
      }
    }

    if (targetUrl == null || targetUrl.isEmpty) return;

    // Senior Surface Fix: La TextureView se mantiene viva mientras el widget
    // esté montado, así que su wid y tamaño siguen siendo válidos. Guardarlos
    // ANTES del reinit evita que el nuevo player quede sin superficie.
    final int savedViewId = _mobileViewId ?? -1;
    final int savedWid = _mobileWid ?? 0;
    final int savedW = _mobileSurfaceW;
    final int savedH = _mobileSurfaceH;

    setState(() {
      _selectedQuality = quality;
      if (_engineAlive) {
        _resumePosition = _enginePosition.inMilliseconds;
      }
    });

    _initPlayer(targetUrl, targetHeaders);
    // Senior Surface Fix: reenganchar la misma superficie nativa al nuevo
    // player. Sin esto el video queda negro al cambiar de calidad.
    if (_useNativeMobileSurface && savedWid > 0 && savedW > 0 && savedH > 0) {
      unawaited(_reattachMobileSurface(savedViewId, savedWid, savedW, savedH));
    }
  }

  void _showQualitySelector() {
    setState(() {
      _activeOverlay = _activeOverlay == PlayerOverlay.quality ? PlayerOverlay.none : PlayerOverlay.quality;
      _showControls = true;
      _startHideTimer();
    });
  }

  Widget _buildQualitySelectorContent({bool isSidebar = false}) {
    final List<Map<String, dynamic>> options = _qualityMenuOptions;

    return ListView.builder(
      shrinkWrap: !isSidebar,
      padding: isSidebar ? const EdgeInsets.only(bottom: 8) : EdgeInsets.zero,
      itemCount: options.length,
      itemBuilder: (context, index) {
        final option = options[index];
        final String key = option['key'] as String;
        final String label = option['label'] as String;
        final String sub = option['sub'] as String? ?? '';
        final String? url = option['url'] as String?;
        final bool isAvailable = url != null && url.isNotEmpty;
        final bool isCurrent = _selectedQuality == key;

        return AurisOptionCard(
          title: label,
          subtitle: isAvailable ? sub : 'No disponible para este tema',
          icon: AurisIcons.hd,
          isCurrent: isCurrent,
          isAvailable: isAvailable,
          autofocus: index == 0,
          onTap: () {
            if (!isSidebar) Navigator.pop(context);
            else setState(() => _activeOverlay = PlayerOverlay.none);

            if (isAvailable && !isCurrent) {
              _changeQuality(key);
            }
          },
        );
      },
    );
  }

  BoxDecoration get _controlCapsuleDecoration => BoxDecoration(
    color: Colors.black.withValues(alpha: 0.20),
    borderRadius: BorderRadius.circular(22), // Unificado radio para alto 44
  );

  void _toggleMute() {
    setState(() {
      if (_volume > 0) {
        _lastAppliedVolume = _volume;
        _volume = 0;
      } else {
        _volume = _lastAppliedVolume > 0 ? _lastAppliedVolume : 1.0;
      }
      _applyVolume();
    });
  }

  Widget _buildVolumePill() {
    final bool isBoost = _volume > 1.0;
    final int displayPercent = (_volume * 100).round();
    
    String volIcon = AurisIcons.volumeHigh;
    if (_volume <= 0.01) volIcon = AurisIcons.volumeCross;
    else if (_volume <= 0.5) volIcon = AurisIcons.volumeDown;
    else if (isBoost) volIcon = AurisIcons.boltFilled;

    return MouseRegion(
      onEnter: (_) {
        _volumeExitTimer?.cancel();
        if (!_isVolumePillHovered) setState(() => _isVolumePillHovered = true);
      },
      onExit: (_) {
        _volumeExitTimer?.cancel();
        _volumeExitTimer = Timer(const Duration(milliseconds: 150), () {
          if (mounted) setState(() => _isVolumePillHovered = false);
        });
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutQuart,
        height: 44,
        width: _isVolumePillHovered ? 220 : 44, // Unificado a 44px colapsado
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: _toggleMute,
            hoverColor: Colors.white.withValues(alpha: 0.12),
            splashColor: Colors.white.withValues(alpha: 0.08),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(width: 4), // Margen de seguridad interna para el icono
                SizedBox(
                  width: 36, height: 36,
                  child: Center(
                    child: AurisIcon(volIcon, color: isBoost ? AurisPalette.brand : Colors.white, size: 24),
                  ),
                ),
                if (_isVolumePillHovered) ...[
                  const SizedBox(width: 4),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                        activeTrackColor: isBoost ? AurisPalette.brand : Colors.white,
                        inactiveTrackColor: Colors.white24,
                        thumbColor: isBoost ? AurisPalette.brand : Colors.white,
                        overlayColor: (isBoost ? AurisPalette.brand : Colors.white).withOpacity(0.2),
                      ),
                      child: Slider(
                        value: _volume,
                        min: 0.0,
                        max: 2.0,
                        onChanged: (v) {
                          setState(() {
                            _volume = v;
                            _applyVolume();
                          });
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 45,
                    child: Text(
                      '$displayPercent%',
                      style: TextStyle(
                        color: isBoost ? AurisPalette.brand : Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showEpisodesPanel() {
    setState(() {
      _activeOverlay = _activeOverlay == PlayerOverlay.episodes ? PlayerOverlay.none : PlayerOverlay.episodes;
      _showControls = true;
      _startHideTimer();
    });
  }

  void _selectEpisodeFromPanel(EpisodeInfo ep) {
    final epNum = ep.number;
    if (epNum.toString() == _activeEpisode) return;

    // Senior Autoplay Fix: Parar el player actual INMEDIATAMENTE para
    // que no se siga escuchando el episodio anterior durante la carga del nuevo.
    _engineStop();
    if (_webViewController != null) {
      _webViewController = null;
    }

    final sources = ref.read(activeContentSourcesProvider);
    // Match tolerante + fallback a la primera fuente: si el nombre no matchea,
    // reusar la URL actual re-extraería el episodio ANTERIOR (reiniciado).
    final baseSource = findSourceByName(sources, _currentSource) ??
        (sources.isNotEmpty ? sources.first : null);

    // Senior Navigation Fix: Calcular la URL del episodio destino ANTES de
    // recargar. buildEpisodeUrl espera la URL BASE de la serie (baseSource.url),
    // no la URL del episodio actual.
    final String targetSourceUrl = baseSource != null
        ? buildEpisodeUrl(baseSource.url, baseSource.source, epNum)
        : (ep.url.isNotEmpty ? ep.url : _currentSourceUrl);

    // Limpiar cualquier preload de autoplay apuntando a otro destino.
    ref.read(playerPreloadControllerProvider).clearPreload();
    _autoplayTimer?.cancel();

    ref.invalidate(extractProvider);
    ref.invalidate(extractStreamProvider);

    setState(() {
      _activeOverlay = PlayerOverlay.none;
      _hasInitialized = false;
      _currentEpisode = epNum.toString();
      _currentSourceUrl = targetSourceUrl;
      _isStabilizing = true;
      _skipResumeOnNextInit = true;
      _resumePosition = 0;
      _isAutoplayResume = false;
      _hasResetPosition = false;
      _showNextNotifier.value = false;
      _autoplayCountdown = -1;
      _extractRefreshCount = 0;
    });

    if (baseSource != null && baseSource.source == 'Aniyae') {
      _resolveEpisodeUrl(baseSource, epNum);
    }

    // Senior Fix (Autoplay): NO usamos context.replace. GoRouter usa la URI como
    // page key, así que cambiar solo la query recreaba el State del PlayerScreen:
    // el State nuevo creaba un 2º Player mientras el dispose del viejo hacía
    // stop()+dispose() del 1º. Los dos players peleaban por el surface/GL de
    // Android y el nuevo quedaba en pausa (cargaba duration pero no reproducía).
    // Recargamos in-place: el setState de arriba pone _hasInitialized=false y
    // cambia _currentSourceUrl, el extractProvider re-extrae y su rama data
    // llama _initPlayer, que REUTILIZA el _player actual (if (_player == null)),
    // igual que _switchTrack/_switchSource — así nunca hay dos players.
  }

  Widget _buildYouTubeStyleEpisodeOverlay() {
    final episodesAsync = ref.watch(episodesProvider(EpisodesParams(
      url: _seriesListUrl,
      source: _currentSource,
      title: widget.title ?? '',
      season: widget.season ?? 1,
    )));

    return Positioned.fill(
      child: Container(
        color: Colors.black.withValues(alpha: 0.88),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Top Bar: Título de la Serie + Botón Cierre (X)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${widget.title ?? _displayTitle} (Temporada ${widget.season ?? 1})',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white, size: 26),
                      onPressed: () {
                        setState(() => _activeOverlay = PlayerOverlay.none);
                        _startHideTimer();
                      },
                    ),
                  ],
                ),
              ),

              const Spacer(),

              // Carrusel Horizontal de Tarjetas de Episodios Estilo YouTube (Alineado al Borde Inferior)
              SizedBox(
                height: 200,
                child: episodesAsync.when(
                  data: (data) {
                    if (data == null || data.episodes.isEmpty) {
                      return const Center(
                        child: Text('No hay episodios disponibles', style: TextStyle(color: Colors.white54)),
                      );
                    }
                    final eps = _enrichedEpisodes(data.episodes);

                    return ListView.builder(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      itemCount: eps.length,
                      itemBuilder: (context, index) {
                        final ep = eps[index];
                        final isCurrent = ep.number.toString() == _activeEpisode;
                        final String thumbUrl = ep.thumbnail ?? widget.bannerUrl ?? widget.posterUrl ?? '';
                        final String epTitle = (ep.title != null && ep.title!.isNotEmpty) ? ep.title! : 'Episodio ${ep.number}';
                        final String durationStr = ep.duration ?? (ep.runtime != null ? '${ep.runtime}m' : '24 min');

                        return Padding(
                          padding: const EdgeInsets.only(right: 16),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () {
                              setState(() => _activeOverlay = PlayerOverlay.none);
                              _selectEpisodeFromPanel(ep);
                            },
                            child: SizedBox(
                              width: 240,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // Contenedor 16:9 de la Miniatura con borde naranja en el episodio activo
                                  AspectRatio(
                                    aspectRatio: 16 / 9,
                                    child: Container(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(12),
                                        border: isCurrent
                                            ? Border.all(color: AurisPalette.brand, width: 2.5)
                                            : Border.all(color: Colors.white12, width: 0.5),
                                        image: thumbUrl.isNotEmpty
                                            ? DecorationImage(
                                                image: NetworkImage(thumbUrl),
                                                fit: BoxFit.cover,
                                              )
                                            : null,
                                        color: Colors.white10,
                                      ),
                                      child: Stack(
                                        children: [
                                          // Badge de Duración abajo a la derecha
                                          Positioned(
                                            right: 8,
                                            bottom: 8,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: Colors.black87,
                                                borderRadius: BorderRadius.circular(4),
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

                                          // Indicador "EN CURSO" para el episodio activo
                                          if (isCurrent)
                                            Positioned(
                                              top: 8,
                                              left: 8,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                                decoration: BoxDecoration(
                                                  color: AurisPalette.brand,
                                                  borderRadius: BorderRadius.circular(4),
                                                ),
                                                child: const Text(
                                                  'EN CURSO',
                                                  style: TextStyle(
                                                    color: Colors.black,
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w900,
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),

                                  const SizedBox(height: 8),

                                  // Título del Episodio
                                  Text(
                                    _formatEpTitle(ep.number, epTitle),
                                    style: TextStyle(
                                      color: isCurrent ? AurisPalette.brand : Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.bold,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                  loading: () => const Center(
                    child: CircularProgressIndicator(color: AurisPalette.brand),
                  ),
                  error: (err, _) => Center(
                    child: Text('Error: $err', style: const TextStyle(color: Colors.redAccent)),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEpisodesSelectorContent({bool isSidebar = false}) {
    final episodesAsync = ref.watch(episodesProvider(EpisodesParams(
      url: _seriesListUrl,
      source: _currentSource,
      title: widget.title ?? '',
      season: widget.season ?? 1,
    )));
    return episodesAsync.when(
      data: (data) {
        if (data == null || data.episodes.isEmpty) {
          return const Center(child: Padding(
            padding: EdgeInsets.all(32.0),
            child: Text('No hay episodios disponibles', style: TextStyle(color: Colors.white54)),
          ));
        }
        final eps = _enrichedEpisodes(data.episodes);
        return ListView.builder(
          shrinkWrap: !isSidebar,
          padding: isSidebar ? const EdgeInsets.only(bottom: 8) : EdgeInsets.zero,
          itemCount: eps.length,
          itemBuilder: (context, index) {
            final ep = eps[index];
            final isCurrent = ep.number.toString() == _activeEpisode;
            return AurisEpisodeListCard(
              ep: ep,
              isCurrent: isCurrent,
              autofocus: false,
              thumbWidth: 88,
              titleSize: 13,
              subtitleSize: 11,
              overlineSize: 10,
              onTap: () => _selectEpisodeFromPanel(ep),
            );
          },
        );
      },
      loading: () => const Center(child: Padding(
        padding: EdgeInsets.all(32.0),
        child: CircularProgressIndicator(color: AurisPalette.brand),
      )),
      error: (err, _) => Center(child: Padding(
        padding: const EdgeInsets.all(32.0),
        child: Text('Error: $err', style: const TextStyle(color: Colors.redAccent)),
      )),
    );
  }

  List<({String server, SearchResult result, bool isTrack, int trackIndex})> _getLanguageOptions() {
    final currentSName = simplifySourceName(_currentSource);
    final baseOptions = _groupedSources[currentSName] ?? [];
    final sourceOptions = <({String server, SearchResult result, bool isTrack, int trackIndex})>[];

    if (_allTracks.isNotEmpty) {
      for (int i = 0; i < _allTracks.length; i++) {
        final t = _allTracks[i];
        final labelLower = t.label.toLowerCase();

        final String quality;
        if (t.quality.isNotEmpty) {
          quality = t.quality.toUpperCase();
        } else {
          final isLatinoTrack = labelLower.contains('latino') || labelLower.contains('dub');
          final isCastellanoTrack = labelLower.contains('castellano');
          quality = isLatinoTrack ? 'DUB' : (isCastellanoTrack ? 'CAST' : 'SUB');
        }

        sourceOptions.add((
          server: currentSName,
          result: SearchResult(
            title: widget.contentId,
            url: t.url,
            source: _currentSource,
            quality: quality,
            thumbnail: '',
            year: null,
          ),
          isTrack: true,
          trackIndex: i,
        ));
      }
    } else {
      for (final s in baseOptions) {
        sourceOptions.add((server: currentSName, result: s, isTrack: false, trackIndex: -1));
      }
    }

    // Orden de idiomas en el selector: DUB (Latino) -> CAST (Castellano) -> SUB
    int langRank(String q) {
      final type = trackQualityType(q);
      if (type == 'DUB') return 0;
      if (type == 'CAST') return 1;
      return 2; // SUB y demás
    }
    sourceOptions.sort((a, b) {
      final ra = langRank(a.result.quality);
      final rb = langRank(b.result.quality);
      if (ra != rb) return ra - rb;
      return 0;
    });

    return sourceOptions;
  }

  Widget _buildLanguageSelectorContent({bool isSidebar = false}) {
    final sourceOptions = _getLanguageOptions();

    // Sin fuentes aún: spinner si SSE activo, mensaje si ya terminó
    if (sourceOptions.isEmpty) {
      if (_isTrackStreaming) {
        return const Center(
          child: Padding(
            padding: EdgeInsets.all(32.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(strokeWidth: 2.5, color: AurisPalette.brand),
                ),
                SizedBox(height: 12),
                Text('Buscando fuentes...', style: TextStyle(color: Colors.white54, fontSize: 13)),
              ],
            ),
          ),
        );
      }
      return const Center(child: Padding(
        padding: EdgeInsets.all(32.0),
        child: Text('No hay fuentes disponibles', style: TextStyle(color: Colors.white54)),
      ));
    }

    return Column(
      children: [
        // Banner progresivo: aparece mientras el SSE sigue entregando tracks
        if (_isTrackStreaming)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: const [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: AurisPalette.brand),
                ),
                SizedBox(width: 10),
                Text(
                  'Cargando más fuentes...',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: isSidebar ? const EdgeInsets.only(bottom: 8) : EdgeInsets.zero,
            itemCount: sourceOptions.length,
            itemBuilder: (context, index) {
              final entry = sourceOptions[index];
              final s = entry.result;
              final serverName = entry.server;
              final type = trackQualityType(s.quality);
              final bool isCurrent = entry.isTrack
                  ? entry.trackIndex == _selectedTrackIndex
                  : s.url == _currentSourceUrl;

              final titleText = '${entry.isTrack ? _allTracks[entry.trackIndex].label : s.source} ($type)';
              final subtitleText = s.quality.isNotEmpty ? s.quality.toUpperCase() : 'Servidor: $serverName';

              return AurisOptionCard(
                title: titleText,
                subtitle: subtitleText,
                icon: AurisIcons.subtitles,
                isCurrent: isCurrent,
                autofocus: index == 0,
                onTap: () {
                  if (!isSidebar) Navigator.pop(context);
                  else setState(() => _activeOverlay = PlayerOverlay.none);

                  if (!isCurrent) {
                    if (entry.isTrack) {
                      _switchTrack(entry.trackIndex);
                    } else {
                      _switchSource(s);
                    }
                  }
                },
              );
            },
          ),
        ),
      ],
    );
  }

  void _showLanguageSelector() {
    setState(() {
      _activeOverlay = _activeOverlay == PlayerOverlay.language ? PlayerOverlay.none : PlayerOverlay.language;
      _showControls = true;
      _startHideTimer();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
  }

  void _toggleFullscreen() {
    if (kIsWeb) {
      final bool isTactic = ResponsiveUtils.isTactic(context);
      
      // Senior Web Logic: Si es Web Móvil y ya estamos en "Modo Fullscreen" (browser),
      // el botón actúa como ciclo de ajuste (Fit/Fill/Cover) según pidió el usuario.
      if (isTactic && _isFullscreen) {
        _cycleVideoFit();
        return;
      }

      // Si no estamos en fullscreen (o es escritorio), hacemos el toggle de modo browser.
      setState(() {
        _isFullscreen = !_isFullscreen;
        _isMobileDevice = isTactic;
        setAppFullscreen(_isFullscreen);
      });
      return;
    }

    // App Nativa: Siempre es ciclo de ajuste porque el player ya ocupa toda la pantalla.
    if (_useVideoFitCycle) {
      _cycleVideoFit();
      return;
    }

    // Desktop Nativo (Windows/Linux/macOS)
    setState(() {
      _isFullscreen = !_isFullscreen;
      setAppFullscreen(_isFullscreen);
    });
  }

  /// Ciclo de formato del video en móvil/tablet (el player ya está a pantalla
  /// completa): contain → fill (estirar a los bordes) → cover (rellenar sin
  /// estirar la imagen) → contain.
  void _cycleVideoFit() {
    setState(() {
      _videoFit = switch (_videoFit) {
        BoxFit.contain => BoxFit.fill,
        BoxFit.fill => BoxFit.cover,
        _ => BoxFit.contain,
      };
    });
  }

  void _retryPlayback() {
    setState(() => _playbackError = null);
    if (_lastVideoUrl.isNotEmpty) {
      _initPlayer(_lastVideoUrl, _lastVideoHeaders);
    } else {
      Navigator.of(context).pop();
    }
  }

  /// Obtiene la URL del episodio destino usando el episodesProvider
  /// autoritativo del servidor, o fallback a buildEpisodeUrl.
  Future<String?> _getEpisodeUrlFromProvider(int targetNum) async {
    final state = ref.read(activePlayerProvider);
    final url = state.url;
    final source = state.source;
    final season = state.season ?? 1;

    if (url == null || source == null || source.isEmpty) return null;

    try {
      final response = await ref.read(episodesProvider(EpisodesParams(
        url: url,
        source: source,
        season: season,
      )).future);

      if (response == null || response.episodes.isEmpty) return null;

      final targetEp = response.episodes.firstWhere(
        (e) => e.number == targetNum,
        orElse: () => throw Exception('Episodio $targetNum no encontrado'),
      );

      return targetEp.url;
    } catch (e) {
      debugPrint('[Navigation] Error obteniendo URL del episodio: $e');
      return null;
    }
  }

  void _navigateToEpisode(bool next) async {
    // En vivo/directo M3U no hay episodios: blindar también por gesto/remoto.
    if (_isTrailer || _isLiveStream || _currentEpisode == null) return;
    final currentNum = int.tryParse(_currentEpisode!) ?? 1;
    final nextNum = next ? currentNum + 1 : currentNum - 1;
    if (nextNum < 1) return;

    // Senior Autoplay Fix: Parar el player actual INMEDIATAMENTE para
    // que no se siga escuchando el episodio anterior durante la carga del nuevo.
    _engineStop();
    if (_webViewController != null) {
      _webViewController = null;
    }

    // Get authoritative URL from episodesProvider (or fallback to buildEpisodeUrl)
    final String? providerUrl = await _getEpisodeUrlFromProvider(nextNum);
    
    final sources = ref.read(activeContentSourcesProvider);
    final baseSource = findSourceByName(sources, _currentSource) ??
        (sources.isNotEmpty ? sources.first : null);

    // Senior Navigation Fix: Calcular la URL del episodio destino
    final String nextSourceUrl = providerUrl ??
        (baseSource != null
            ? buildEpisodeUrl(baseSource.url, baseSource.source, nextNum)
            : _currentSourceUrl);

    // Clean preload if URL differs from what provider returns (handles season changes)
    if (providerUrl != null && (nextSourceUrl != _currentSourceUrl)) {
      final preloaded = ref.read(nextEpisodePreloadProvider);
      final preloadTarget = ref.read(nextEpisodePreloadTargetProvider);
      if (preloaded != null && (preloadTarget?.url != nextSourceUrl || preloadTarget?.episode != nextNum)) {
        ref.read(playerPreloadControllerProvider).clearPreload();
      }
    }

    // Senior Navigation Fix: Actualizar la URL de la ruta sin añadir una nueva entrada al historial
    // para que el botón "Atrás" (Mouse 4) no nos regrese al episodio anterior.
    final String newPath = '/player/${widget.contentId}';
    final queryParams = Map<String, String>.from(GoRouterState.of(context).uri.queryParameters);
    queryParams['episode'] = nextNum.toString();
    queryParams['url'] = nextSourceUrl;
    if (next) {
      queryParams['skipResume'] = '1';
    } else {
      queryParams.remove('skipResume');
    }
    // Senior Language Fix: Persistir el idioma que el usuario eligió realmente
    // (por si cambió la pista manualmente), para que el siguiente episodio
    // mantenga LAT/SUB aunque la pantalla se reconstruya.

    // Usamos context.replace para sustituir la entrada actual en el historial
    // Esto asegura que al retroceder (Mouse 4) no volvamos al episodio anterior.
    context.replace(Uri(path: newPath, queryParameters: queryParams).toString());

    final preloaded = ref.read(nextEpisodePreloadProvider);
    final preloadTarget = ref.read(nextEpisodePreloadTargetProvider);
    // Solo consumir el preload si es para ESTE destino (url+episodio). Un
    // preload stale (ej. precargó E6 y se saltó a E8) reproduciría el episodio
    // equivocado; en ese caso se limpia y se sigue por extracción fresca.
    final bool preloadValid = preloaded != null &&
        next &&
        preloadTarget != null &&
        preloadTarget.url == nextSourceUrl &&
        preloadTarget.episode == nextNum;
    if (!preloadValid && preloaded != null) {
      ref.read(playerPreloadControllerProvider).clearPreload();
    }
    if (preloadValid) {
      final tracks = preloaded.tracks.where((t) => !t.isDownload).toList();
      
      _autoplayTimer?.cancel();
      ref.read(playerPreloadControllerProvider).clearPreload();

      setState(() {
        _currentEpisode = nextNum.toString();
        _currentSourceUrl = nextSourceUrl;
        _isStabilizing = true;
        _isLoading = true;
        _hasInitialized = true;
        _skipResumeOnNextInit = true;
        _resumePosition = 0;
        _isAutoplayResume = false;
        _hasResetPosition = false;
        _showNextNotifier.value = false;
        _autoplayCountdown = -1;
      });

      if (tracks.isNotEmpty) {
        // Senior Language Fix: Respetar el idioma elegido (LAT/SUB) al reproducir
        // el episodio pre-cargado, con fallback a SUB si el doblaje aún no existe.
        final trackIdx = _indexForLanguage(tracks);
        final initialTrack = tracks[trackIdx];
        _selectedTrackIndex = trackIdx;
        // Senior Quality Fix: Cargar las calidades de la pista pre-cargada.
        _applyTrackQualityOptions(initialTrack);
        if (initialTrack.isEmbed) {
          _initEmbedPlayer(initialTrack.url, initialTrack.headers);
        } else {
          _initPlayer(initialTrack.url, initialTrack.headers);
        }
      }
      return;
    }
    
    if (baseSource != null) {
      _autoplayTimer?.cancel();
      setState(() {
        _hasInitialized = false; 
        _currentEpisode = nextNum.toString();
        _currentSourceUrl = nextSourceUrl;
        _isStabilizing = true;
        _skipResumeOnNextInit = true;
        _resumePosition = 0;
        _isAutoplayResume = false;
        _hasResetPosition = false;
        _showNextNotifier.value = false;
        _autoplayCountdown = -1;
      });

      if (baseSource.source == 'Aniyae') {
        _resolveEpisodeUrl(baseSource, nextNum);
      }
    }
  }

  /// Senior Language Strategy: Selecciona automáticamente la pista inicial basándose 
  /// exclusivamente en los Ajustes del Usuario, ignorando etiquetas externas.
  /// Prioridad: Preferencia -> SUB (como fallback universal) -> Primera disponible.
  int _indexForLanguage(List<VideoTrackOption> tracks) {
    if (tracks.isEmpty) return 0;

    final settings = ref.read(settingsProvider);
    final String pref = settings.preferredLanguage.toLowerCase();
    
    // Mapeo de preferencia a tipo de track técnico
    final String targetType = pref == 'latino' ? 'DUB' : (pref == 'castellano' ? 'CAST' : 'SUB');

    final latIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'DUB');
    final castIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'CAST');
    final subIdx = tracks.indexWhere((t) => trackQualityType(t.quality) == 'SUB');

    // 1. Intentar coincidir con la preferencia exacta
    if (targetType == 'DUB' && latIdx >= 0) return latIdx;
    if (targetType == 'CAST' && castIdx >= 0) return castIdx;
    if (targetType == 'SUB' && subIdx >= 0) return subIdx;

    // 2. Fallback Senior: Si la preferencia no está disponible (ej: no hay DUB aún), 
    // siempre priorizamos SUB antes que cualquier otra cosa para asegurar contenido.
    if (subIdx >= 0) return subIdx;

    // 3. Last Resort: La primera pista que responda (normalmente el servidor original)
    return latIdx >= 0 ? latIdx : (castIdx >= 0 ? castIdx : 0);
  }

  /// Senior Quality Fix: Aplica las calidades de la pista seleccionada y resetea
  /// la selección a "auto" si la pista nueva no las ofrece (o solo tiene una).
  void _applyTrackQualityOptions(VideoTrackOption track) {
    final newQualities = track.qualities;
    final settings = ref.read(settingsProvider);

    setState(() {
      _qualityOptions = newQualities;
      if (newQualities.length <= 1) {
        _selectedQuality = 'auto';
      } else {
        // Senior Fix: Intentar coincidir con la calidad preferida del usuario
        final pref = settings.preferredQuality.replaceAll('p', '');
        if (pref == 'auto') {
          _selectedQuality = 'auto';
        } else {
          final found = newQualities.firstWhereOrNull((q) => q.key.contains(pref));
          _selectedQuality = found?.key ?? 'auto';
        }
      }
    });
  }

  /// Opciones mostradas en el selector de calidad (OP/ED + episodios con HLS).
  List<Map<String, dynamic>> get _qualityMenuOptions {
    if (_isOpEd) {
      return [
        {'key': 'auto', 'label': 'Automático', 'sub': 'Mejor calidad disponible', 'url': widget.sourceUrl, 'headers': const <String, String>{}},
        {'key': '720', 'label': '720p HD', 'sub': 'Calidad Estándar', 'url': widget.video720, 'headers': const <String, String>{}},
        {'key': '1080', 'label': '1080p FHD', 'sub': 'Alta Definición', 'url': widget.video1080, 'headers': const <String, String>{}},
      ];
    }
    return [
      {'key': 'auto', 'label': 'Automático', 'sub': 'Mejor calidad disponible', 'url': _currentStreamUrl, 'headers': _currentStreamHeaders},
      ..._qualityOptions.map((q) => {
        'key': q.key,
        'label': q.label,
        'sub': q.bandwidth != null ? '${(q.bandwidth! / 1000).round()} Kbps' : '',
        'url': q.url,
        'headers': q.headers,
      }),
    ];
  }

  /// ¿Debe mostrarse el botón de calidad? Solo si hay más de una opción real.
  bool get _hasQualityOptions {
    if (_isOpEd) {
      return (widget.video720?.isNotEmpty ?? false) || (widget.video1080?.isNotEmpty ?? false);
    }
    return _qualityOptions.length > 1;
  }

  void _startAutoplayCountdown({bool isResume = false}) {
    if (_isTrailer) return; // [Trailer Fix] No hay reproducción automática para tráilers
    // En vivo/directo M3U no hay "siguiente episodio": no arrancar countdown.
    if (_isLiveStream) return;

    // Nativo: el post-frame inicial marca la intención, pero el countdown
    // real se lanza cuando open()/seek terminan (ver flujo secuencial).
    if (isResume && _resumeCountdownPending) return;

    // Senior Fix: Respetar la preferencia de Autoplay del usuario
    final settings = ref.read(settingsProvider);
    if (!isResume && (!settings.autoPlayNextEpisode || !_policy.autoPlayNext)) return;
    
    // Evitar reiniciar si ya está corriendo el mismo tipo de cuenta atrás
    if (_autoplayTimer != null && _autoplayTimer!.isActive && _isAutoplayResume == isResume) {
      return;
    }

    if (!isResume) {
      final nextNum = (int.tryParse(_currentEpisode ?? '0') ?? 0) + 1;
      if (widget.totalEpisodes != null && nextNum > widget.totalEpisodes!) return;
    }

    setState(() {
      _autoplayCountdown = 5;
      _isAutoplayResume = isResume;
    });

    _autoplayTimer?.cancel();
    _autoplayTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) { timer.cancel(); return; }
      if (_autoplayCountdown > 0) {
        setState(() => _autoplayCountdown--);
      } else {
        timer.cancel();
        if (_isAutoplayResume) {
          _handleResumeAction();
        } else {
          _navigateToEpisode(true);
        }
      }
    });
  }

  void _handleResumeAction() {
    _autoplayTimer?.cancel();
    final player = _player;
    final int startPos = _enginePosition.inMilliseconds;
    setState(() {
      _autoplayCountdown = -1;
      _isAutoplayResume = false;
      _isCompleted = false;
      _hasResetPosition = true;
      _isStabilizing = true;
      _lastManualSeekTime = DateTime.now();
      _lastStablePositionMs = _resumePosition;
      // Nativo: cubrir el play/buffering posterior a "Reanudar" para que no
      // quede la UI congelada sobre el último frame.
      if (_useNativeMobileSurface) {
        _holdingGen = _resumeSeekGen;
        _holdingFirstFrame = true;
      }
    });

    if (!_engineAlive) return;
    if (kIsWeb || _enginePosition.inMilliseconds < 3000) {
      unawaited(_engineSeek(Duration(milliseconds: _resumePosition)));
    }
    _userHasPaused = false;
    unawaited(_enginePlay());

    if (_useNativeMobileSurface && player != null) {
      unawaited(_gateResumePlayback(player, _resumeSeekGen, startPos));
    }

    _startHideTimer();
    _startStabilizationTimer();

    _updateHistory(
      positionMs: _resumePosition,
      durationMs: _engineDuration.inMilliseconds,
      force: true,
    );
  }

  void _handleRestartAction() {
    _autoplayTimer?.cancel();
    final player = _player;
    // Invalidar gates/seeks pendientes del resume anterior. Si no, el guard de
    // reanudación ve la posición en 0 y vuelve a saltar a la posición guardada.
    final int gen = ++_resumeSeekGen;
    setState(() {
      _autoplayCountdown = -1;
      _isAutoplayResume = false;
      _isCompleted = false;
      _hasResetPosition = true;
      _resumePosition = 0;
      _resumeCountdownPending = false;
      _resumeGuardUntil = null;
      _resumeGuardRetries = 0;
      _lastManualSeekTime = DateTime.now();
      _lastStablePositionMs = 0;
      _lastFrameMs = 0;
      _isStabilizing = true;
      if (_useNativeMobileSurface) {
        _holdingGen = gen;
        _holdingFirstFrame = true;
      }
    });
    if (!_isOpEd) _historyNotifier?.deleteProgress(widget.contentId, widget.season, _activeEpisode);

    if (!_engineAlive) return;
    _userHasPaused = false;
    if (player != null) {
      unawaited(_restartFromZero(player, gen));
    } else {
      // Motor nativo: reiniciar no necesita el verificador de mpv.
      unawaited(_engineSeek(Duration.zero).then((_) => _enginePlay()));
    }
    _startHideTimer();
  }

  /// Reinicia en 0 y verifica que mpv realmente aplicó el seek. En nativo el
  /// primer seek puede perderse mientras el vo termina de inicializar; el
  /// reintento evita que el video siga desde la posición de reanudación.
  Future<void> _restartFromZero(Player player, int gen) async {
    try {
      await player.seek(Duration.zero);
      if (!mounted || gen != _resumeSeekGen) return;
      _userHasPaused = false;
      await player.play();
      if (!mounted || gen != _resumeSeekGen) return;

      await Future.delayed(const Duration(milliseconds: 300));
      if (!mounted || gen != _resumeSeekGen) return;
      final int pos = player.state.position.inMilliseconds;
      if (pos > 1500) {
        debugPrint('[player] restart: seek(0) no aplicó (pos=$pos), reintentando');
        await player.seek(Duration.zero);
        if (!mounted || gen != _resumeSeekGen) return;
        await player.play();
      }
    } catch (e) {
      debugPrint('[player] restart error: $e');
    }

    if (!mounted || gen != _resumeSeekGen) return;
    if (_useNativeMobileSurface) {
      unawaited(_gateFirstFrame(player, gen));
    } else if (_holdingFirstFrame) {
      setState(() => _holdingFirstFrame = false);
    }
    _startStabilizationTimer();
    _startHideTimer();
  }

  void _handleVolumeStep(double step) {
    _lastManualVolumeTime = DateTime.now();
    _safeSetState(() {
      double currentSnapped = (_volume * 20).round() / 20.0;
      double nextVol = currentSnapped + step;

      if (currentSnapped < 1.0 && nextVol > 1.0) nextVol = 1.0;
      else if (currentSnapped > 1.0 && nextVol < 1.0) nextVol = 1.0;
      else if ((nextVol - 1.0).abs() < 0.02) nextVol = 1.0;
      
      _volume = nextVol.clamp(0.0, 2.0);
      _applyVolume();
      _showVolumeIndicator = true;
      _showBrightnessIndicator = false;
    });
    _indicatorTimer?.cancel();
    _indicatorTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _showVolumeIndicator = false);
    });
  }

  KeyEventResult _handleKeyEvent(KeyEvent event) {
    final key = event.logicalKey;
    final isVolumeKey = key == LogicalKeyboardKey.audioVolumeUp || key == LogicalKeyboardKey.audioVolumeDown;
    
    // Senior Elite Shield: Para las teclas de volumen, interceptamos TODO el ciclo de vida
    // (KeyDown, KeyRepeat, KeyUp) para garantizar que el sistema nunca vea el evento.
    if (isVolumeKey) {
      if (event is KeyDownEvent || event is KeyRepeatEvent) {
        _handleVolumeStep((key == LogicalKeyboardKey.audioVolumeUp) ? 0.05 : -0.05);
      }
      return KeyEventResult.handled;
    }

    if (event is KeyDownEvent) {
      if (_isLocked) return KeyEventResult.ignored;
      
      if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
        final wasPlaying = _enginePlaying;
        if (wasPlaying) {
          _userHasPaused = true;
          _enginePause();
          final ms = _enginePosition.inMilliseconds;
          final duration = _engineDuration.inMilliseconds;
          if (ms > 3000 && duration > 0) {
            _updateHistory(
              positionMs: ms,
              durationMs: duration,
              force: true,
            );
          }
        } else {
          _userHasPaused = false;
          _enginePlay();
        }
        _toggleControls();
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.keyL) {
        _skipForward();
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.keyJ) {
        _skipBackward();
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyF) {
        _toggleFullscreen();
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyM) {
        setState(() {
          _volume = _volume > 0 ? 0.0 : 1.0;
          _applyVolume();
          _showVolumeIndicator = true;
        });
        _indicatorTimer?.cancel();
        _indicatorTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => _showVolumeIndicator = false);
        });
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.keyI) {
        _minimizePlayer();
        return KeyEventResult.handled;
      } else if (key == LogicalKeyboardKey.escape) {
        _handleBackNavigation();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _safeSetState(VoidCallback fn) {
    if (mounted && !_isExiting) {
      setState(fn);
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Senior Shield: Ignorar cambios de métricas si el widget ya no está activo o está saliendo
    if (!mounted || _isExiting) return;

    // Sincronizar el estado de pantalla completa real (especialmente útil en Web con ESC)
    if (kIsWeb) {
      final bool realFullscreen = isAppFullscreen();
      if (realFullscreen != _isFullscreen) {
        _safeSetState(() {
          _isFullscreen = realFullscreen;
        });
      }
    } else {
      _safeSetState(() {});
    }
    
    // Segundo ciclo para asegurar ajuste Web/Móvil tras rotación física
    Future.delayed(const Duration(milliseconds: 100), () {
      _safeSetState(() {});
    });
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    if (!mounted) return;
    setState(() {
      _showControls = !_showControls;
      if (_showControls) _startHideTimer();
    });
  }

  void _showCentralIndicator(bool playing) {
    _centerIndicatorTimer?.cancel();
    setState(() {
      _centerIndicatorIcon = playing ? AurisIcons.play : AurisIcons.pause;
      _showCenterIndicator = true;
    });
    _centerIndicatorTimer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _showCenterIndicator = false);
    });
  }

  void _skipForward() {
    final now = DateTime.now();
    // Senior Logic: Soporte para "Rapid Fire" con acumulación (YouTube Style)
    final bool isRapidFire = _lastManualSeekTime != null && 
                             now.difference(_lastManualSeekTime!).inMilliseconds < 800;
    
    final current = isRapidFire 
        ? Duration(milliseconds: _lastFrameMs) 
        : (_enginePosition);
        
    final target = current + const Duration(seconds: 10);
    _isStabilizing = true;
    _lastManualSeekTime = now;
    _lastFrameMs = target.inMilliseconds;
    _lastStablePositionMs = target.inMilliseconds;
    
    _engineSeek(target);

    // Activamos Visual Feedback con acumulación
    setState(() {
      _lastSkipValue = isRapidFire ? _lastSkipValue + 10 : 10;
      _showRightSkip = true;
      _showLeftSkip = false;
    });

    _skipVisualTimer?.cancel();
    _skipVisualTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() { _showLeftSkip = false; _showRightSkip = false; });
    });
    
    HapticFeedback.lightImpact();
    _startHideTimer();
    _startStabilizationTimer();
    
    _updateHistory(
      positionMs: _lastFrameMs,
      durationMs: _engineDuration.inMilliseconds,
      force: false,
    );
  }

  void _skipBackward() {
    final now = DateTime.now();
    // Senior Logic: Soporte para "Rapid Fire" con acumulación
    final bool isRapidFire = _lastManualSeekTime != null && 
                             now.difference(_lastManualSeekTime!).inMilliseconds < 800;
                             
    final current = isRapidFire 
        ? Duration(milliseconds: _lastFrameMs) 
        : (_enginePosition);
        
    final target = current - const Duration(seconds: 10);
    _isStabilizing = true;
    _lastManualSeekTime = now;
    final finalTarget = target < Duration.zero ? Duration.zero : target;
    _lastFrameMs = finalTarget.inMilliseconds;
    _lastStablePositionMs = finalTarget.inMilliseconds;
    
    _engineSeek(finalTarget);

    // Activamos Visual Feedback con acumulación
    setState(() {
      _lastSkipValue = isRapidFire ? _lastSkipValue + 10 : 10;
      _showLeftSkip = true;
      _showRightSkip = false;
    });

    _skipVisualTimer?.cancel();
    _skipVisualTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() { _showLeftSkip = false; _showRightSkip = false; });
    });

    HapticFeedback.lightImpact();
    _startHideTimer();
    _startStabilizationTimer();

    _updateHistory(
      positionMs: _lastFrameMs,
      durationMs: _engineDuration.inMilliseconds,
      force: false,
    );
  }

  void _skipOpEd() {
    final current = _enginePosition;
    final target = current + const Duration(seconds: 85);
    _isStabilizing = true;
    _lastManualSeekTime = DateTime.now();
    _lastFrameMs = target.inMilliseconds;
    _lastStablePositionMs = target.inMilliseconds;
    
    _engineSeek(target);
    
    _startHideTimer();
    _startStabilizationTimer();

    _updateHistory(
      positionMs: target.inMilliseconds,
      durationMs: _engineDuration.inMilliseconds,
      force: true,
    );
  }

  void _startStabilizationTimer() {
    _stabilizationTimer?.cancel();
    // Senior: 3s es el equilibrio perfecto entre seguridad y experiencia de usuario
    _stabilizationTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _isStabilizing = false);
    });
  }

  /// ¿La pista de audio es Español? (por language normalizado o por título).
  bool _isSpanishAudio(AudioTrack? t) {
    if (t == null) return false;
    final lang = (t.language ?? '').toLowerCase().trim();
    final title = (t.title ?? '').toLowerCase().trim();
    if (lang == 'es' ||
        lang == 'spa' ||
        lang == 'esp' ||
        lang.startsWith('es-') ||
        lang.startsWith('es_') ||
        lang.startsWith('spa') ||
        lang.startsWith('esp')) {
      return true;
    }
    return title.contains('español') ||
        title.contains('espanol') ||
        title.contains('castellano') ||
        title.contains('latino') ||
        title.contains('spanish') ||
        title == 'spa' ||
        title == 'esp' ||
        title == 'es';
  }

  /// Selecciona automáticamente Español cuando el contenedor trae varias pistas
  /// de audio (ej: HLS con EXT-X-MEDIA ES DEFAULT + EN). Se aplica una vez por
  /// stream para no pelear con un cambio manual del usuario.
  void _maybeAutoSelectSpanishAudio(Player player, Tracks tracks) {
    if (_isTrailer || _isOpEd) return;
    final autos =
        tracks.audio.where((t) => t.id != 'auto' && t.id != 'no').toList();
    if (autos.length <= 1) return;
    final key = _currentStreamUrl;
    if (_audioAutoSelectedForUrl == key) return;
    if (_isSpanishAudio(player.state.track.audio)) {
      _audioAutoSelectedForUrl = key;
      return;
    }
    final es = autos.firstWhereOrNull(_isSpanishAudio);
    if (es == null) return;
    _audioAutoSelectedForUrl = key;
    debugPrint(
        '[player audio] auto-ES: id=${es.id} title=${es.title} lang=${es.language}');
    player.setAudioTrack(es);
  }

  /// Props base de mpv para render directo a SurfaceView (prototipo Móvil).
  Future<void> _applyMobileSurfaceBaseProps(dynamic platform) async {
    await platform.setProperty('vo', 'null');
    await platform.setProperty('hwdec', 'mediacodec');
    await platform.setProperty('vid', 'auto');
    await platform.setProperty('opengl-es', 'yes');
    await platform.setProperty('force-window', 'yes');
    await platform.setProperty('gpu-context', 'android');
    await platform.setProperty('sub-use-margins', 'no');
    await platform.setProperty('sub-font-provider', 'none');
    await platform.setProperty('sub-scale-with-window', 'yes');
    await platform.setProperty(
      'hwdec-codecs',
      'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1',
    );
  }

  /// Conecta la SurfaceView nativa a mpv. El orden y el estado compartido con
  /// mini player/PiP viven en [NativeVideoSurfaceBinder].
  Future<void> _applyMobileSurface(
    int viewId,
    int wid,
    int width,
    int height,
  ) async {
    // El primer PlatformView de Flutter tiene id 0: es válido. Solo un id
    // negativo indica que la vista aún no está registrada.
    if (viewId < 0 || wid <= 0) return;
    // Senior HLS Fix: en HLS el onSurface puede llegar antes del primer
    // layout, con width/height = 0. Si devolvíamos sin hacer nada, mpv quedaba
    // sin superficie (audio sí, video negro). Usamos un tamaño de seguridad;
    // mpv lo sobrescribe con los datos reales cuando llegan.
    final int safeW = width > 0 ? width : 1920;
    final int safeH = height > 0 ? height : 1080;
    _mobileViewId = viewId;
    _mobileWid = wid;
    _mobileSurfaceW = safeW;
    _mobileSurfaceH = safeH;
    final player = _player;
    if (player == null) return;
    await NativeVideoSurfaceBinder.attach(
      player: player,
      viewId: viewId,
      wid: wid,
      width: width,
      height: height,
    );
    // El wid ya está enganchado, pero la Surface puede tardar uno o dos frames
    // en presentar el primer frame. Mantener el overlay negro un momento evita
    // que se vea el último frame de la sesión anterior (mini player).
    if (!_nativeSurfaceReady && mounted) {
      _nativeSurfaceReadyTimer?.cancel();
      _nativeSurfaceReadyTimer =
          Timer(const Duration(milliseconds: 300), () {
        if (mounted) {
          debugPrint('[player] native surface ready');
          setState(() => _nativeSurfaceReady = true);
        }
      });
    }
  }

  /// Reenganchar la MISMA superficie nativa tras un reinit del player
  /// (_switchTrack/_switchSource). La TextureView se mantiene viva mientras el
  /// widget esté montado, así que su wid y tamaño siguen siendo válidos. Sin
  /// esto el video queda negro/parado al cambiar de idioma o servidor.
  Future<void> _reattachMobileSurface(
    int viewId,
    int wid,
    int width,
    int height,
  ) async {
    if (viewId < 0 || wid <= 0) return;
    // Evitar reenganchar un wid viejo si ya existe una superficie activa diferente creada por la vista
    if (_mobileWid != null && _mobileWid! > 0 && (_mobileWid != wid || _mobileViewId != viewId)) {
      debugPrint('[native-surface] ignorando reattach de wid viejo ($wid), activo es $_mobileWid');
      return;
    }
    final player = _player;
    if (player == null) return;
    // Senior HLS Fix: mismo rationale que _applyMobileSurface — usar un
    // tamaño de seguridad cuando no se conoce para no dejar a mpv sin
    // superficie (video negro con audio).
    final int safeW = width > 0 ? width : 1920;
    final int safeH = height > 0 ? height : 1080;
    _mobileViewId = viewId;
    _mobileWid = wid;
    _mobileSurfaceW = safeW;
    _mobileSurfaceH = safeH;
    debugPrint(
        '[native-surface] reattach view=$viewId wid=$wid ${width}x$height '
        'player=${player.hashCode}');
    try {
      await NativeVideoSurfaceBinder.attach(
        player: player,
        viewId: viewId,
        wid: wid,
        width: width,
        height: height,
      );
    } catch (e) {
      debugPrint('[native-surface] reattach error: $e');
    }
    // La superficie ya estaba lista: no reiniciar el timer de overlay.
    if (mounted && !_nativeSurfaceReady) {
      _nativeSurfaceReadyTimer?.cancel();
      _nativeSurfaceReadyTimer =
          Timer(const Duration(milliseconds: 200), () {
        if (mounted) {
          setState(() => _nativeSurfaceReady = true);
        }
      });
    }
  }

  /// Reenganchar la superficie nativa con un delay: el nuevo decoder del
  /// _switchTrack necesita unos ms para inicializar antes de que el wid esté
  /// listo. Un attach inmediato puede llegar antes y el player queda sin
  /// superficie (video negro al cambiar de idioma).
  void _reattachMobileSurfaceDelayed(
    int viewId,
    int wid,
    int width,
    int height,
  ) {
    Future.delayed(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      unawaited(_reattachMobileSurface(viewId, wid, width, height));
    });
  }

  Future<void> _pushMobileVideoSize() async {
    if (!_useNativeMobileSurface) return;
    final player = _player;
    if (player == null) return;
    await NativeVideoSurfaceBinder.updateVideoSize(player);
  }

  void _onMobileSurfaceDestroyed(int viewId, int? wid) {
    if (_mobileViewId == viewId) {
      _mobileViewId = null;
      _mobileWid = null;
      _mobileSurfaceW = 0;
      _mobileSurfaceH = 0;
      _nativeSurfaceReadyTimer?.cancel();
      if (mounted && _nativeSurfaceReady) {
        setState(() => _nativeSurfaceReady = false);
      }
    }
    unawaited(NativeVideoSurfaceBinder.detach(
      _player,
      viewId: viewId,
      wid: wid,
    ));
  }

  /// Subtítulos en Flutter sobre la SurfaceView nativa. Con
  /// vo=mediacodec_embed mpv no compone su OSD sobre la superficie, así que
  /// usamos el stream de subtítulos de media_kit.
  Widget _mobileSubtitleOverlay(UserSettings settings) {
    final player = _player;
    if (player == null) return const SizedBox.shrink();
    return Positioned(
      left: 0,
      right: 0,
      bottom: _showControls ? 160 : 60,
      child: IgnorePointer(
        child: StreamBuilder<List<String>>(
          stream: player.stream.subtitle,
          builder: (context, snapshot) {
            final lines = snapshot.data ?? const <String>[];
            if (lines.isEmpty) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final line in lines)
                    Text(
                      line,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        height: 1.2,
                        fontSize: 24 * settings.subtitleSize,
                        color: Color(settings.subtitleColor),
                        fontWeight: FontWeight.bold,
                        backgroundColor: Colors.black38,
                        shadows: const [
                          Shadow(blurRadius: 4, color: Colors.black),
                        ],
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildMobileSurfaceFitted(Widget surface) {
    final player = _player;
    if (player == null) return surface;
    return StreamBuilder<int?>(
      stream: player.stream.width,
      initialData: player.state.width,
      builder: (context, widthSnap) {
        return StreamBuilder<int?>(
          stream: player.stream.height,
          initialData: player.state.height,
          builder: (context, heightSnap) {
            final int w = widthSnap.data ?? 0;
            final int h = heightSnap.data ?? 0;
            final double aspect = (w > 0 && h > 0) ? w / h : 16 / 9;
            return LayoutBuilder(
              builder: (context, constraints) {
                final double cw = constraints.maxWidth;
                final double ch = constraints.maxHeight;
                if (!cw.isFinite || !ch.isFinite || cw <= 0 || ch <= 0) {
                  return surface;
                }
                double sw;
                double sh;
                if (_videoFit == BoxFit.fill) {
                  sw = cw;
                  sh = ch;
                } else if (_videoFit == BoxFit.cover) {
                  if (cw / ch > aspect) {
                    sw = cw;
                    sh = cw / aspect;
                  } else {
                    sh = ch;
                    sw = ch * aspect;
                  }
                } else {
                  if (cw / ch > aspect) {
                    sh = ch;
                    sw = ch * aspect;
                  } else {
                    sw = cw;
                    sh = cw / aspect;
                  }
                }
                return OverflowBox(
                  alignment: Alignment.center,
                  minWidth: sw,
                  maxWidth: sw,
                  minHeight: sh,
                  maxHeight: sh,
                  child: surface,
                );
              },
            );
          },
        );
      },
    );
  }

  // ==================================================================
  // Puente de motor (media_kit <-> ExoPlayer)
  // ==================================================================
  // Controles, gestos y overlays hablan siempre por aqui: con
  // PLAYER_ENGINE=exo el unico motor que reproduce es el nativo y `_player`
  // (media_kit) ni siquiera existe.

  bool get _useExoEngine => mobile_exo.ExoPlayerConfig.useExoPlayer;

  bool get _engineAlive =>
      _useExoEngine ? _exoPlayer != null : _player != null;

  /// Motores que pintan el video fuera del arbol de Flutter (SurfaceView de
  /// media_kit y ExoPlayer). En ellos `playing` o `buffering == false` no
  /// garantizan que el primer frame este en pantalla, asi que el overlay de
  /// carga se retira solo cuando la posicion real avanza.
  bool get _engineWaitsForFirstFrame =>
      _useExoEngine || _useNativeMobileSurface;

  Duration get _enginePosition => _useExoEngine
      ? (_exoPlayer?.state.position ?? Duration.zero)
      : (_player?.state.position ?? Duration.zero);

  Duration get _engineDuration => _useExoEngine
      ? (_exoPlayer?.state.duration ?? Duration.zero)
      : (_player?.state.duration ?? Duration.zero);

  Duration get _engineBuffer => _useExoEngine
      ? (_exoPlayer?.state.buffer ?? Duration.zero)
      : (_player?.state.buffer ?? Duration.zero);

  bool get _enginePlaying => _useExoEngine
      ? (_exoPlayer?.state.playing ?? false)
      : (_player?.state.playing ?? false);

  bool get _engineBuffering => _useExoEngine
      ? (_exoPlayer?.state.buffering ?? false)
      : (_player?.state.buffering ?? false);

  Future<void> _enginePlay() async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.play();
    } else {
      await _player?.play();
    }
  }

  Future<void> _enginePause() async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.pause();
    } else {
      await _player?.pause();
    }
  }

  Future<void> _engineSeek(Duration position) async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.seek(position);
    } else {
      await _player?.seek(position);
    }
  }

  Future<void> _engineSetRate(double rate) async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.setRate(rate);
    } else {
      await _player?.setRate(rate);
    }
  }

  /// media_kit usa porcentaje (0..100); el motor nativo 0..1.
  Future<void> _engineSetVolume(double volume) async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.setVolume(volume / 100.0);
    } else {
      await _player?.setVolume(volume);
    }
  }

  Future<void> _engineStop() async {
    if (!_engineAlive) return;
    if (_useExoEngine) {
      await _exoPlayer?.stop();
    } else {
      await _player?.stop();
    }
  }

  Stream<bool> get _enginePlayingStream => _useExoEngine
      ? (_exoPlayer?.streams.playing.stream ?? const Stream<bool>.empty())
      : (_player?.stream.playing ?? const Stream<bool>.empty());

  Stream<Duration> get _enginePositionStream => _useExoEngine
      ? (_exoPlayer?.streams.position.stream ?? const Stream<Duration>.empty())
      : (_player?.stream.position ?? const Stream<Duration>.empty());

  Stream<Duration> get _engineBufferStream => _useExoEngine
      ? (_exoPlayer?.streams.buffer.stream ?? const Stream<Duration>.empty())
      : (_player?.stream.buffer ?? const Stream<Duration>.empty());

  /// Debounce de buffering con la misma config remota que media_kit.
  int get _engineBufferingDebounceMs {
    final PlaybackConfig? cfg = ref.read(playbackConfigProvider).valueOrNull;
    return cfg?.bufferingDebounceMs ??
        PlaybackConfig.defaults.bufferingDebounceMs;
  }

  // ---- Listeners compartidos por los dos motores ---------------------

  void _onEnginePlaying(bool playing) {
    if (!mounted) return;
    // Wake lock: se mantiene encendida solo mientras hay reproduccion.
    if (!playing) {
      _releaseWakeLock();
      return;
    }
    _acquireWakeLock();
    setState(() {
      _playbackError = null;
      // FIX Episodio: con motor que pinta fuera de Flutter (SurfaceView o
      // ExoPlayer) NO limpiamos `_isLoading` aquí. El evento `playing` puede
      // dispararse cuando el audio arranca, antes de que el primer frame del
      // video nuevo llegue a la pantalla. Si lo limpiamos, el overlay de
      // "Cargando..." se retira y queda visible el frame congelado de la
      // sesión anterior (audio del nuevo episodio, video congelado). El
      // `_posSubscription` es quien retira `_isLoading` cuando la posición
      // real avanza (primer frame presentado).
      if (!_engineWaitsForFirstFrame) _isLoading = false;
      _webNeedsInteraction = false;
      _extractRefreshCount = 0;
    });
    _applyVolume();
  }

  void _onEngineError(String message) {
    if (!mounted) return;
    
    final String errorMsg = message.toString();

    // Senior Web Fix: Detectar bloqueo de autoplay por falta de interacción del usuario
    if (kIsWeb && errorMsg.contains('interact')) {
      debugPrint('[player web] Autoplay bloqueado. Requiere interacción del usuario.');
      setState(() {
        _webNeedsInteraction = true;
        _isLoading = false;
      });
      return;
    }

    if (errorMsg.contains('DEMUXER_ERROR') || errorMsg.contains('COULD_NOT_PARSE')) {
      // La URL firmada murió (tokens vimeos rotan por extract). Re-extraer
      // con backoff en vez de reintentar la misma URL en loop (eso generaba
      // la tormenta de 403s en el server). Trailers/YouTube no expiran:
      // esos sí reintentan la misma URL como antes.
      if (!_isTrailer && _extractRefreshCount < _kMaxExtractRefresh) {
        _extractRefreshCount++;
        PlaybackTelemetry.instance.markError('AURI1002');
        final wait = Duration(seconds: _extractRefreshCount == 1 ? 2 : 5);
        debugPrint('[player recovery] URL expirada? Refresh extract #$_extractRefreshCount en ${wait.inSeconds}s...');
        Future.delayed(wait, () {
          if (!mounted) return;
          // Invalidar SOLO esta instancia (no toda la familia): invalidar la
          // familia reconstruía Consumers defunctos de otras pantallas
          // (prefetch) → crash markNeedsBuild. Lee estado actual por si el
          // usuario cambió de servidor en la espera.
          try {
            ref.invalidate(extractProvider(ExtractParams(
              url: _currentSourceUrl,
              source: _currentSource,
              category: widget.category,
            )));
          } catch (_) {
            ref.invalidate(extractProvider);
  ref.invalidate(extractStreamProvider);
          }
          setState(() {
            _hasInitialized = false;
            _isLoading = true;
            _playbackError = null;
            _extractTracks = [];
          });
        });
      } else {
        debugPrint('[player recovery] Sin más refreshes (intentos agotados o trailer). Reintentando misma URL...');
        _retryPlayback();
      }
      return;
    }

    if (kIsWeb && message.contains('interrupted')) {
      debugPrint('[player] Ignorando error de interrupción normal en Web');
      return;
    }

    // Ignorar errores no fatales de comandos MPV (ej. seek antes de que el demuxer esté listo)
    if (errorMsg.contains('_command(seek') ||
        errorMsg.contains('seek') ||
        errorMsg.contains('command event')) {
      debugPrint('[player] Ignorando error no fatal de comando MPV: $errorMsg');
      return;
    }

    debugPrint('[player] error: $message');
    final errInfo = describePlaybackError(message);
    PlaybackTelemetry.instance.markError(errInfo.code);
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      if (_enginePlaying) return;
      setState(() {
        _isLoading = false;
        _playbackError = errInfo.display;
      });
    });
  
  }

  void _onEnginePosition(Duration pos) {
    if (!mounted) return;
    _reportStatusToRemote(); // Reportar a Auris Remote
    final ms = pos.inMilliseconds;
    if (ms > 0) PlaybackTelemetry.instance.markFirstFrame();
    final duration = _engineDuration.inMilliseconds;

    // Senior UI Fix: Sincronizar la desaparición del cargando con el inicio real de audio/video.
    if (mounted && _enginePlaying && ms > 0) {
      final bool posIsReady = _resumePosition > 3000
          ? ((ms - _resumePosition).abs() < 5000 || ms >= _resumePosition)
          : ms > 100;
      if (posIsReady) {
        _hasResetPosition = true;
        if (_isLoading || _holdingFirstFrame || !_nativeSurfaceReady) {
          setState(() {
            _isLoading = false;
            _holdingFirstFrame = false;
            _nativeSurfaceReady = true;
          });
        }
      }
    }

    if (!_hasResetPosition) {
      if (_resumePosition > 3000) {
        if ((ms - _resumePosition).abs() < 5000) _hasResetPosition = true;
        return;
      } else {
        _hasResetPosition = true; 
        return;
      }
    }

    // Senior Resume Fix: Solo nativo. Si tras confirmar la reanudación la
    // posición cae a ~0 (demuxer reiniciado por error de codec av1/buffering),
    // re-aplicamos el seek al punto de reanudación. Limitado a pocos intentos
    // y se ignora si el usuario buscó manualmente o pausó.
    if (!kIsWeb &&
        _resumePosition > 3000 &&
        _resumeGuardRetries < 3 &&
        _resumeGuardUntil != null &&
        DateTime.now().isBefore(_resumeGuardUntil!) &&
        ms < 1000 &&
        !_userHasPaused &&
        (_lastManualSeekTime == null ||
            DateTime.now().difference(_lastManualSeekTime!) > const Duration(seconds: 5))) {
      _resumeGuardRetries++;
      debugPrint('[player] Resume guard: posición cayó a $ms tras confirmar $_resumePosition. Re-seeking.');
      _lastStablePositionMs = _resumePosition;
      _lastFrameMs = _resumePosition;
      _engineSeek(Duration(milliseconds: _resumePosition));
      _isStabilizing = true;
      _startStabilizationTimer();
      return;
    }

    final bool isTrustworthy = !_isStabilizing && _enginePlaying && !_engineBuffering;

    if (isTrustworthy) {
      final int timeDiff = (ms - _lastStablePositionMs).abs();
      if (timeDiff > 600000 && _lastStablePositionMs > 0) {
        debugPrint('[PlaybackHistory] BLOQUEO DE SEGURIDAD: Salto detectado de ${timeDiff/1000}s. Reintentando seek a $_lastStablePositionMs');
        _engineSeek(Duration(milliseconds: _lastStablePositionMs));
        _isStabilizing = true; 
        _startStabilizationTimer();
        return;
      }

      _lastStablePositionMs = ms;
      _resumePosition = ms;

      if ((ms - _lastUiPersistenceMs).abs() > 5000 && ms > 5000 && duration > 0) {
        _lastUiPersistenceMs = ms;
        _updateHistory(positionMs: ms, durationMs: duration);
      }

      if (!_isOpEd) {
        final double progress = ms / duration;
        final Duration remaining = Duration(milliseconds: duration - ms);

        if (_policy.preloadNext && progress >= 0.90) {
          ref.read(playerPreloadControllerProvider).triggerNextPreload(
            currentSource: _currentSource, 
            currentEpisode: _activeEpisode, 
            totalEpisodes: widget.totalEpisodes, 
            currentSourceUrl: _currentSourceUrl,
            category: widget.category,
          );
        }

        // En vivo/directo M3U no hay "siguiente episodio": nunca mostrar
        // el overlay ni arrancar su countdown.
        bool shouldShowNext = false;
        if (!_isLiveStream) {
          if (_policy.nextContentThreshold != null && progress >= _policy.nextContentThreshold!) {
            shouldShowNext = true;
          } else if (_policy.remainingTimeThreshold != null && remaining <= _policy.remainingTimeThreshold!) {
            shouldShowNext = true;
          }
        }

        if (shouldShowNext && !_showNextNotifier.value) {
          // DIFERIMIENTO ASÍNCRONO TOTAL: Sacar la actualización del frame actual
          Future.delayed(Duration.zero, () {
            if (mounted) _showNextNotifier.value = true;
          });
        } else if (!shouldShowNext && _showNextNotifier.value) {
          Future.delayed(Duration.zero, () {
            if (mounted) {
              _showNextNotifier.value = false;
              if (_autoplayCountdown >= 0 && !_isAutoplayResume) {
                _autoplayTimer?.cancel();
                setState(() => _autoplayCountdown = -1);
              }
            }
          });
        }
      }
    }
    _lastFrameMs = ms;
  
  }

  void _onEngineBuffering(bool buffering, int debounceMs) {
    if (buffering) {
      PlaybackTelemetry.instance.markBufferingStart();
    } else {
      PlaybackTelemetry.instance.markBufferingEnd();
    }
    if (!mounted) return;
    if (_enginePlaying && buffering) return;
    _bufferingDebounceTimer?.cancel();
    if (buffering) {
      _bufferingDebounceTimer = Timer(Duration(milliseconds: debounceMs), () {
        if (mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _isLoading = true);
          });
        }
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          // FIX Episodio: con motor que pinta fuera de Flutter (SurfaceView o
          // ExoPlayer) NO limpiamos `_isLoading` aquí. El evento
          // `buffering == false` puede dispararse antes de que el primer frame
          // del video nuevo llegue a la pantalla; limpiarlo aquí borraba el
          // overlay de "Cargando..." prematuramente, dejando visible el frame
          // congelado de la sesión anterior. El `_posSubscription` retira
          // `_isLoading` cuando la posición real avanza (`ms > 100`), indicando
          // que el frame fue presentado.
          if (!_engineWaitsForFirstFrame) {
            setState(() => _isLoading = false);
          }
        }
      });
    }
  
  }

  void _onEngineCompleted(bool completed) {
    if (mounted) setState(() => _isCompleted = completed);
    
    if (completed && !_isStabilizing) {
      final ms = _enginePosition.inMilliseconds;
      final duration = _engineDuration.inMilliseconds;
      if (ms > 0 && _lastStablePositionMs > 0 && (ms - _lastStablePositionMs).abs() > 600000) {
         debugPrint('[player] EOF falso detectado por latencia de red. Ignorando.');
         return;
      }

      if (duration > 0 && ms > (duration * 0.9)) {
         _updateHistory(
          positionMs: duration,
          durationMs: duration,
          force: false,
        );
        if (!_isOpEd && !_isTrailer && _currentEpisode != null && widget.totalEpisodes != null) {
          final currentEpNum = int.tryParse(_currentEpisode!) ?? 0;
          if (currentEpNum > 0 && currentEpNum < widget.totalEpisodes!) {
            final nextEpNum = currentEpNum + 1;
            _historyNotifier?.updatePosition(
              contentId: widget.contentId,
              season: widget.season,
              episode: nextEpNum.toString(),
              positionMs: 0,
              durationMs: 0,
              title: widget.title,
              metadataTitle: widget.metadataTitle,
              posterUrl: widget.posterUrl,
              bannerUrl: widget.bannerUrl,
              category: widget.category,
              source: widget.source,
              totalEpisodes: widget.totalEpisodes,
              force: true,
            );
          }
        }
        if (!_isOpEd && !_isTrailer && _autoplayCountdown == -1) _startAutoplayCountdown(isResume: false);
      }
    }
  
  }

  /// Conecta los streams nativos a los mismos handlers que media_kit.
  void _setupExoListeners() {
    final exo = _exoPlayer;
    if (exo == null) return;

    _posSubscription?.cancel();
    _bufferingSubscription?.cancel();
    _completedSubscription?.cancel();
    _errorSubscription?.cancel();
    _playingSubscription?.cancel();
    _tracksSubscription?.cancel();

    _playingSubscription = exo.streams.playing.stream.listen(_onEnginePlaying);
    _posSubscription = exo.streams.position.stream.listen(_onEnginePosition);
    _bufferingSubscription = exo.streams.buffering.stream
        .listen((b) => _onEngineBuffering(b, _engineBufferingDebounceMs));
    _completedSubscription =
        exo.streams.completed.stream.listen(_onEngineCompleted);
    _errorSubscription = exo.streams.error.stream.listen(_onEngineError);
  }

  /// Abre el stream en el motor nativo con la misma posicion/estado que el
  /// flujo de media_kit (reanudacion, autoplay y overlay de carga).
  Future<void> _startExoPlayback(
    String videoUrl,
    Map<String, String> headers,
  ) async {
    _exoPlayer ??= mobile_exo.AurisExoPlayer();
    _setupExoListeners();

    // Notificación / lock screen / Bluetooth: el handler habla con el motor
    // nativo, igual que la rama media_kit (antes la rama exo salía antes de
    // `audioHandler.attach` y no había controles del sistema).
    audioHandler.attachExo(
      _exoPlayer!,
      title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
      artist: widget.category,
      artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
          ? widget.bannerUrl
          : widget.posterUrl,
    );

    final bool resume = _resumePosition > 3000 && !_isAutoplayResume;
    try {
      await _exoPlayer!.open(
        videoUrl,
        headers: headers,
        startAt: Duration(milliseconds: resume ? _resumePosition : 0),
        autoplay: !_isAutoplayResume,
      );
      debugPrint('[player exo] open startAt=${resume ? _resumePosition : 0} '
          'autoplay=${!_isAutoplayResume} url=$videoUrl');

      if (!mounted) return;
      setState(() {
        _hasResetPosition = true;
        _showControls = true;
        _isStabilizing = false;
        if (_isAutoplayResume) _isLoading = false;
      });
      _startHideTimer();

      if (_resumeCountdownPending) {
        _resumeCountdownPending = false;
        _startAutoplayCountdown(isResume: true);
      }
    } catch (e) {
      debugPrint('[player exo] open error: $e');
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _playbackError = 'No se pudo abrir el video con ExoPlayer.';
      });
    }
  }

  Future<void> _initPlayer(String videoUrl, [Map<String, String> headers = const {}]) async {
    // Detect if this is a WebM file (OP/ED often uses WebM container)
    _isWebM = videoUrl.toLowerCase().contains('.webm');
    debugPrint('[player] native flag=$_useNativeMobileSurface isWebM=$_isWebM');
    // Senior Youtube Fix: Detectar URLs de YouTube para usar el player especializado
    // y evitar errores del motor nativo (MPV) sin yt-dlp.
    if (videoUrl.contains('youtube.com') || videoUrl.contains('youtu.be') || _currentSource == 'YouTube' || widget.source == 'YouTube') {
      final id = _extractYoutubeId(videoUrl);
      if (id != null) {
        _initYoutubePlayer(id);
        return;
      }
    }

    // En Android el backend devuelve URLs con localhost:3000 (el servidor corre
    // en el PC); hay que apuntar a la IP real de la LAN para que el dispositivo
    // pueda llegar al servidor.
    videoUrl = ApiEndpoints.fixUrl(videoUrl);

    // Config remota de playback: dispara la descarga (no bloquea) y usa los
    // valores actuales; si aún no cargó, defaults = valores hardcodeados previos.
    final pcfg = ref.read(playbackConfigProvider).valueOrNull ?? PlaybackConfig.defaults;
    PlaybackTelemetry.instance.configure(pcfg);
    PlaybackTelemetry.instance.beginSession();
    _isHls = videoUrl.contains('.m3u8');
    final bool isHls = _isHls;

    // Senior Quality Fix: Guardar el stream base para poder volver a "Automático".
    _currentStreamUrl = videoUrl;
    _currentStreamHeaders = headers;
    
    // Senior: Obtener historial al inicio para setear la propiedad 'start' de MPV
    // [PlaybackHistory] Ignoramos historial para OP/ED y Tráilers
    final history = (_isOpEd || _isTrailer) ? null : _historyNotifier?.getProgress(widget.contentId, widget.season, _activeEpisode);
    final int historyPos = (history != null && history.positionInMilliseconds > 3000) ? history.positionInMilliseconds : 0;

    final bool isSwitching = _resumePosition > 0;
    // Senior Autoplay Fix: Si venimos de una navegación de episodio, saltamos el
    // diálogo de "reanudar" aunque el widget se haya recreado (widget.skipResume).
    final bool skipResume = _skipResumeOnNextInit || widget.skipResume;
    _skipResumeOnNextInit = false;
    // Invalidar loops de resume-retry de inits anteriores (ver campo).
    _resumeSeekGen++;

    _lastVideoUrl = videoUrl;
    _lastVideoHeaders = headers;
    _playbackError = null;
    _isCompleted = false;
    _loadWatchdogTimer?.cancel();
    _userHasPaused = false;

    setState(() {
      _isLoading = true;
      _autoplayCountdown = -1;
      _isAutoplayResume = false;
      _resumeCountdownPending = false;
      // Modo nativo: cubrir el arranque desde el primer frame. En HLS el
      // `open()` puede tardar varios segundos y un evento `playing` prematuro
      // apaga `_isLoading`; sin este gate la UI del player queda visible antes
      // de que exista el primer frame. `_gateFirstFrame` lo retira al validar
      // posición o a los 6s.
      _holdingFirstFrame = false;
      _holdingGen = -1;
      if (!isSwitching) {
        if (!skipResume && widget.startPosition != null && widget.startPosition! > 3000) {
           _resumePosition = widget.startPosition!;
           _hasResetPosition = false; 
        } else if (!skipResume && historyPos > 0) {
           _resumePosition = historyPos;
           _hasResetPosition = false;
           // Nativo: el countdown se lanza al terminar open()/seek, no ahora.
           if (!kIsWeb) _resumeCountdownPending = true;
           // En lugar de mostrar el diálogo estático, disparamos el contador blanco de reanudación
           WidgetsBinding.instance.addPostFrameCallback((_) {
             if (mounted) _startAutoplayCountdown(isResume: true);
           });
        } else {
           _resumePosition = 0;
           _hasResetPosition = true; 
        }
      }
      
      _isStabilizing = true; 
      _lastFrameMs = _resumePosition; 
      _lastStablePositionMs = _resumePosition;
      if (_useNativeMobileSurface) {
        _holdingGen = _resumeSeekGen;
        _holdingFirstFrame = true;
      }
    });

    debugPrint('[player] init resume=${_resumePosition} resumeCountdown=$_isAutoplayResume url=$videoUrl (HLS=$isHls)');

    // Senior Resume Fix: Tras confirmar la reanudación, vigilar la posición
    // durante 30s. Si mpv reinicia el demuxer desde 0 (p.ej. "Could not open
    // codec" en av1), el guard re-aplica el seek al punto de reanudación.
    if (_resumePosition > 3000) {
      _resumeGuardUntil = DateTime.now().add(const Duration(seconds: 30));
      _resumeGuardRetries = 0;
    } else {
      _resumeGuardUntil = null;
      _resumeGuardRetries = 0;
    }

    if (_webViewController != null) {
      setState(() {
        _webViewController = null;
      });
    }

    // Senior: Registrar el contenido en el Provider global para que el MiniPlayer tenga data.
    // [Continuity Fix] Pasamos triggerOpen: false porque esta pantalla asume el control
    // total del comando open() (headers, posiciones, etc) para evitar audio doble.
    ref.read(activePlayerProvider.notifier).play(
      item: MediaItem(
        id: widget.contentId,
        title: widget.title ?? _displayTitle,
          posterUrl: widget.posterUrl ?? '',
        bannerUrl: widget.bannerUrl,
        logoUrl: widget.logoUrl,
        // Taxonomía fiel (Core): series del server de pelis ya no se guardan
        // como 'anime'; kind/year viajan para reaperturas exactas.
        type: mediaTypeFromCategory(widget.category),
        kind: widget.kind,
        year: widget.year,
      ),
      url: videoUrl,
      episode: _activeEpisode,
      season: widget.season,
      source: _currentSource,
      triggerOpen: false,
      // En modo exo el stream lo abre `_startExoPlayback`; crear el Player
      // de media_kit dejaria un segundo motor (audio doble y estado
      // desincronizado).
      createPlayer: !_useExoEngine,
      episodeTitle: ref.read(activePlayerProvider.notifier).episodeInfoFor(_activeEpisode)?.title,
    );

    final Map<String, String> engineHeaders = Map.from(headers);
    if (videoUrl.contains('animethemes.moe') &&
        !engineHeaders.containsKey('Referer')) {
      engineHeaders['Referer'] = 'https://animethemes.moe/';
    }

    if (_useExoEngine) {
      await _startExoPlayback(videoUrl, engineHeaders);
      return;
    }

    if (_player == null) {
      final active = ref.read(activePlayerProvider);
      if (mounted) {
        setState(() {
          _player = active.player;
          _controller = active.controller;
        });
      }
    }

    if (_player == null) return; // Fail safe
    final player = _player!;

    audioHandler.attach(
      player,
      title: widget.metadataTitle ?? widget.title ?? 'AurisTV',
      artist: widget.category,
      artUri: (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
          ? widget.bannerUrl
          : widget.posterUrl,
    );

    _posSubscription?.cancel();
    _bufferingSubscription?.cancel();
    _completedSubscription?.cancel();
    _errorSubscription?.cancel();
    _logSubscription?.cancel();
    _playingSubscription?.cancel();
    _tracksSubscription?.cancel();
    _audioAutoSelectedForUrl = null;

    // Si el video arranca a reproducirse (p.ej. tras un error de codec no
    // fatal en una pista de audio), retiramos cualquier cartel de error.
    // Audio multi-pista (HLS EXT-X-MEDIA ES/EN): mpv arranca con la primera
    // pista; forzamos Español una vez aparecen las pistas reales.
    _posSubscription = player.stream.position.listen(_onEnginePosition);
    _bufferingSubscription = player.stream.buffering
        .listen((b) => _onEngineBuffering(b, pcfg.bufferingDebounceMs));
    _completedSubscription =
        player.stream.completed.listen(_onEngineCompleted);
    _errorSubscription = player.stream.error.listen(_onEngineError);
    _playingSubscription = player.stream.playing.listen(_onEnginePlaying);

    _tracksSubscription = player.stream.tracks.listen((tracks) {
      if (mounted) _maybeAutoSelectSpanishAudio(player, tracks);
    });

    _logSubscription = player.stream.log.listen((entry) {
      final m = entry.text.toLowerCase();
      if (m.contains('property not found') && m.contains('osc')) return;
      if (m.contains('failed to parse temporal unit')) {
        _diagPosCount++; 
        if (_diagPosCount > 50 && _resetRetryCount < 4) {
           debugPrint('[player] CRITICAL: Massive parsing errors. Forcing Software Fallback...');
           _forceSoftwareRestart(videoUrl, headers);
        }
      }

      if (m.contains('error') ||
          m.contains('fail') ||
          m.contains('cannot') ||
          m.contains('unable')) {
        debugPrint('[player log] ${entry.text}');
      }
    });


    // Detect if this is a WebM file (OP/ED often uses WebM container)
    final bool isWebM = videoUrl.toLowerCase().contains('.webm');
    
    try {
      final platform = player.platform as dynamic;
      if (!kIsWeb) {
        // Senior Ultra-Smooth Buffer Tuning:
        // Optimizamos para un desplazamiento (Seeking) fluido y un colchón de red ininterrumpido.
        // En el perfil tv-parity usamos los mismos valores que el player TV
        // para aislar el salto inicial del demuxer en Android.
        debugPrint('[player] mpv profile=${_tvMpvParityTest ? 'tv-parity' : 'mobile'}');
        debugPrint('[player] detected WebM: $isWebM');
        platform.setProperty('msg-level', 'all=error');
        platform.setProperty('cache', 'yes');
        platform.setProperty('cache-on-disk', 'no');
        
        platform.setProperty('demuxer-max-bytes', _tvMpvParityTest ? '67108864' : '134217728');
        if (!_tvMpvParityTest) {
          platform.setProperty('demuxer-max-back-bytes', '33554432');
        }
        platform.setProperty('demuxer-readahead-secs', '30');
        
        // PRUEBA: no sincronizar el video contra el reloj de audio. Con la
        // textura de media_kit, el vo se reinicia al conocer los parámetros
        // del stream; si el video se sincroniza contra audio, tras ese reinit
        // salta a la posición que ya lleva el audio (~12s). Con
        // display-resample el reinit debe conservar la posición de video.
        platform.setProperty('video-sync', 'display-resample');
        platform.setProperty('mc', '0.1');
        platform.setProperty('autosync', '1');
        
        // Estabilidad de audio y reanudación
        platform.setProperty('audio-buffer', '${pcfg.audioBufferSecFor(kIsWeb)}');
        platform.setProperty('volume-max', '200');
        platform.setProperty('cache-pause', 'yes'); 
        if (!_tvMpvParityTest) {
          platform.setProperty('cache-pause-initial', 'yes');
          platform.setProperty('cache-pause-wait', '3'); // Esperar 3s tras seek para fluidez
        }

        // Bloque de lectura de red optimizado para 5G/Wi-Fi
        platform.setProperty('stream-buffer-size', pcfg.streamBufferSizeFor(kIsWeb));
        
        if (isWebM) {
          // WebM (VP9/AV1) compatibility fixes for OP/ED
          // Use software decoding and gpu vo for stable playback
          platform.setProperty('hwdec', 'no'); // Forzar software para VP9/AV1
          platform.setProperty('vd-lavc-threads', '1'); // Menos threads para SW
          platform.setProperty('vo', 'gpu'); // Usar gpu vo en vez de mediacodec_embed
          platform.setProperty('gpu-context', 'sdl');
          debugPrint('[player] WebM detected: using software decoder + gpu vo');
        } else if (isHls) {
          // HLS: el device no tiene MediaCodec de AV1 (falla "Could not open
          // codec"). Con hwdec=no mpv usa su propio decoder software (lavc)
          // que sí decodifica AV1. Si _useNativeMobileSurface es false,
          // debemos usar vo=gpu ya que mediacodec_embed requiere un wid (WinID)
          // nativo y de lo contrario mpv crashea con SIGABRT en C.
          platform.setProperty('hwdec', 'no'); // Forzar software para AV1/HLS
          platform.setProperty('vd-lavc-threads', '2'); // SW: menos threads = más estable
          if (_useNativeMobileSurface) {
            platform.setProperty('vo', 'mediacodec_embed');
            debugPrint('[player] HLS detected: using software decoder + mediacodec_embed vo');
          } else {
            platform.setProperty('vo', 'gpu');
            platform.setProperty('gpu-context', 'sdl');
            debugPrint('[player] HLS detected: using software decoder + gpu vo');
          }
        } else {
          platform.setProperty('vd-lavc-threads', _tvMpvParityTest ? '0' : '4');
          platform.setProperty('hwdec', 'auto-safe'); // Senior Fix: HW con fallback seguro (estilo YouTube); si falla, mpv cae a SW
        }
        platform.setProperty('tls-verify', 'no');
        
        // Eliminamos agresividad en fflags que causaba frames rotos
        platform.setProperty('demuxer-lavf-o', _tvMpvParityTest
            ? 'probesize=5000000,analyzeduration=5000000,seek2any=1'
            : 'probesize=10000000,analyzeduration=10000000,seek2any=1');
        platform.setProperty('user-agent', engineHeaders['User-Agent'] ?? 'Mozilla/5.0');

        if (engineHeaders.containsKey('Referer')) {
          platform.setProperty('referrer', engineHeaders['Referer']!);
        }
      }
    } catch (_) {}

    if (_useNativeMobileSurface) {
      // Prototipo nativo: nada de textura media_kit. mpv pinta directo sobre
      // la SurfaceView con vo=mediacodec_embed (mismo camino que TV), así que
      // no existe el reinit de vo=gpu que provocaba el salto inicial.
      _controller = null;
      try {
        await _applyMobileSurfaceBaseProps(player.platform as dynamic);
      } catch (e) {
        debugPrint('[player] native base props error: $e');
      }
      if (mounted) {
        setState(() => _mobileSurfaceMounted = true);
        await WidgetsBinding.instance.endOfFrame;
      }
      debugPrint(
          '[player] native surface mounting (view=$_mobileViewId wid=$_mobileWid)');

      // El tamaño real puede llegar después de enganchar la superficie.
      unawaited(_mobileWidthSub?.cancel());
      unawaited(_mobileHeightSub?.cancel());
      _mobileWidthSub = player.stream.width.listen((_) {
        unawaited(_pushMobileVideoSize());
      });
      _mobileHeightSub = player.stream.height.listen((_) {
        unawaited(_pushMobileVideoSize());
      });
    } else {
      final bool hadController = _controller != null;
      _controller ??= VideoController(player, configuration: const VideoControllerConfiguration(androidAttachSurfaceAfterVideoParameters: false));
      if (!hadController && mounted) {
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
      }

      // PRUEBA: esperar a que la salida de video (textura) esté creada antes de
      // abrir el stream. Antes, VideoOutputManager.Create terminaba después de
      // player.open(); la superficie se enganchaba tarde y el vo se reiniciaba
      // cuando el decoder ya había arrancado en 0, provocando el salto.
      final controllerForWarmup = _controller;
      if (!kIsWeb && controllerForWarmup != null && controllerForWarmup.id.value == null) {
        debugPrint('[player] waiting for video output id before open...');
        final completer = Completer<void>();
        void onIdChanged() {
          if (controllerForWarmup.id.value != null && !completer.isCompleted) {
            completer.complete();
          }
        }
        controllerForWarmup.id.addListener(onIdChanged);
        try {
          await completer.future.timeout(const Duration(seconds: 3));
        } catch (_) {
          debugPrint('[player] video output id timeout (continuing)');
        } finally {
          controllerForWarmup.id.removeListener(onIdChanged);
        }
        debugPrint('[player] video output id=${controllerForWarmup.id.value}');
      }
    }

    _checkAutoFullscreen();

    // --- FLUJO SEQUENCIAL DE ALTA ESTABILIDAD (SOLO NATIVO) ---
    if (!kIsWeb) {
      final activeUrl = ref.read(activePlayerProvider).url;
      final bool isAlreadyPlayingThisUrl = activeUrl == videoUrl &&
          player.state.playing &&
          player.state.duration > Duration.zero;
      final bool needsResumeSeek = !isAlreadyPlayingThisUrl && _resumePosition > 3000;

      if (!isAlreadyPlayingThisUrl) {
        debugPrint('[player] 2. OPEN NEW SOURCE (play: ${!needsResumeSeek})');
        await player.open(
          Media(
            videoUrl,
            httpHeaders: engineHeaders,
          ), 
          play: !needsResumeSeek
        );
      } else {
        debugPrint('[player] 2. REUSING ALREADY PLAYING SINGLE PLAYER SOURCE: $videoUrl');
        if (mounted) {
          setState(() {
            _isLoading = false;
            _holdingFirstFrame = false;
            _hasResetPosition = true;
          });
        }
      }

      // Senior Surface Fix: Conectar la superficie nativa tras open() para forzar
      // a mpv/mediacodec_embed a recrear la instancia del decodificador MediaCodec
      // para el nuevo stream.
      if (_useNativeMobileSurface) {
        final viewId = _mobileViewId;
        final wid = _mobileWid;
        if (viewId != null &&
            wid != null &&
            _mobileSurfaceW > 0 &&
            _mobileSurfaceH > 0) {
          await _applyMobileSurface(
            viewId,
            wid,
            _mobileSurfaceW,
            _mobileSurfaceH,
          );
        }
      }
      
      debugPrint('[player] 3. WAIT UNTIL PARSED (Polling duration)');
      int timeout = 0;
      while (player.state.duration == Duration.zero && timeout < 60) {
        await Future.delayed(const Duration(milliseconds: 100));
        timeout++;
      }
      
      if (needsResumeSeek) {
        debugPrint('[player] 4. RESUME SEEK to $_resumePosition (Duration: ${player.state.duration})');
        if ((!_tvMpvParityTest || _useNativeMobileSurface) && mounted) {
          _holdingGen = _resumeSeekGen;
          setState(() => _holdingFirstFrame = true);
        }
        // Senior Fix: Seek absoluto forzado después de que el demuxer está listo.
        // Si mpv lo pierde, _resumeSeekWhenReady (tras el play) verifica y reintenta.
        try {
          await player.seek(Duration(milliseconds: _resumePosition));
        } catch (e) {
          debugPrint('[player] Resume seek initial error (ignored, will retry when ready): $e');
        }
        // Senior: Retardo mayor para estabilización de hardware tras fallo de codec
        await Future.delayed(const Duration(milliseconds: 1200));
      } else {
        debugPrint('[player] 4. NEW VIDEO (Start from 0, play: true)');
        // Senior Fix: Un stream recién abierto ya arranca en 0. No hacemos
        // seek(Duration.zero): mientras el vo aún inicializa, ese seek falla
        // ("error running command _command(seek, 0.0000, absolute)") y rompe
        // la reproducción en el cambio de episodio.
        _watchZeroStart(player, _resumeSeekGen);
        // Ocultar video hasta verificar primer frame sano (ver campo).
        if ((!_tvMpvParityTest || _useNativeMobileSurface) && mounted) {
          _holdingGen = _resumeSeekGen;
          setState(() => _holdingFirstFrame = true);
        }
      }
      
      // Nativo: open()/seek ya terminaron. Ahora sí mostrar el countdown de
      // reanudación; el player queda pausado en la posición guardada y
      // "Reanudar" reproduce sin el congelamiento de UI.
      if (_resumeCountdownPending && mounted) {
        debugPrint('[player] 4b. RESUME READY -> countdown');
        _resumeCountdownPending = false;
        _startAutoplayCountdown(isResume: true);
      }

      if (_isAutoplayResume) {
        debugPrint('[player] 5. PAUSE for Resume Countdown');
        await player.pause();
      } else {
        debugPrint('[player] 5. PLAY');
        await player.play();
        // Gate de primer frame para la transición visual (nuevo video o reanudación)
        if ((!_tvMpvParityTest || _useNativeMobileSurface) && !_isAutoplayResume) {
          if (_resumePosition <= 3000) {
            _gateFirstFrame(player, _resumeSeekGen);
          } else {
            _gateResumePlayback(player, _resumeSeekGen, _resumePosition);
          }
        }
        // Senior Autoplay Fix: Garantizar que el stream arranca aunque el motor
        // reporte pausa justo después del open (común en HLS nativo).
        _ensureAutoplay(player);
      }

      if (!_isAutoplayResume && _resumePosition > 3000) {
        // Senior Resume Fix: mpv/media_kit no confirma seek() (retorna sin
        // lanzar excepción). Aunque el demuxer reporte duración y el seek
        // "parezca" aplicado, a veces se pierde y el video arranca desde 0 con
        // el overlay mostrando la posición guardada. Verificamos por posición
        // SIEMPRE en reanudaciones y reintentamos hasta que aterrice.
        unawaited(_resumeSeekWhenReady(
            Duration(milliseconds: _resumePosition), player, _resumeSeekGen));
      }
      
      if (mounted) {
        setState(() {
          // Senior UI Fix: _isLoading se deja en true para el play normal; lo
          // limpia la posición (ms > 1000) cuando el video arranca de verdad.
          // En autoplay-resume (pausado con countdown) sí se limpia para que el
          // countdown de reanudación no quede cubierto por el spinner.
          if (_isAutoplayResume) _isLoading = false;
          _showControls = true;
          _hasResetPosition = true;
          _isStabilizing = false;
        });
        _startHideTimer();
      }
      await _maybeAutoCast();
      return;
    }

    // --- FLUJO ESTÁNDAR (WEB / FALLBACK) ---
    // Senior Autoplay Fix: Pausar el stream anterior ANTES de abrir el nuevo para
    // evitar audio de fondo mientras el HLS nuevo carga (cambios de episodio/fuente).
    player.pause();
    player.open(Media(videoUrl, httpHeaders: engineHeaders)).then((_) {
      if (!mounted) return;
      setState(() => _showControls = true);
      _startHideTimer();
      unawaited(_maybeAutoCast());

      if (_isAutoplayResume) {
        player.pause();
        if (mounted) setState(() => _isLoading = false);
      } else {
        final resumeMs = isSwitching
            ? _resumePosition
            : (skipResume ? _resumePosition : (widget.startPosition ?? _resumePosition));
            
        if (resumeMs > 3000) {
          _isStabilizing = true;
          _hasResetPosition = false;
          
          if (kIsWeb) {
            // Web: HTML5/hls.js ignoran seek() hasta que el media tiene metadata,
            // así que los reintentos a ciegas antes de play() solo añadían ~2.3s
            // de espera muerta. Arrancamos el play de inmediato para que el
            // manifest/segmentos carguen en paralelo y aplicamos el seek en
            // cuanto el elemento <video> esté listo.
            _startStabilizationTimer();
            unawaited(_webResumeSeek(player, resumeMs, _resumeSeekGen));
            player.play();
          } else {
            _startStabilizationTimer();
            player.play();
            setState(() => _isLoading = false);
          }
          _ensureAutoplay(player);
        } else {
          _hasResetPosition = true;
          setState(() => _isLoading = false);
          player.play();
          // Senior Autoplay Fix: En web el elemento <video> puede quedar pausado
          // si play() se emite antes de que esté listo (HLS). Reintentamos.
          _ensureAutoplay(player);
        }
      }
    });
  }

  /// Gate de primer frame (solo videos nuevos): mantiene el video oculto
  /// hasta que la posición es sana (0..elapsed+2.5s) o 6s timeout (revela de
  /// todos modos para no atrapar al usuario en el loader). Así el salto
  /// inicial del demuxer nunca se ve: o arranca en 0 o sigue cargando.
  Future<void> _gateFirstFrame(Player player, int gen) async {
    final t0 = DateTime.now();
    while (mounted && gen == _resumeSeekGen) {
      await Future.delayed(const Duration(milliseconds: 250));
      if (gen != _resumeSeekGen) break;
      final elapsed = DateTime.now().difference(t0).inMilliseconds;
      final pos = player.state.position.inMilliseconds;
      final dur = player.state.duration.inMilliseconds;
      // `pos >= 0` era siempre cierto: el gate se retiraba en el primer poll
      // (250 ms) aunque la Surface aún mostrara el frame anterior. Esperamos a
      // que la posición avance de verdad y damos un margen para presentar el
      // primer frame antes de quitar el overlay.
      if (dur > 0 && pos > 0 && pos <= elapsed + 2500) {
        await Future.delayed(const Duration(milliseconds: 200));
        break;
      }
      if (elapsed > 6000) break;
    }
    if (mounted && _holdingGen == gen) {
      setState(() => _holdingFirstFrame = false);
    }
  }

  /// Gate del "Reanudar": mantiene el overlay nativo hasta que el player
  /// realmente avanza desde la posición de reanudación (o 3s de seguridad).
  /// Evita ver la UI/último frame congelados durante el play/buffering.
  Future<void> _gateResumePlayback(
    Player player,
    int gen,
    int startPos,
  ) async {
    final t0 = DateTime.now();
    while (mounted && gen == _resumeSeekGen) {
      await Future.delayed(const Duration(milliseconds: 150));
      if (gen != _resumeSeekGen) break;
      final elapsed = DateTime.now().difference(t0).inMilliseconds;
      final pos = player.state.position.inMilliseconds;
      final bool advanced = startPos > 0 ? pos > startPos : pos > 1000;
      if (player.state.playing && !player.state.buffering && advanced) {
        await Future.delayed(const Duration(milliseconds: 200));
        break;
      }
      if (elapsed > 3000) break;
    }
    if (mounted && _holdingGen == gen) {
      setState(() => _holdingFirstFrame = false);
    }
  }

  /// Vigía de arranque en cero (solo videos nuevos, 2/2 de la garantía).
  /// Si en los primeros segundos la posición supera lo reproducible
  /// (elapsed + 3s), el demuxer saltó solo → re-seek(0) una vez.
  /// No actúa si el usuario tocó la velocidad o hizo seek manual.
  void _watchZeroStart(Player player, int gen) {
    final t0 = DateTime.now();
    final manualAtStart = _lastManualSeekTime;
    Future<void> check() async {
      if (!mounted || gen != _resumeSeekGen) return;
      if (_playbackSpeed != 1.0) return;
      if (_lastManualSeekTime != manualAtStart) return;
      final elapsed = DateTime.now().difference(t0).inMilliseconds;
      final pos = player.state.position.inMilliseconds;
      final dur = player.state.duration.inMilliseconds;
      if (_tvMpvParityTest) {
        // A/B: solo diagnosticar. No corregimos para ver el comportamiento
        // real de los props de TV sin que el guard oculte el resultado.
        debugPrint('[player][tv-parity] pos=$pos elapsed=$elapsed dur=$dur'
            '${dur > 0 && pos > elapsed + 3000 ? ' SALTO_SIN_CORREGIR' : ''}');
        return;
      }
      if (dur > 0 && pos > elapsed + 3000) {
        debugPrint('[player] Salto inicial detectado (pos $pos vs $elapsed ms): re-seek(0)');
        await player.seek(Duration.zero);
      }
    }

    Future.delayed(const Duration(seconds: 2), check);
    Future.delayed(const Duration(milliseconds: 4500), check);
  }

  /// Red de seguridad: si el player quedó en pausa tras abrir el nuevo
  /// stream (mpv puede reportar pause=true durante la carga del HLS),
  /// reintenta el play hasta que efectivamente esté reproduciendo.
  void _ensureAutoplay(Player player) {    void tryPlay() {
      if (mounted && !player.state.playing && !_isAutoplayResume && !_userHasPaused) {
        player.play();
      }
    }

    // Serie de reintentos que cubren tanto la carga nativa lenta como la
    // creación del elemento <video> en web tras cambiar de episodio.
    Future.delayed(const Duration(milliseconds: 800), tryPlay);
    Future.delayed(const Duration(milliseconds: 2500), tryPlay);
    Future.delayed(const Duration(seconds: 5), tryPlay);
    if (kIsWeb) {
      Future.delayed(const Duration(seconds: 8), tryPlay);
      Future.delayed(const Duration(seconds: 12), tryPlay);
    }
  }

  /// Resume Fix: cuando el seek inicial se emitió con duration==0 (MP4 directo
  /// /progresivo, moov aún sin parsear) el comando falla en silencio y la
  /// reproducción arranca desde 0. Aquí esperamos a que el stream esté listo y
  /// reintentamos el seek absoluto, verificando por posición (no por errores,
  /// que llegan por player.stream y no lanzan excepción).
  Future<void> _resumeSeekWhenReady(Duration target, Player player, int gen) async {
    int waited = 0;
    while (waited < 60 && mounted && gen == _resumeSeekGen) {
      await Future.delayed(const Duration(milliseconds: 100));
      waited++;
      final d = player.state.duration;
      final p = player.state.position.inMilliseconds;
      if (d > Duration.zero) break;
      if (p > 150) break;
    }
    if (!mounted || gen != _resumeSeekGen) return;

    final tMs = target.inMilliseconds;
    for (int attempt = 0; attempt < 3 && mounted && gen == _resumeSeekGen; attempt++) {
      final before = player.state.position.inMilliseconds;
      if (before >= tMs - 2000 && before <= tMs + 4000) {
        debugPrint('[player] Resume confirmado en $before (objetivo $tMs)');
        return;
      }
      if (gen != _resumeSeekGen) return;
      debugPrint('[player] Resume retry seek a $tMs (attempt ${attempt + 1}, pos $before)');
      try {
        await player.seek(target);
      } catch (e) {
        debugPrint('[player] Resume retry seek error: $e');
      }
      // Senior: 900ms de settle; el seek en MP4 progresivo dispara una petición
      // de rango al CDN que tarda en responder por el primer byte.
      await Future.delayed(const Duration(milliseconds: 900));
      final after = player.state.position.inMilliseconds;
      if (after >= tMs - 2000 && after <= tMs + 4000) {
        debugPrint('[player] Resume retry OK -> $after');
        return;
      }
    }
  }

  /// Web Resume Fix: hls.js/HTML5 descartan seek() mientras la metadata no está
  /// lista. En lugar de reintentar a ciegas antes del play (que mantenía el
  /// stream sin cargar ~2.3s), esperamos a que el media arranque (posición > 0
  /// o duración conocida) y ahí sí aplicamos el seek absoluto verificando por
  /// posición. El spinner se oculta al confirmar el salto.
  Future<void> _webResumeSeek(Player player, int targetMs, int gen) async {
    int waited = 0;
    while (waited < 80 && mounted && gen == _resumeSeekGen) {
      await Future.delayed(const Duration(milliseconds: 100));
      waited++;
      if (player.state.position.inMilliseconds > 0) break;
      if (player.state.duration > Duration.zero) break;
    }
    if (!mounted || gen != _resumeSeekGen) return;

    for (int attempt = 0; attempt < 3 && mounted && gen == _resumeSeekGen; attempt++) {
      final before = player.state.position.inMilliseconds;
      if (before >= targetMs - 1500) break;
      debugPrint('[player] Web resume seek $targetMs (attempt ${attempt + 1}, pos $before)');
      if (gen != _resumeSeekGen) return;
      await player.seek(Duration(milliseconds: targetMs));
      await Future.delayed(const Duration(milliseconds: 400));
      final after = player.state.position.inMilliseconds;
      if (after >= targetMs - 1500 && after <= targetMs + 5000) break;
    }

    if (mounted) {
      setState(() {
        _isLoading = false;
        _isStabilizing = false;
      });
    }
  }

  void _initYoutubePlayer(String videoId) {
    if (_player != null) {
      _enginePause();
    }
    _ytController?.close();
    _ytController = null;

    final embedUrl = 'https://www.youtube.com/embed/$videoId?autoplay=1&playsinline=1&controls=1&rel=0&modestbranding=1&enablejsapi=1';

    _webViewController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setUserAgent('Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36')
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final requestUrl = request.url;
            if (requestUrl.contains('youtube.com') || requestUrl.contains('googlevideo.com') || requestUrl.startsWith('about:') || requestUrl.startsWith('data:')) {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
        ),
      )
      ..loadRequest(
        Uri.parse(embedUrl),
        headers: const {
          'Referer': 'https://www.youtube.com/',
        },
      );

    if (mounted) {
      setState(() {
        _isLoading = false;
        _hasInitialized = true;
        _playbackError = null;
      });
      _checkAutoFullscreen();
    }
  }

  void _checkAutoFullscreen() {
    if (kIsWeb) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ResponsiveUtils.isTactic(context)) {
          if (!_isFullscreen) {
            // Forzamos que la UI detecte modo táctil/móvil antes de entrar
            setState(() => _isMobileDevice = true);
            _toggleFullscreen();
          }
        }
      });
    }
  }

  String? _extractYoutubeId(String url) {
    try {
      if (url.contains('v=')) return url.split('v=').last.split('&').first;
      if (url.contains('youtu.be/')) return url.split('/').last.split('?').first;
      if (url.contains('embed/')) return url.split('embed/').last.split('?').first;
      final uri = Uri.parse(url);
      if (uri.pathSegments.isNotEmpty && (uri.host.contains('youtube.com') || uri.host.contains('youtu.be'))) {
        return uri.pathSegments.last;
      }
    } catch (_) {}
    return null;
  }

  void _initEmbedPlayer(String url, [Map<String, String> headers = const {}]) {
    // En Android el backend devuelve URLs con localhost:3000 (el servidor corre
    // en el PC); hay que apuntar a la IP real de la LAN.
    url = ApiEndpoints.fixUrl(url);
    
    // Senior Stability Fix: Parar el motor nativo inmediatamente al pasar a modo Externo/Embed
    // Esto asegura que el audio anterior se detenga al cambiar de fuente
    _engineStop();
    
    final isWebOrDesktop = kIsWeb || (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

    if (isWebOrDesktop) {
      setState(() => _webViewController = null);
      _launchExternal(url);
      return;
    }

    final allowedHost = Uri.parse(url).host;
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(onNavigationRequest: (request) {
            final requestUrl = request.url;
            if (requestUrl.startsWith('about:') || requestUrl.startsWith('data:')) return NavigationDecision.navigate;
            try {
              final host = Uri.parse(requestUrl).host.toLowerCase();
              final allowed = allowedHost.toLowerCase();
              if (host == allowed || host.endsWith('.$allowed') || allowed.endsWith('.$host')) return NavigationDecision.navigate;
            } catch (_) {}
            return NavigationDecision.prevent;
      }))
      ..loadRequest(Uri.parse(url), headers: headers);

    if (!mounted) return;
    setState(() => _webViewController = controller);
  }



  Future<void> _launchExternal(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  bool _isCurrentTrackEmbed(List<VideoTrackOption> tracks) {
    if (tracks.isEmpty) return false;
    final idx = _selectedTrackIndex < tracks.length ? _selectedTrackIndex : 0;
    return tracks[idx].isEmbed;
  }

  @override
  void dispose() {
    // Primero la bandera: a partir de aquí el ref está muerto y cualquier
    // ref.read lanza StateError (rompía el frame al entrar a PiP nativo).
    _isDisposed = true;
    _uiStateSub?.close();
    // Senior Fix: Cancelar TODOS los timers para evitar fugas de memoria y llamadas a setState
    _loadWatchdogTimer?.cancel();
    _hideTimer?.cancel();
    _autoplayTimer?.cancel();
    _stabilizationTimer?.cancel();
    _indicatorTimer?.cancel();
    _historySaveTimer?.cancel();
    _aurisHistorySyncTimer?.cancel();
    _bufferingDebounceTimer?.cancel();
    _volumeExitTimer?.cancel();
    _centerIndicatorTimer?.cancel();
    _skipVisualTimer?.cancel();
    _volumeSubscription?.cancel();
    _volumeControlChannel.setMethodCallHandler(null);
    
    if (_isMobileDevice && _isExiting) {
      VolumeController().showSystemUI = true;
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': false});
      ScreenBrightnessController.resetBrightness();
    }
    _mobileWidthSub?.cancel();
    _mobileHeightSub?.cancel();
    _nativeSurfaceReadyTimer?.cancel();
    _posSubscription?.cancel();
    _bufferingSubscription?.cancel();
    _completedSubscription?.cancel();
    _errorSubscription?.cancel();
    _logSubscription?.cancel();
    _playingSubscription?.cancel();
    _tracksSubscription?.cancel();
    _ytController?.close();
    try {
      _webViewController?.loadRequest(Uri.parse('about:blank'));
    } catch (_) {}
    _webViewController = null;

    final ms = _enginePosition.inMilliseconds;
    final duration = _engineDuration.inMilliseconds;
    
    // Senior Shield: Solo guardamos si el reproductor realmente logró sincronizar la posición
    // de reanudación. Si cerramos antes de que MPV enganche, evitamos sobreescribir con 0ms.
    // Guardado final SIN ref (ver _finalSaveOnDispose): _updateHistory usaría
    // ref.read y lanzaría StateError en finalizeTree.
    if (_hasResetPosition && ms > 3000 && duration > 0) {
      _finalSaveOnDispose(ms, duration);
    }
    
    PlaybackTelemetry.instance.endSession();
    _historyNotifier?.flush();

    WidgetsBinding.instance.removeObserver(this);

    if (_useNativeMobileSurface) {
      // Soltar el wid antes de que el PlatformView libere la Surface. Si PiP
      // ya enganchó otra superficie, el binder ignora este wid viejo.
      unawaited(NativeVideoSurfaceBinder.detach(
        _player,
        viewId: _mobileViewId,
        wid: _mobileWid,
      ));
    }

    if (_player != null || _exoPlayer != null) {
      audioHandler.detach();
      // Senior Fix: Ya no matamos al player aquí, lo gestiona el Global Provider
      _player = null;
    }

    // Motor cedido por el watch (o por un PiP anterior): se devuelve en vez de
    // liberarlo, así volver atrás retoma la reproducción sin reabrir el stream
    // ni mostrar spinner.
    final mobile_exo.AurisExoPlayer? exo = _exoPlayer;
    final Duration exoPosition = _enginePosition;
    _exoPlayer = null;
    if (exo != null) {
      // Entrar a PiP desmonta esta pantalla (el builder de la app pasa a
      // PipVideoContainer) pero el motor tiene que seguir sonando y pintando.
      // Se deja en la cesión para que la ventana PiP monte su superficie y el
      // remonte al salir lo vuelva a adoptar; sin esto el audio seguía y el
      // vídeo nunca aparecía (se veía el póster del episodio).
      final bool inPip = PipService.isPipMode.value;
      // Solo se devuelve si el motor sigue en el mismo stream que se cedió; si
      // aquí se cambió de episodio, ese motor ya no le sirve a nadie.
      final bool sameHandedStream = _adoptedExoEngine &&
          _adoptedStreamUrl.isNotEmpty &&
          _currentStreamUrl == _adoptedStreamUrl;
      final bool ownedBySession =
          _adoptedExoEngine ? _exoEngineOwnedBySession : true;
      if (inPip || (sameHandedStream && !ownedBySession)) {
        PlaybackHandoff.transfer(
          streamUrl: _currentStreamUrl,
          headers: _currentStreamHeaders,
          position: exoPosition,
          engine: exo,
          disposeWhenReleased: ownedBySession,
        );
      } else {
        exo.dispose();
        // Sin devolución, el watch vuelve a ser dueño de su motor.
        PlaybackHandoff.adoptedByFullscreen = false;
      }
    }

    if (kIsWeb) {
      setAppFullscreen(false);
    } else if (_isMobileDevice) {
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': false});
    }
    
    // El PiP lo gobierna SOLO el overlay (hay contenido o no): el dispose NO
    // lo toca. Antes lo desactivaba aquí y el mini quedaba con allowed=false
    // hasta (y si) el listener lo reactivaba → Home no entraba a PiP.
    PipService.setPlayerActive(false);
    _showNextNotifier.dispose();
    _hoverInfoNotifier.dispose();
    super.dispose();
  }

  void _handleBackNavigation() {
    if (_activeOverlay != PlayerOverlay.none) {
      setState(() => _activeOverlay = PlayerOverlay.none);
      _startHideTimer();
      return;
    }

    if (_isFullscreen && !ResponsiveUtils.isTactic(context)) {
      _toggleFullscreen();
      return;
    }

    if (_isAutoplayResume) {
      _autoplayTimer?.cancel();
      setState(() {
        _autoplayCountdown = -1;
        _isAutoplayResume = false;
      });
      _startHideTimer();
      return;
    }

    _exitPlayer();
  }

  void _minimizePlayer() {
    if (!mounted || _isExiting) return;

    // El notifier sobrevive a la ruta (el ref del widget muere con el pop):
    // se captura para programar el mini tras la rotación.
    final sessionNotifier = ref.read(activePlayerProvider.notifier);
    final String? exitUrl = sessionNotifier.state.url;
    final String? exitEpisode = sessionNotifier.state.episode;
    final String? exitItemId = sessionNotifier.state.currentItem?.id;

    if (_allTracks.isNotEmpty) {
      sessionNotifier.updateSession(
        tracks: _allTracks,
        selectedIndex: _selectedTrackIndex,
      );
    }
    if (_groupedSources.isNotEmpty) {
      sessionNotifier.updateSession(
        sources: _groupedSources.values.expand((e) => e).toList(),
      );
    }

    // Transición rápida y fluida a mini (horizontal -> vertical):
    // 1. Flush de historial (rápido, seguridad de datos).
    // 2. Restauración del sistema YA (sin await): la rotación la anima el SO
    //    en paralelo al pop de la ruta, en vez de en serie.
    // 3. Pop inmediato (la ruta se desliza mientras rota; el video sigue
    //    visible hasta el pop, sin flash negro).
    // 4. El mini aparece cuando la rotación ya asentó (~350ms): así monta
    //    directo en coords portrait y se evita el deslizamiento cruzado
    //    del re-snap (landscape -> portrait). En portrait no se difiere.
    try {
      final ms = _enginePosition.inMilliseconds;
      final duration = _engineDuration.inMilliseconds;
      if (_hasResetPosition && ms > 3000 && duration > 0) {
        _historyNotifier?.flush();
      }
    } catch (e) {
      debugPrint('[player] Error during safety flush: $e');
    }

    final bool isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    setState(() => _isExiting = true);
    if (_isMobileDevice) {
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': false});
      if (Platform.isAndroid) {
        try {
          _orientationChannel.invokeMethod('resetOrientation');
        } catch (_) {}
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      // Fuera del player se sigue al sensor (móvil vertical -> portrait,
      // tablet horizontal -> landscape): el retorno de PiP restaura esta
      // forma (ver PipService.noteWindowMetrics). No forzar portraitUp.
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      VolumeController().showSystemUI = true;
      ScreenBrightnessController.resetBrightness();
    }

    if (mounted) {
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/');
      }
    }

    void syncMiniState() {
      // Sin chequeo de mounted: la ruta ya hizo pop; el notifier global sigue
      // vivo. Si el usuario reabrió otro contenido, no degradar a mini.
      try {
        final s = sessionNotifier.state;
        final bool sameItem = exitItemId != null && s.currentItem?.id == exitItemId;
        debugPrint('[player] minimize sync ui=${s.uiState} sameItem=$sameItem '
            'urlMatch=${s.url == exitUrl} epMatch=${s.episode == exitEpisode}');
        if (s.uiState == PlayerUIState.full && sameItem) {
          sessionNotifier.setUiState(PlayerUIState.mini);
        }
      } catch (_) {}
    }
    Future.delayed(Duration(milliseconds: isLandscape ? 350 : 0), syncMiniState);
    // El estado del provider puede tardar en asentarse tras el pop. Un segundo
    // intento evita que el mini quede en `full` (audio sin tarjeta visible).
    Future.delayed(const Duration(milliseconds: 900), syncMiniState);
  }

  void _exitPlayer({bool minimizing = false}) async {
    if (!mounted || _isExiting) return;

    // Guardar historial de progreso
    try {
      final ms = _enginePosition.inMilliseconds;
      final duration = _engineDuration.inMilliseconds;
      if (_hasResetPosition && ms > 3000 && duration > 0) {
        _historyNotifier?.flush();
      }
    } catch (e) {
      debugPrint('[player] Error durante guardado de historial: $e');
    }

    setState(() => _isExiting = true);

    // Restaurar orientación a Portrait y barras del sistema
    if (_isMobileDevice) {
      _volumeControlChannel.invokeMethod('setIntercept', {'enabled': false});
      if (Platform.isAndroid) {
        try {
          _orientationChannel.invokeMethod('resetOrientation');
        } catch (_) {}
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      VolumeController().showSystemUI = true;
      ScreenBrightnessController.resetBrightness();
    }

    // Regresar limpiamente a WatchScreen conservando el reproductor único activo y reproduciéndose
    if (mounted) {
      if (context.canPop()) {
        context.pop();
      } else {
        context.go('/');
      }
    }
  }

  String _formatDuration(Duration d) {
    final hours = d.inHours;
    final minutes = d.inMinutes % 60;
    final seconds = d.inSeconds % 60;

    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, "0")}:${seconds.toString().padLeft(2, "0")}';
    }
    return '$minutes:${seconds.toString().padLeft(2, "0")}';
  }

  @override
  Widget build(BuildContext context) {
    // Senior Fix: Sincronización forzada de UI antes de cada build para evitar
    // layouts de escritorio en pantallas móviles durante transiciones.
    _isMobileDevice = ResponsiveUtils.isTactic(context);
    final settings = ref.watch(settingsProvider);

    // Senior Shield: Interceptamos la navegación de retroceso (Mouse 4, Botón Atrás, Gestos)
    return PopScope(
      canPop: _isExiting,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;

        if (_ignoreNextPop) {
          _ignoreNextPop = false;
          return;
        }

        final now = DateTime.now();
        if (_lastPopEventTime != null && now.difference(_lastPopEventTime!) < const Duration(milliseconds: 500)) {
          return;
        }
        _lastPopEventTime = now;

        _handleBackNavigation();
      },
      child: _buildMainContent(context, settings),
    );
  }

  Widget _buildMainContent(BuildContext context, UserSettings settings) {
    final remoteState = ref.watch(remoteControlProvider);
    final castState = ref.watch(chromecastProvider);
    final bool isCasting = (castState.phase == CastPhase.casting && castState.device != null);
    final bool isAurisRemote = (_aurisCastTargetId != null);

    if (isCasting || isAurisRemote) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _enforcePortraitOrientation();
      });

      if (isAurisRemote) {
        RemoteDevice? aurisTarget;
        for (final d in remoteState.availableDevices) {
          if (d.id == _aurisCastTargetId) aurisTarget = d;
        }
        if (aurisTarget != null) return _buildRemoteModeView(aurisTarget);
      }

      if (isCasting) {
        return ChromecastModeView(
          title: _displayTitle,
          episodeLabel: _episodeLabel(),
          posterUrl: widget.posterUrl,
          bannerUrl: widget.bannerUrl,
          logoUrl: widget.logoUrl,
        );
      }
    }
    
    final activeState = ref.watch(activePlayerProvider);
    final bool isFull = activeState.uiState == PlayerUIState.full;

    // Senior Restoration: Si ya estamos inicializados (viniendo de MiniPlayer),
    // devolvemos la vista directamente sin disparar nuevas extracciones.
    if (_hasInitialized && _engineAlive) {
      return Material(
        color: Colors.black, 
        child: isFull 
            ? _playerView(tracks: _allTracks, settings: settings)
            : const SizedBox.shrink(), // Soltamos la GlobalKey para que el MiniPlayer la tome
      );
    }

    // Senior Fix: Al salir del player (_isExiting=true), el setState dispara un
    // rebuild. Sin este guard, el rebuild llega al ref.watch(extractStreamProvider)
    // y relanza la petición SSE innecesariamente al cerrar.
    if (_isExiting) return const Material(color: Colors.black);

    // Senior Direct Flow: Fuentes que ya entregan el stream directo o proxied
    final bool isDirectSource = _currentSource == 'Themes' || _currentSource == 'YouTube';

    if (_isTrailer || isDirectSource || (widget.source.isEmpty && widget.sourceUrl.isNotEmpty)) {
      if (!_hasInitialized) {
        _hasInitialized = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _initPlayer(widget.sourceUrl, widget.initialHeaders ?? const {});
        });
      }
      return Material(color: Colors.black, child: _playerView(settings: settings));
    }

    final extractAsync = ref.watch(extractStreamProvider(ExtractParams(
      url: _currentSourceUrl, 
      source: _currentSource,
      category: widget.category,
    )));

    // Senior Fix: Usar ref.listen para capturar CADA evento SSE del StreamProvider
    // y actualizar _allTracks vía setState. Esto garantiza que el panel de idioma
    // se refresque en tiempo real sin depender de extractAsync.isLoading (que siempre
    // es false en StreamProvider después del primer yield).
    ref.listen(extractStreamProvider(ExtractParams(
      url: _currentSourceUrl,
      source: _currentSource,
      category: widget.category,
    )), (prev, next) {
      if (!mounted) return;
      next.whenData((result) {
        final playableTracks = result.tracks.where((t) => !t.isDownload).toList();
        final prevCount = prev?.value?.tracks.where((t) => !t.isDownload).length ?? 0;
        debugPrint('[SSE-Listen] prev=$prevCount next=${playableTracks.length} total=${result.tracks.length} url=${result.url.substring(0, result.url.length.clamp(0, 60))}...');
        // ¿Llegaron más tracks que antes? → actualizar lista visible
        if (playableTracks.length > prevCount) {
          debugPrint('[SSE-Listen] ✅ Actualizando _allTracks: $prevCount → ${playableTracks.length}');
          setState(() {
            _allTracks = playableTracks;
            _extractTracks = playableTracks.where((t) => !t.isEmbed).toList();
            _isTrackStreaming = true;
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ref.read(activePlayerProvider.notifier).updateSession(tracks: playableTracks);
          });
        } else if (_isTrackStreaming && playableTracks.length == prevCount && prevCount > 0) {
          // Sin cambio nuevo → el stream SSE cerró (evento done recibido)
          setState(() => _isTrackStreaming = false);
        }
      });
    });

    // Senior Session Sync: Sincronizar lista de episodios con el provider global
    final episodesAsync = (widget.isLive || widget.source == 'YouTube' || widget.sourceUrl.contains('youtube.com') || widget.sourceUrl.contains('youtu.be'))
        ? AsyncValue<EpisodesResponse?>.data(EpisodesResponse(episodes: const [], source: widget.source, url: widget.sourceUrl, slug: '', total: 0))
        : ref.watch(episodesProvider(EpisodesParams(
      url: _seriesListUrl,
      source: widget.source,
      title: widget.title,
      season: widget.season,
    )));

    episodesAsync.whenData((EpisodesResponse? data) {
      if (data != null && data.episodes.isNotEmpty) {
        final enriched = _enrichedEpisodes(data.episodes);
        Future.microtask(() {
          if (mounted) {
             ref.read(activePlayerProvider.notifier).updateSession(episodes: enriched);
          }
        });
      }
    });

    return Material(
      color: Colors.black,
      child: isFull 
          ? extractAsync.when(
        data: (result) {
          final tracks = result.tracks;
          final playableTracks = tracks.where((t) => !t.isDownload).toList();
          if (!_hasInitialized) {
            _hasInitialized = true;
            _selectedTrackIndex = _indexForLanguage(playableTracks);
            _allTracks = playableTracks;
            _extractTracks = playableTracks.where((t) => !t.isEmbed).toList();
            _isTrackStreaming = true; // SSE acaba de entregar el primer batch
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              final safeIdx = _selectedTrackIndex < playableTracks.length ? _selectedTrackIndex : 0;
              if (playableTracks.isNotEmpty) {
                final initialTrack = playableTracks[safeIdx];
                _applyTrackQualityOptions(initialTrack);
                if (initialTrack.isEmbed) _initEmbedPlayer(initialTrack.url, initialTrack.headers);
                else _initPlayer(initialTrack.url, initialTrack.headers);
              } else if (result.url.isNotEmpty) _initPlayer(result.url, result.headers);
              if (mounted) {
                // Senior Session Sync: Persistir tracks en el provider global
                ref.read(activePlayerProvider.notifier).updateSession(
                  tracks: playableTracks,
                  selectedIndex: _selectedTrackIndex,
                );
              }
            });
          }
          return _playerView(tracks: tracks, settings: settings);
        },
        loading: () => Stack(children: [
            const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [CircularProgressIndicator(color: AurisPalette.brand), SizedBox(height: 16), Text('Conectando con la fuente...', style: TextStyle(color: Colors.white54))])),
            Positioned(top: 16, left: 16, child: SafeArea(child: IconButton(icon: AurisIcon(AurisIcons.chevronLeft, color: Colors.white, size: 28), onPressed: _exitPlayer))),
          ]),
        error: (err, _) => Stack(children: [
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min, 
                  children: [
                    AurisIcon(AurisIcons.alertCircle, color: const Color(0xFFFF5252), size: 64), 
                    const SizedBox(height: 20), 
                    const Text('Enlace Caducado o Error de Servidor', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)), 
                    const SizedBox(height: 12),
                    Text(
                      'El enlace guardado en tu historial ya no es válido. Esto es común en fuentes como Zilla o JKAnime.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white.withOpacity(0.6), fontSize: 14),
                    ),
                    const SizedBox(height: 32),
                    Row(
                      mainAxisSize: MainAxisSize.min, 
                      children: [
                        OutlinedButton.icon(
                          onPressed: _exitPlayer, 
                          icon: AurisIcon(AurisIcons.chevronLeft, color: AurisPalette.brand, size: 24),
                          label: const Text('Volver'),
                        ),
                        const SizedBox(width: 16),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(backgroundColor: AurisPalette.brand), 
                          onPressed: () {
                             Navigator.of(context).pop();
                          }, 
                          icon: AurisIcon(AurisIcons.search, color: Colors.white, size: 24),
                          label: const Text('Buscar Fuente Fresca'),
                        ),
                      ],
                    )
                  ]
                ),
              ),
            ),
            Positioned(top: 16, left: 16, child: SafeArea(child: IconButton(          icon: AurisIcon(AurisIcons.arrowLeft, color: Colors.white, size: 28), onPressed: _exitPlayer))),
          ]),
      ) : const SizedBox.shrink(),
    );
  }

  void _stopRemoteSession(RemoteDevice target) {
    final int resumeMs = target.positionMs;
    _enforceLandscapeOrientation();

    // 1. Detener al receptor remotamente
    _sendRemoteAction(target, RemoteAction.stop);

    // 2. Limpiar el vínculo remoto
    ref.read(remoteControlProvider.notifier).setActiveTarget(null);

    // 3. Si era Cast propio desde player local
    if (_aurisCastTargetId != null) {
      _endAurisCastSession();
      return;
    }

    // 4. Si el reproductor local sigue cargado en memoria, reanudar
    if (_engineAlive) {
      setState(() => _userHasPaused = false);
      if (resumeMs > 3000) {
        _engineSeek(Duration(milliseconds: resumeMs)).then((_) {
          if (mounted && !_isDisposed) _enginePlay();
        });
      } else {
        _enginePlay();
      }
    } else {
      // Si no hay reproductor local cargado, re-inicializar
      setState(() {
        _resumePosition = resumeMs;
        _hasInitialized = false;
        _isLoading = true;
      });
    }

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        backgroundColor: AurisPalette.brand,
        content: Text('Transmisión terminada. Recuperando reproducción local...',
            style: TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _buildRemoteModeView(RemoteDevice target) {
    final String? bgUrl = (widget.bannerUrl != null && widget.bannerUrl!.isNotEmpty)
        ? widget.bannerUrl
        : widget.posterUrl;

    return Scaffold(
      backgroundColor: const Color(0xFF000000),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final double h = constraints.maxHeight;
          final bool isLandscape = h < 550;

          return Stack(
            children: [
              if (bgUrl != null && bgUrl.isNotEmpty) ...[
                Positioned.fill(
                  child: CachedNetworkImage(
                    imageUrl: ApiEndpoints.proxyImage(bgUrl),
                    fit: BoxFit.cover,
                    errorWidget: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
                Positioned.fill(
                  child: Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0xD90A0A0E),
                          Color(0xF20A0A0E),
                          Color(0xFF000000),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              
              SafeArea(
                child: Column(
                  children: [
                    // Header (Compacto)
                    _buildRemoteHeader(target),
                    
                    Expanded(
                      child: SingleChildScrollView(
                        padding: EdgeInsets.symmetric(
                          horizontal: isLandscape ? 32 : 24,
                          vertical: isLandscape ? 8 : 12,
                        ),
                        child: Column(
                          children: [
                            if (isLandscape)
                              _buildLandscapeRemoteLayout(target)
                            else
                              _buildPortraitRemoteLayout(target),
                          ],
                        ),
                      ),
                    ),
                    
                    // Footer (Botón Desconectar siempre visible)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton.icon(
                            onPressed: () => _stopRemoteSession(target),
                            icon: AurisIcon(AurisIcons.cast, color: Colors.redAccent, size: 18),
                            label: const Text('DETENER TRANSMISIÓN', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 1.2)),
                            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
                          ),
                          const SizedBox(height: 2),
                          TextButton.icon(
                            onPressed: () {
                              final String targetId = target.id;
                              _sendRemoteAction(target, RemoteAction.stop);
                              ref.read(remoteControlProvider.notifier).setActiveTarget(null);
                              if (targetId.startsWith('local:') || target.transport == 'local') {
                                ref.read(localCastProvider.notifier).forgetDevice(targetId);
                              }
                              if (_aurisCastTargetId != null) {
                                _endAurisCastSession();
                              } else {
                                _enforceLandscapeOrientation();
                              }

                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  backgroundColor: AurisPalette.brand,
                                  content: Text('Desvinculado de ${target.name}', style: const TextStyle(fontWeight: FontWeight.bold)),
                                ),
                              );
                            },
                            icon: const Icon(Icons.link_off_rounded, color: Colors.white54, size: 16),
                            label: Text(
                              'Desvincular ${target.name}',
                              style: const TextStyle(
                                color: Colors.white54,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white54,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildRemoteHeader(RemoteDevice target) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          IconButton(
            icon: AurisIcon(AurisIcons.chevronLeft, color: Colors.white, size: 28),
            onPressed: _exitPlayer,
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: AurisPalette.brand.withOpacity(0.1),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: AurisPalette.brand.withOpacity(0.3)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AurisIcon(AurisIcons.cast, color: AurisPalette.brand, size: 18),
                const SizedBox(width: 10),
                Text(
                  target.name.toUpperCase(),
                  style: const TextStyle(
                    color: AurisPalette.brand, 
                    fontWeight: FontWeight.w900,
                    fontSize: 13,
                    letterSpacing: 1.1
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          _buildCastIcon(28),
        ],
      ),
    );
  }

  Widget _buildPortraitRemoteLayout(RemoteDevice target) {
    final poster = (widget.posterUrl != null && widget.posterUrl!.isNotEmpty)
        ? widget.posterUrl
        : widget.bannerUrl;
    final posterImage = (poster != null && poster.isNotEmpty)
        ? ApiEndpoints.proxyImage(poster)
        : null;

    return Column(
      children: [
        const SizedBox(height: 8),
        if (posterImage != null) ...[
          Container(
            height: 200,
            width: 135,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.6),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
                BoxShadow(
                  color: AurisPalette.brand.withOpacity(0.2),
                  blurRadius: 25,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: CachedNetworkImage(
                imageUrl: posterImage,
                fit: BoxFit.cover,
                errorWidget: (_, __, ___) => Container(
                  color: Colors.white10,
                  child: const Center(
                    child: Icon(Icons.movie_rounded, color: Colors.white38, size: 48),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
        ] else ...[
          const SizedBox(height: 16),
        ],
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            _displayTitle,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 22,
              fontWeight: FontWeight.w900,
              height: 1.2,
            ),
          ),
        ),
        if (_activeEpisode != null && !_isMovie) ...[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              _episodeLabel(),
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white.withOpacity(0.65),
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        const SizedBox(height: 24),
        _buildRemoteControls(target),
      ],
    );
  }

  Widget _buildLandscapeRemoteLayout(RemoteDevice target) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _displayTitle,
          style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w900),
        ),
        if (_activeEpisode != null && !_isMovie)
          Text(
            _episodeLabel(),
            style: TextStyle(color: Colors.white.withOpacity(0.6), fontSize: 16, fontWeight: FontWeight.bold),
          ),
        const SizedBox(height: 32),
        _buildRemoteControls(target),
      ],
    );
  }

  Widget _buildRemoteControls(RemoteDevice target) {
    return Column(
      children: [
        _buildRemoteTimeline(target),
        const SizedBox(height: 24),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (!_isTrailer) ...[
              IconButton(
                iconSize: 32,
                icon: AurisIcon(AurisIcons.skipPrev, color: Colors.white70, size: 32),
                onPressed: () => _handleRemoteNavigation(false, target),
              ),
              const SizedBox(width: 12),
            ],
            IconButton(
              iconSize: 28,
              icon: AurisIcon(AurisIcons.backward10, color: Colors.white, size: 28),
              onPressed: () => _sendRemoteSeek(target, -10000),
            ),
            const SizedBox(width: 24),
            Container(
              width: 72,
              height: 72,
              decoration: const BoxDecoration(
                color: Colors.white, 
                shape: BoxShape.circle,
              ),
              child: IconButton(
                iconSize: 40,
                icon: AurisIcon(
                  target.isPlaying ? AurisIcons.pause : AurisIcons.play,
                  color: Colors.black,
                  size: 40,
                ),
                onPressed: () => _sendRemoteAction(target, target.isPlaying ? RemoteAction.pause : RemoteAction.play),
              ),
            ),
            const SizedBox(width: 24),
            IconButton(
              iconSize: 28,
              icon: AurisIcon(AurisIcons.forward10, color: Colors.white, size: 28),
              onPressed: () => _sendRemoteSeek(target, 10000),
            ),
            if (!_isTrailer) ...[
              const SizedBox(width: 12),
              IconButton(
                iconSize: 32,
                icon: AurisIcon(AurisIcons.skipNext, color: Colors.white70, size: 32),
                onPressed: () => _handleRemoteNavigation(true, target),
              ),
            ],
          ],
        ),
        if (!_isMobileDevice) ...[
          const SizedBox(height: 28),
          Row(
            children: [
              AurisIcon(AurisIcons.volumeDown, color: Colors.white54, size: 20),
              Expanded(
                child: Slider(
                  value: target.volume.clamp(0.0, 1.0),
                  activeColor: AurisPalette.brand,
                  inactiveColor: Colors.white10,
                  onChanged: (v) => _sendRemoteAction(target, RemoteAction.setVolume, {'volume': v}),
                ),
              ),
              AurisIcon(AurisIcons.volumeUp, color: Colors.white54, size: 20),
            ],
          ),
        ],
        
        const SizedBox(height: 28),
        
        // Acciones Especiales (Mando D-PAD, OP/ED, Idioma, Episodios)
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 12,
          children: [
            _RemoteMandoActionButton(
              icon: Icons.gamepad_rounded,
              label: 'MANDO D-PAD',
              onTap: () => showDpadRemoteSheet(context, target),
            ),
            if (!_isOpEd)
              _RemoteMandoActionButton(
                icon: AurisIcons.fastForward,
                label: 'SALTAR OP/ED',
                onTap: () => _sendRemoteAction(target, RemoteAction.skipOpEd),
              ),
            if (!_isOpEd && target.availableTracks.length > 1)
              _RemoteMandoActionButton(
                icon: AurisIcons.subtitles,
                label: 'IDIOMA',
                onTap: () => _showRemoteLanguageSelector(target),
              ),
            if (!_isOpEd && !_isMovie)
              _RemoteMandoActionButton(
                icon: AurisIcons.videoLib,
                label: 'EPISODIOS',
                onTap: () => _showRemoteEpisodesSelector(target),
              ),
          ],
        ),
      ],
    );
  }

  void _showRemoteLanguageSelector(RemoteDevice target) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF0F0F12),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(20),
              child: Text('CAMBIAR IDIOMA (REMOTO)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, letterSpacing: 1.2)),
            ),
            const Divider(color: Colors.white10, height: 1),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: target.availableTracks.length,
                itemBuilder: (context, index) {
                  final track = target.availableTracks[index];
                  final bool isCurrent = index == target.selectedTrackIndex;
                  final label = track['label'] as String? ?? 'Desconocido';
                  final q = (track['quality'] as String? ?? '').toUpperCase();
                  final isLatino = trackQualityType(q) != 'SUB';
                  
                  return ListTile(
                    onTap: () {
                      _sendRemoteAction(target, RemoteAction.switchTrack, {'index': index});
                      Navigator.pop(context);
                    },
                    leading: Container(
                      width: 36, height: 36,
                      decoration: BoxDecoration(
                        color: trackQualityType(q) == 'SUB'
                            ? Colors.blueAccent
                            : (trackQualityType(q) == 'CAST'
                                ? Colors.orangeAccent
                                : Colors.greenAccent),
                        shape: BoxShape.circle,
                      ),
                    ),
                    title: Text(label, style: TextStyle(color: isCurrent ? Colors.white : Colors.white70, fontWeight: isCurrent ? FontWeight.w900 : FontWeight.normal)),
                    trailing: isCurrent ? AurisIcon(AurisIcons.checkCircleFilled, color: AurisPalette.brand) : null,
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showRemoteEpisodesSelector(RemoteDevice target) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF0F0F12),
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (context) {
        final episodesAsync = ref.watch(episodesProvider(EpisodesParams(
          url: _seriesListUrl,
          source: _currentSource,
          title: widget.title ?? '',
          season: widget.season ?? 1,
        )));

        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.4,
          maxChildSize: 0.9,
          expand: false,
          builder: (context, scrollController) {
            return Column(
              children: [
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Text('EXPLORADOR DE EPISODIOS (REMOTO)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, letterSpacing: 1.2)),
                ),
                const Divider(color: Colors.white10, height: 1),
                Expanded(
                  child: episodesAsync.when(
                    data: (data) {
                      if (data == null || data.episodes.isEmpty) {
                        return const Center(child: Text('No hay episodios disponibles', style: TextStyle(color: Colors.white54)));
                      }
                      final eps = _enrichedEpisodes(data.episodes);
                      return ListView.builder(
                        controller: scrollController,
                        itemCount: eps.length,
                        itemBuilder: (context, index) {
                          final ep = eps[index];
                          final bool isCurrent = ep.number.toString() == _activeEpisode;

                          return AurisEpisodeListCard(
                            ep: ep,
                            isCurrent: isCurrent,
                            thumbWidth: 72,
                            titleSize: 13,
                            subtitleSize: 11,
                            overlineSize: 10,
                            onTap: () {
                              _handleRemoteNavigationTo(ep.number, ep.url, target);
                              Navigator.pop(context);
                            },
                          );
                        },
                      );
                    },
                    loading: () => const Center(child: CircularProgressIndicator(color: AurisPalette.brand)),
                    error: (err, _) => Center(child: Text('Error: $err', style: const TextStyle(color: Colors.redAccent))),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _handleRemoteNavigationTo(int epNum, String epUrl, RemoteDevice target) {
    // 1. Actualizar localmente para sincronizar el estado del mando
    setState(() {
      _currentEpisode = epNum.toString();
      _currentSourceUrl = epUrl;
    });

    // 2. Enviar orden de apertura al dispositivo remoto
    _sendRemoteAction(target, RemoteAction.openMedia, {
      'params': {
        'contentId': widget.contentId,
        'url': epUrl,
        'source': _currentSource,
        'episode': epNum.toString(),
        'season': widget.season?.toString(),
        'metadataTitle': widget.metadataTitle,
        'banner': widget.bannerUrl,
        'category': widget.category,
        'title': widget.title,
        'posterUrl': widget.posterUrl,
      }
    });
    
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: AurisPalette.brand,
        content: Text('Lanzando Episodio $epNum...', style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _buildRemoteTimeline(RemoteDevice target) {
    final double maxMs = target.durationMs > 0 ? target.durationMs.toDouble() : 1.0;
    final double posMs = target.positionMs.clamp(0, maxMs.toInt()).toDouble();

    return Column(
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 5,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            activeTrackColor: AurisPalette.brand,
            inactiveTrackColor: Colors.white10,
            thumbColor: AurisPalette.brand,
          ),
          child: Slider(
            value: posMs,
            min: 0.0,
            max: maxMs,
            onChanged: (v) => _sendRemoteAction(
              target,
              RemoteAction.seek,
              {'position_ms': v.toInt()},
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _formatDuration(Duration(milliseconds: target.positionMs)),
                style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold),
              ),
              Text(
                _formatDuration(Duration(milliseconds: target.durationMs)),
                style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _sendRemoteAction(RemoteDevice target, String action, [Map<String, dynamic>? data]) {
    ref.read(remoteControlProvider.notifier).sendCommand(target.id, action, data);
  }

  void _sendRemoteSeek(RemoteDevice target, int deltaMs) {
    final int desired = target.positionMs + deltaMs;
    // durationMs puede ser 0/desconocida: sin tope superior fiable solo se
    // evita el negativo (clamp contra duración inválida lanza ArgumentError).
    final int targetPos = target.durationMs > 0
        ? desired.clamp(0, target.durationMs)
        : desired.clamp(0, 1 << 31);
    _sendRemoteAction(target, RemoteAction.seek, {'position_ms': targetPos});
  }

  void _handleRemoteNavigation(bool next, RemoteDevice target) async {
    if (_currentEpisode == null) return;
    final currentNum = int.tryParse(_currentEpisode!) ?? 1;
    final nextNum = next ? currentNum + 1 : currentNum - 1;
    if (nextNum < 1) return;

    final sources = ref.read(activeContentSourcesProvider);
    final baseSource = findSourceByName(sources, _currentSource) ??
        (sources.isNotEmpty ? sources.first : null);

    final String nextSourceUrl = baseSource != null
        ? buildEpisodeUrl(baseSource.url, baseSource.source, nextNum)
        : _currentSourceUrl;

    // Actualizamos localmente para que el controller sepa en qué episodio está
    setState(() {
      _currentEpisode = nextNum.toString();
      _currentSourceUrl = nextSourceUrl;
    });

    // Enviamos la orden de apertura al target
    _sendRemoteAction(target, RemoteAction.openMedia, {
      'params': {
        'contentId': widget.contentId,
        'url': nextSourceUrl,
        // Episodio del cast: la URL del siguiente capítulo aún no está
        // resuelta (la TV re-extrae), pero sigue siendo sesión espejo: el
        // historial lo escribe el emisor, nunca la TV.
        'cast': '1',
        'source': _currentSource,
        'episode': nextNum.toString(),
        'season': widget.season?.toString(),
        'metadataTitle': widget.metadataTitle,
        'banner': widget.bannerUrl,
        'category': widget.category,
        'title': widget.title,
        'posterUrl': widget.posterUrl,
      }
    });
  }

  Widget _playerView({List<VideoTrackOption> tracks = const [], required UserSettings settings}) {
    if (_ytController != null || (_webViewController != null && (_isTrailer || _currentSource == 'YouTube' || widget.source == 'YouTube'))) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Container(color: Colors.black),
          if (_ytController != null)
            Center(
              child: YoutubePlayer(
                controller: _ytController!,
                aspectRatio: 16 / 9,
              ),
            )
          else if (_webViewController != null)
            WebViewWidget(controller: _webViewController!),
          Positioned(
            top: 16,
            left: 16,
            child: SafeArea(
              child: IconButton(
                icon: AurisIcon(AurisIcons.chevronLeft, color: Colors.white, size: 30),
                onPressed: _exitPlayer,
                style: IconButton.styleFrom(backgroundColor: Colors.black45),
              ),
            ),
          ),
          Positioned(
            top: 16,
            right: 16,
            child: SafeArea(
              child: TextButton.icon(
                icon: AurisIcon(AurisIcons.export, color: Colors.white, size: 18),
                label: const Text('Abrir en YouTube', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                style: TextButton.styleFrom(
                  backgroundColor: Colors.black45,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                ),
                onPressed: () {
                  final ytId = _extractYoutubeId(widget.sourceUrl) ?? widget.sourceUrl;
                  final url = ytId.startsWith('http') ? ytId : 'https://www.youtube.com/watch?v=$ytId';
                  launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
                },
              ),
            ),
          ),
        ],
      );
    }

    final playableTracks = tracks.where((t) => !t.isDownload).toList();
    if (!_isCurrentTrackEmbed(playableTracks)) return _buildMobilePlayer(playableTracks, settings);

    // Senior Elite Fix: WebView (Embed) directo sin Scaffold intermedio para máximo aprovechamiento.
    return _buildEmbedStack(playableTracks);
  }

  Widget _buildEmbedStack(List<VideoTrackOption> playableTracks) {
    return Stack(fit: StackFit.expand, children: [
        if (_webViewController != null) WebViewWidget(controller: _webViewController!)
        else Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  AurisIcon(AurisIcons.squareArrowUp, color: Colors.white70, size: 64),
                const SizedBox(height: 16),
                const Text('Reproducción externa iniciada', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(height: 24),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE50914), foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
                  onPressed: () {
                    final currentTrack = playableTracks[_selectedTrackIndex < playableTracks.length ? _selectedTrackIndex : 0];
                    _launchExternal(currentTrack.url);
                  },
                  icon: AurisIcon(AurisIcons.arrowUpRight, color: Colors.white, size: 16),
                  label: const Text('Reabrir navegador'),
                ),
              ])),
        // Senior Fix: Botón de salida para reproducción externa
        Positioned(
          top: 16,
          left: 16,
          child: SafeArea(
            child: IconButton(
              icon: AurisIcon(AurisIcons.chevronLeft, color: Colors.white, size: 30),
              onPressed: _exitPlayer,
              style: IconButton.styleFrom(backgroundColor: Colors.black45),
            ),
          ),
        ),
      ]);
  }

  Widget _buildGestureIndicator(bool isBrightness, double value) {
    final bool isBoost = !isBrightness && value > 1.0;
    final String volIcon = value == 0 
        ? AurisIcons.volumeCross 
        : (value <= 0.5 ? AurisIcons.volumeDown : AurisIcons.volumeHigh);
    final String brightnessIcon = value > 0.7 ? AurisIcons.sunHigh : (value > 0.3 ? AurisIcons.sunMid : AurisIcons.sunLow);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(25),
        border: Border.all(color: isBoost ? Colors.orangeAccent.withValues(alpha: 0.5) : Colors.white10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          isBrightness
              ? AurisIcon(brightnessIcon, color: Colors.white, size: 18)
              : AurisIcon(isBoost ? AurisIcons.boltFilled : volIcon, color: isBoost ? Colors.orangeAccent : Colors.white, size: 18),
          const SizedBox(width: 12),
          Container(
            width: 100,
            height: 4,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
            child: Stack(
              children: [
                FractionallySizedBox(
                  widthFactor: isBrightness ? value.clamp(0.0, 1.0) : (value / 2.0).clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      color: isBoost ? Colors.orangeAccent : Colors.white,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 30,
            child: Text(
              '${(value * 100).toInt()}',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: isBoost ? Colors.orangeAccent : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSkipVisual(bool isRight) {
    final bool isMobile = ResponsiveUtils.isMobile(context);
    final double screenWidth = MediaQuery.sizeOf(context).width;
    
    return Align(
      alignment: isRight ? Alignment.centerRight : Alignment.centerLeft,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 150),
        opacity: (_showLeftSkip || _showRightSkip) ? 1.0 : 0.0,
        child: Container(
          width: screenWidth * 0.35,
          height: double.infinity,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.35),
            borderRadius: BorderRadius.only(
              topLeft: isRight ? const Radius.circular(500) : Radius.zero,
              bottomLeft: isRight ? const Radius.circular(500) : Radius.zero,
              topRight: !isRight ? const Radius.circular(500) : Radius.zero,
              bottomRight: !isRight ? const Radius.circular(500) : Radius.zero,
            ),
          ),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!isRight) AurisIcon(AurisIcons.rewind, color: Colors.white, size: 28),
                    const SizedBox(width: 6),
                    Text(
                      '${isRight ? "+" : "-"}${_lastSkipValue}s',
                      style: TextStyle(
                        color: Colors.white, 
                        fontWeight: FontWeight.w700, 
                        fontSize: isMobile ? 22 : 28,
                        letterSpacing: 0.5,
                        shadows: const [Shadow(color: Colors.black54, blurRadius: 10)],
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (isRight) AurisIcon(AurisIcons.fastForward, color: Colors.white, size: 28),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  isRight ? 'adelantar' : 'retroceder',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSpeedIndicator() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white24, width: 1),
        boxShadow: const [
          BoxShadow(color: Colors.black38, blurRadius: 10, spreadRadius: 1),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            "2X VELOCIDAD",
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w800,
              letterSpacing: 1,
            ),
          ),
          const SizedBox(width: 8),
          AurisIcon(AurisIcons.fastForwardFilled, color: AurisPalette.brand, size: 18),
        ],
      ),
    );
  }

  Widget _buildSeekIndicator() {
    final bool isForward = _seekDiff.inMilliseconds >= 0;
    final String timeStr = _formatDuration(_seekTargetDuration);
    final String diffStr = "${isForward ? '+' : '-'}${_formatDuration(_seekDiff.abs())}";
    final isMobile = ResponsiveUtils.isMobile(context);

    return Container(
      color: Colors.black45,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.black54,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white10),
              ),
              child: AurisIcon(
                isForward ? AurisIcons.fastForward : AurisIcons.rewind,
                color: Colors.white,
                size: isMobile ? 48 : 64,
              ),
            ),
            const SizedBox(height: 24),
            Text(
              timeStr,
              style: TextStyle(
                color: Colors.white,
                fontSize: isMobile ? 32 : 48,
                fontWeight: FontWeight.w900,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              decoration: BoxDecoration(
                color: AurisPalette.brand,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                diffStr,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: isMobile ? 16 : 22,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMobilePlayer(List<VideoTrackOption> playableTracks, UserSettings settings) {
    final double topInset = MediaQuery.paddingOf(context).top;
    final bool isAnyGestureActive = _isBrightnessGesture != null || _showSeekIndicator || _isLongPressSpeedActive;
    final bool showAnyway = (_showControls || (_autoplayCountdown >= 0 && _isAutoplayResume) || _activeOverlay != PlayerOverlay.none) && !isAnyGestureActive;
    // Modo nativo: un único overlay opaco cubre TODO el arranque (open,
    // buffering y primer frame). Sin esto la textura muestra el último frame
    // de la superficie anterior entre el spinner de "Cargando..." y el gate.
    final bool showNativeLoading = _useNativeMobileSurface &&
        _webViewController == null &&
        !_isAutoplayResume &&
        (_resumeCountdownPending ||
            !_nativeSurfaceReady ||
            _isLoading ||
            _holdingFirstFrame ||
            (!_hasResetPosition && _resumePosition > 3000));

    if (_lastShowNativeLoading != showNativeLoading) {
      _lastShowNativeLoading = showNativeLoading;
      debugPrint(
          '[player] nativeLoading=$showNativeLoading surfaceReady=$_nativeSurfaceReady '
          'isLoading=$_isLoading holding=$_holdingFirstFrame '
          'resume=$_resumePosition hasReset=$_hasResetPosition');
    }

    return Focus(
      autofocus: true, 
      onKeyEvent: (node, event) => _handleKeyEvent(event), 
      child: Stack(
        fit: StackFit.expand,
        children: [
          AurisTwoPanel(
            video: Stack(
              fit: StackFit.expand,
              children: [
          // Capa Modo Ambiente Cinematográfico (YouTube Style)
          if (ref.watch(settingsProvider.select((s) => s.ambientModeEnabled)))
            Positioned.fill(
              child: _useExoEngine
                  ? IgnorePointer(
                      child: AmbientGlow(
                        imageUrl: (widget.bannerUrl?.isNotEmpty ?? false)
                            ? widget.bannerUrl!
                            : (widget.posterUrl ?? ''),
                      ),
                    )
                  : CinematicAmbientLighting(
                      player: _player,
                      intensity: 0.45,
                      blurSigma: 60.0,
                    ),
            ),
          if (_useExoEngine && _exoPlayer != null)
            ColoredBox(
              color: Colors.black,
              child: RepaintBoundary(
                child: FittedExoVideoSurface(
                  player: _exoPlayer!,
                  fit: _videoFit,
                ),
              ),
            )
          else if (_webViewController != null)
            RepaintBoundary(child: WebViewWidget(controller: _webViewController!))
          else if (_useNativeMobileSurface && _mobileSurfaceMounted)
            // SurfaceView nativo (punch-out). Sin opacity/transform/clip sobre
            // la superficie para no forzar el modo overlay de hybrid composition.
            ColoredBox(
              color: Colors.black,
              child: _buildMobileSurfaceFitted(
                MobileVideoSurface(
                  key: _mobileSurfaceKey,
                  onSurface: (viewId, wid, width, height) => unawaited(
                      _applyMobileSurface(viewId, wid, width, height)),
                  onSurfaceDestroyed: _onMobileSurfaceDestroyed,
                ),
              ),
            )
          else if (_useNativeMobileSurface)
            const ColoredBox(color: Colors.black)
          else if (_controller != null)
            RepaintBoundary(
              child: AnimatedOpacity(
                // Senior Visual Shield: Opacidad 1.0 inmediata en modo textura para evitar pantalla negra al pasar de WatchScreen
                opacity: (_holdingFirstFrame && !_hasInitialized) ? 0.0 : 1.0,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeIn,
                child: Video(
                  key: _videoKey,
                  controller: _controller!, 
                  controls: NoVideoControls, 
                  fit: _videoFit,
                  subtitleViewConfiguration: SubtitleViewConfiguration(
                    style: TextStyle(
                      height: 1.2,
                      fontSize: 24 * settings.subtitleSize,
                      color: Color(settings.subtitleColor),
                      fontWeight: FontWeight.bold,
                      backgroundColor: Colors.black38,
                    ),
                    padding: EdgeInsets.only(bottom: _showControls ? 160 : 60),
                  ),
                ),
              ),
            )
            else
              const SizedBox.shrink(),

            if (_useNativeMobileSurface) _mobileSubtitleOverlay(settings),

            // Gate de primer frame: spinner mientras el video está oculto
            // verificando posición (si no, pantalla negra muerta). En modo
            // nativo lo cubre el overlay único `showNativeLoading`.
            if (_holdingFirstFrame && !_useNativeMobileSurface)
              const Positioned.fill(
                child: ColoredBox(
                  color: Colors.black,
                  child: Center(
                    child: CircularProgressIndicator(
                        color: AurisPalette.brand),
                  ),
                ),
              ),

          // EL DETECTOR UNIVERSAL DE GESTOS Y CAPA DE CONTROLES
          // Senior Elite Fix: Inicia debajo del topInset para dejar la franja de notificaciones limpia en el OS
          Positioned(
            top: topInset > 0 ? topInset : 0,
            left: 0,
            right: 0,
            bottom: 0,
            child: PointerInterceptor(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // CAPA 1: El detector de gestos (Fondo)
                  MouseRegion(
                    onHover: (_) { 
                      if (ResponsiveUtils.isTactic(context)) return;
                      if (!_showControls && !_isLocked) setState(() => _showControls = true); 
                      _startHideTimer(); 
                    }, 
                    cursor: showAnyway ? SystemMouseCursors.basic : SystemMouseCursors.none, 
                    child: Listener(
                      onPointerDown: (event) { 
                        if (_isFullscreen && (event.buttons & kBackMouseButton != 0)) { 
                          _ignoreNextPop = true;
                          _toggleFullscreen();
                          Timer(const Duration(milliseconds: 300), () => _ignoreNextPop = false);
                        } 
                      }, 
                      child: GestureDetector(
                        onTap: () {
                          if (_isLocked) {
                            if (!_showControls) setState(() => _showControls = true);
                            _startHideTimer();
                            return;
                          }
                          if (!_isMobileDevice) {
                            final bool wasPlaying = _enginePlaying;
                            if (wasPlaying) _enginePause(); else _enginePlay();
                            _showCentralIndicator(!wasPlaying);
                            if (!_showControls) setState(() => _showControls = true);
                            _startHideTimer();
                          } else {
                            _toggleControls();
                          }
                        },
                        behavior: HitTestBehavior.opaque, 
                        onLongPressStart: (_) {
                          if (_isLocked) return;
                          
                          _wasPlayingBeforeLongPress = _enginePlaying;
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
                          
                          _engineSetRate(_playbackSpeed);
                          if (!_wasPlayingBeforeLongPress) {
                            _enginePause();
                          }
                          setState(() {
                            _isLongPressSpeedActive = false;
                          });
                        },
                        onLongPressCancel: () {
                          if (!_isLongPressSpeedActive) return;
                          
                          _engineSetRate(_playbackSpeed);
                          if (!_wasPlayingBeforeLongPress) {
                            _enginePause();
                          }
                          setState(() {
                            _isLongPressSpeedActive = false;
                          });
                        },
                        onDoubleTapDown: (details) { 
                          if (_isLocked) return; 
                          final width = MediaQuery.sizeOf(context).width; 
                          final bool isRight = details.globalPosition.dx >= width / 2;
                          if (isRight) _skipForward(); else _skipBackward();
                        }, 
                        onHorizontalDragStart: (details) {
                          if (_isLocked || !ResponsiveUtils.isNative) return;
                          final duration = _engineDuration;
                          if (duration.inMilliseconds <= 0) return;
                          
                          _wasPlayingBeforeSeek = _enginePlaying;
                          if (_wasPlayingBeforeSeek) {
                            _enginePause();
                          }

                          setState(() {
                            _showSeekIndicator = true;
                            _seekTargetDuration = _enginePosition;
                            _seekDiff = Duration.zero;
                            _showControls = false;
                          });
                          HapticFeedback.selectionClick();
                        },
                        onHorizontalDragUpdate: (details) {
                          if (!_showSeekIndicator || !_engineAlive) return;
                          
                          final double screenWidth = MediaQuery.sizeOf(context).width;
                          final duration = _engineDuration;
                          // Senior Plus: Sensibilidad de búsqueda (deslizar toda la pantalla = 2 min de búsqueda o duración total si es menor)
                          final double sensitivityMs = (duration.inMinutes > 2) ? 120000.0 : duration.inMilliseconds.toDouble();
                          final double deltaMs = (details.primaryDelta! / screenWidth) * sensitivityMs;
                          
                          setState(() {
                            final newMs = (_seekTargetDuration.inMilliseconds + deltaMs).clamp(0.0, duration.inMilliseconds.toDouble());
                            _seekTargetDuration = Duration(milliseconds: newMs.toInt());
                            _seekDiff = Duration(milliseconds: _seekTargetDuration.inMilliseconds - _enginePosition.inMilliseconds);
                          });
                        },
                        onHorizontalDragEnd: (details) {
                          if (!_showSeekIndicator) return;
                          
                          _engineSeek(_seekTargetDuration);
                          _updateHistory(positionMs: _seekTargetDuration.inMilliseconds, durationMs: _engineDuration.inMilliseconds, force: true);
                          
                          if (_wasPlayingBeforeSeek) {
                            _enginePlay();
                          }

                          setState(() {
                            _showSeekIndicator = false;
                            _showControls = false;
                          });
                          HapticFeedback.mediumImpact();
                        },
                        onVerticalDragStart: (details) {
                          if (_isLocked || !ResponsiveUtils.isNative) return;
                          final double topPadding = MediaQuery.paddingOf(context).top;
                          final double topEdgeThreshold = topPadding > 0 ? topPadding + 16 : 38.0;
                          
                          // Exclusión de borde superior: Ceder el gesto al OS para la barra de notificaciones/centro de control
                          if (details.globalPosition.dy < topEdgeThreshold) {
                            _isBrightnessGesture = null;
                            return;
                          }

                          final width = MediaQuery.sizeOf(context).width;
                          _isBrightnessGesture = details.globalPosition.dx < width / 2;
                          setState(() => _showControls = false);
                        },
                        onVerticalDragUpdate: (details) { 
                          if (_isLocked || !ResponsiveUtils.isNative || _isBrightnessGesture == null) return; 
                          
                          // Senior Plus: Sensibilidad adaptativa (80% de la altura = 100% de cambio)
                          final double screenHeight = MediaQuery.sizeOf(context).height;
                          final double sensitivity = screenHeight > 0 ? screenHeight * 0.8 : 400.0;
                          final delta = details.primaryDelta! / -sensitivity; 
                          
                          if (_isBrightnessGesture!) {
                            final double oldB = _brightness;
                            final newBrightness = (_brightness + delta).clamp(0.0, 1.0);
                            
                            if (newBrightness != oldB) {
                              setState(() { 
                                _brightness = newBrightness; 
                                _showBrightnessIndicator = true; 
                                _showVolumeIndicator = false; 
                               });
                               
                               // Senior Plus: Feedback Háptico en límites (0% y 100%)
                               if ((newBrightness == 0.0 || newBrightness == 1.0) && oldB != newBrightness) {
                                 HapticFeedback.selectionClick();
                               }
                               
                               // Throttling de brillo
                               if ((_brightness - _lastAppliedBrightness).abs() > 0.03 || _brightness == 1.0 || _brightness == 0.0) {
                                 _lastAppliedBrightness = _brightness;
                                 ScreenBrightnessController.setBrightness(_brightness);
                               }
                            }
                           } else {
                             _lastManualVolumeTime = DateTime.now();
                             final double oldV = _volume;
                             double nextVol = _volume + delta;
                             
                             // Senior Plus: Snap magnético en 100% (límite de hardware)
                             if (oldV < 1.0 && nextVol > 1.0) nextVol = 1.0;
                             else if (oldV > 1.0 && nextVol < 1.0) nextVol = 1.0;
                             else if ((nextVol - 1.0).abs() < 0.02) nextVol = 1.0;
                             
                             final newVolume = nextVol.clamp(0.0, 2.0);
                             if (newVolume != oldV) {
                               setState(() { 
                                 _volume = newVolume;
                                 _showVolumeIndicator = true; 
                                 _showBrightnessIndicator = false; 
                               });

                               // Senior Plus: Feedback Háptico en límites y cambio de modo Boost
                               if ((newVolume == 0.0 || newVolume == 2.0 || (newVolume == 1.0 && oldV != 1.0)) && oldV != newVolume) {
                                 HapticFeedback.mediumImpact();
                               }

                               // Senior Plus: Throttling de volumen nativo (0.05 delta para fluidez)
                               if ((_volume - _lastAppliedVolume).abs() > 0.05 || _volume == 1.0 || _volume == 0.0) {
                                 _lastAppliedVolume = _volume;
                                 _applyVolume();
                               }
                             }
                           } 
                           _indicatorTimer?.cancel(); 
                           _indicatorTimer = Timer(const Duration(seconds: 2), () { 
                             if (mounted) setState(() { _showVolumeIndicator = false; _showBrightnessIndicator = false; }); 
                           }); 
                         }, 
                         onVerticalDragEnd: (_) {
                           // Asegurar que aplicamos el valor final exacto al terminar el gesto
                           if (_isBrightnessGesture == true) {
                             ScreenBrightnessController.setBrightness(_brightness);
                             _lastAppliedBrightness = _brightness;
                           } else if (_isBrightnessGesture == false) {
                             _applyVolume();
                             _lastAppliedVolume = _volume;
                           }
                           _isBrightnessGesture = null;
                           setState(() => _showControls = false);
                         },
                         child: Container(color: Colors.transparent),
                       ),
                     ),
                   ),

                  // CAPA 2: Indicador Central (Play/Pause Feedback)
                  if (_showCenterIndicator)
                    IgnorePointer(
                      child: Center(
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 200),
                          opacity: _showCenterIndicator ? 1.0 : 0.0,
                          child: Container(
                            width: 100, height: 100,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.5),
                              shape: BoxShape.circle,
                            ),
                            child: AurisIcon(
                              _centerIndicatorIcon,
                              color: Colors.white,
                              size: 60,
                            ),
                          ),
                        ),
                      ),
                    ),

                   // CAPA 2: Los controles reales (Superpuestos)
                   IgnorePointer(
                     ignoring: !showAnyway, 
                     child: AnimatedOpacity(
                       opacity: showAnyway ? 1.0 : 0.0, 
                       duration: const Duration(milliseconds: 300), 
                       child: Stack(
                         fit: StackFit.expand,
                         children: [
                           if (!_isLocked && !(_autoplayCountdown >= 0 && _isAutoplayResume)) 
                             Positioned.fill(
                               child: IgnorePointer(
                                 child: DecoratedBox(
                                   decoration: BoxDecoration(
                                     gradient: LinearGradient(
                                       begin: Alignment.topCenter, 
                                       end: Alignment.bottomCenter, 
                                       colors: [
                                         Colors.black.withOpacity(0.4), 
                                         Colors.black.withOpacity(0.2),
                                         Colors.black.withOpacity(0.05),
                                         Colors.transparent, 
                                         Colors.transparent, 
                                         Colors.black.withOpacity(0.1),
                                         Colors.black.withOpacity(0.4),
                                         Colors.black.withOpacity(0.6)
                                       ], 
                                       stops: const [0.0, 0.15, 0.35, 0.48, 0.52, 0.65, 0.85, 1.0],
                                     ),
                                   ),
                                 ),
                               ),
                             ),
                           _buildControlsStack(),
                         ],
                       ),
                     ),
                   ),
                 ],
               ),
             ),
           ),
           // Overlay clásico para textura media_kit y WebView. En modo
           // nativo lo reemplaza `showNativeLoading` para no duplicar spinners.
           if (_isLoading && (!_useNativeMobileSurface || _webViewController != null))
             Positioned.fill(
               child: IgnorePointer(
                 child: Container(
                   // Negro opaco durante la reanudación para ocultar flickeos.
                   color: (_resumePosition > 3000 && !_hasResetPosition)
                       ? Colors.black
                       : Colors.black45, 
                   child: const Center(
                     child: Column(
                       mainAxisSize: MainAxisSize.min, 
                       children: [
                         SizedBox(width: 48, height: 48, child: CircularProgressIndicator(strokeWidth: 4, color: Colors.white)), 
                         SizedBox(height: 16), 
                         Text('Cargando...', style: TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.bold)),
                       ],
                     ),
                   ),
                 ),
               ),
             ),

           // Único spinner del modo nativo: negro opaco (tapa el último frame
           // de la textura) y naranja de marca. Se retira cuando el gate
           // confirma que la posición ya avanzó y la Surface presentó el frame.
           if (showNativeLoading)
             const Positioned.fill(
               child: IgnorePointer(
                 child: ColoredBox(
                   color: Colors.black,
                   child: Center(
                     child: Column(
                       mainAxisSize: MainAxisSize.min,
                       children: [
                         SizedBox(
                           width: 48,
                           height: 48,
                           child: CircularProgressIndicator(
                             strokeWidth: 4,
                             color: AurisPalette.brand,
                           ),
                         ),
                         SizedBox(height: 16),
                         Text(
                           'Cargando...',
                           style: TextStyle(
                             color: Colors.white70,
                             fontSize: 14,
                             fontWeight: FontWeight.bold,
                           ),
                         ),
                       ],
                     ),
                   ),
                 ),
               ),
             ),
           
           if (_showVolumeIndicator || _showBrightnessIndicator) 
             Positioned(
               top: 32,
               left: 0,
               right: 0,
               child: Center(
                 child: IgnorePointer(
                   child: _buildGestureIndicator(
                     _showBrightnessIndicator, 
                     _showBrightnessIndicator ? _brightness : _volume,
                   ),
                 ),
               ),
             ),
           
           if (_isLongPressSpeedActive)
             Positioned(
               top: 32,
               left: 0,
               right: 0,
               child: Center(
                 child: IgnorePointer(
                   child: _buildSpeedIndicator(),
                 ),
               ),
             ),

           if (_showSeekIndicator) Positioned.fill(child: IgnorePointer(child: _buildSeekIndicator())),
           
           if (_showLeftSkip) _buildSkipVisual(false),
           if (_showRightSkip) _buildSkipVisual(true),
           
           // Senior Web Fix: Overlay para superar el bloqueo de Autoplay en Web
           if (kIsWeb && _webNeedsInteraction)
             Positioned.fill(
               child: Container(
                 color: Colors.black87,
                 child: Center(
                   child: Column(
                     mainAxisSize: MainAxisSize.min,
                     children: [
                       AurisIcon(AurisIcons.cast, color: AurisPalette.brand, size: 64),
                       const SizedBox(height: 24),
                       const Text(
                         'SINCROIZACIÓN REMOTA',
                         style: TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w900, letterSpacing: 2),
                       ),
                       const SizedBox(height: 8),
                       const Text(
                         'Haz clic para empezar a reproducir',
                         style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold),
                       ),
                       const SizedBox(height: 32),
                       ElevatedButton.icon(
                         style: ElevatedButton.styleFrom(
                           backgroundColor: AurisPalette.brand,
                           foregroundColor: Colors.white,
                           padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
                           shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
                         ),
                         onPressed: () {
                           setState(() => _webNeedsInteraction = false);
                           _enginePlay();
                         },
                          icon: AurisIcon(AurisIcons.play, color: Colors.white, size: 28),
                          label: const Text('REPRODUCIR AHORA', style: TextStyle(fontWeight: FontWeight.w900)),
                       ),
                     ],
                   ),
                 ),
                ),
              ),
              ],
            ),
            panelOpen: _activeOverlay != PlayerOverlay.none &&
                _activeOverlay != PlayerOverlay.server &&
                _activeOverlay != PlayerOverlay.episodes &&
                _activeOverlay != PlayerOverlay.settings &&
                _activeOverlay != PlayerOverlay.speedSubMenu &&
                _activeOverlay != PlayerOverlay.qualitySubMenu &&
                _activeOverlay != PlayerOverlay.sleepTimerSubMenu,
            panelTitle: switch (_activeOverlay) {
              PlayerOverlay.language => _isTrackStreaming && _getLanguageOptions().isEmpty
                  ? 'Buscando fuentes...'
                  : 'Fuentes Disponibles (${_getLanguageOptions().length})',
              PlayerOverlay.server => 'Servidores (${_groupedSources.keys.length})',
              PlayerOverlay.quality => 'Calidad de Video',
              PlayerOverlay.episodes => 'Episodios',
              PlayerOverlay.cast => 'Transmitir',
              _ => '',
            },
            panelContent: switch (_activeOverlay) {
              PlayerOverlay.language => _buildLanguageSelectorContent(isSidebar: true),
              PlayerOverlay.server => _buildServerSelectorContent(isSidebar: true),
              PlayerOverlay.quality => _buildQualitySelectorContent(isSidebar: true),
              PlayerOverlay.episodes => _buildEpisodesSelectorContent(isSidebar: true),
              PlayerOverlay.cast => _buildCastSelectorContent(isSidebar: true),
              _ => const SizedBox.shrink(),
            },
            dismissOnBackgroundTap: false,
            onDismiss: () {
              setState(() => _activeOverlay = PlayerOverlay.none);
              _startHideTimer();
            },
            lockAspect: false,
            railWidth: 340,
          ),

          // Overlay de Servidores Estilo YouTube (Centrado con Píllora Superior)
          if (_activeOverlay == PlayerOverlay.server)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _activeOverlay = PlayerOverlay.none);
                  _startHideTimer();
                },
                child: Container(
                  color: Colors.black54,
                  child: _buildYouTubeStyleServerDialog(),
                ),
              ),
            ),

          // Overlay Horizontal de Episodios Estilo YouTube (Carrusel de Tarjetas 16:9)
          if (_activeOverlay == PlayerOverlay.episodes)
            _buildYouTubeStyleEpisodeOverlay(),

          // Overlay de Ajustes Estilo YouTube (Calidad, Velocidad, Modo Ambiente, Temporizador)
          if (_activeOverlay == PlayerOverlay.settings)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _activeOverlay = PlayerOverlay.none);
                  _startHideTimer();
                },
                child: Container(
                  color: Colors.black54,
                  child: _buildYouTubeStyleSettingsDialog(),
                ),
              ),
            ),

          if (_activeOverlay == PlayerOverlay.speedSubMenu)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _activeOverlay = PlayerOverlay.settings);
                  _startHideTimer();
                },
                child: Container(
                  color: Colors.black54,
                  child: _buildSpeedSubMenuDialog(),
                ),
              ),
            ),

          if (_activeOverlay == PlayerOverlay.qualitySubMenu)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _activeOverlay = PlayerOverlay.settings);
                  _startHideTimer();
                },
                child: Container(
                  color: Colors.black54,
                  child: _buildQualitySubMenuDialog(),
                ),
              ),
            ),

          if (_activeOverlay == PlayerOverlay.sleepTimerSubMenu)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() => _activeOverlay = PlayerOverlay.settings);
                  _startHideTimer();
                },
                child: Container(
                  color: Colors.black54,
                  child: _buildSleepTimerSubMenuDialog(),
                ),
              ),
            ),
            
            if (_playbackError != null) 
             Positioned.fill(
               child: Container(
                 color: Colors.black.withOpacity(0.92), 
                 child: Center(
                   child: SingleChildScrollView(
                     child: Padding(
                       padding: const EdgeInsets.all(24), 
                       child: Column(
                         mainAxisSize: MainAxisSize.min, 
                         children: [
                           AurisIcon(AurisIcons.alertCircle, color: const Color(0xFFFF5252), size: 56),
                           const SizedBox(height: 16),
                           const Text('No se pudo reproducir', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                           const SizedBox(height: 8),
                           Text(_playbackError!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13)),
                           const SizedBox(height: 24),
                           Row(
                             mainAxisSize: MainAxisSize.min, 
                             children: [
                               OutlinedButton(onPressed: _exitPlayer, child: const Text('Volver')),
                               const SizedBox(width: 12),
                               ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AurisPalette.brand), onPressed: _retryPlayback, child: const Text('Reintentar')),
                             ],
                           ),
                         ],
                       ),
                     ),
                   ),
                 ),
               ),
             ),
         ],
       ),
    );
  }

  Widget _buildControlsStack() {
    final bool isAnyGestureActive = _isBrightnessGesture != null || _showSeekIndicator || _isLongPressSpeedActive;
    final bool showAnyway = (_showControls || (_autoplayCountdown >= 0 && _isAutoplayResume)) && !isAnyGestureActive;

    return AnimatedOpacity(
      opacity: showAnyway ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 250),
      child: IgnorePointer(
        ignoring: !showAnyway,
        child: Stack(
          children: [
            if (!_isLocked) ...[
              _buildMobileHeader(),
              _buildMobileCenterControls(),
              _buildMobileBottomBar(),
              _buildNextEpisodeOverlay(),
            ] else if (_autoplayCountdown == -1 && _isMobileDevice) ...[
              _buildLockToggle(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildNextEpisodeOverlay() {
    if (_isTrailer) return const SizedBox.shrink();
    // En vivo/directo M3U no hay episodios: sin overlay "Siguiente episodio".
    if (_isLiveStream) return const SizedBox.shrink();
    final isMobile = ResponsiveUtils.isMobile(context);
    final bool isCountdown = _autoplayCountdown >= 0;
    final String label = _isAutoplayResume ? 'Reanudar' : 'Siguiente episodio';

    // Senior Autoplay Shield: Verificar si existe un siguiente episodio para evitar el popup en el final
    final episodesAsync = (widget.isLive || widget.source == 'YouTube' || widget.sourceUrl.contains('youtube.com') || widget.sourceUrl.contains('youtu.be'))
        ? AsyncValue<EpisodesResponse?>.data(EpisodesResponse(episodes: const [], source: widget.source, url: widget.sourceUrl, slug: '', total: 0))
        : ref.watch(episodesProvider(EpisodesParams(
      url: _seriesListUrl,
      source: widget.source,
      title: widget.title,
      season: widget.season,
    )));

    final bool hasNext = episodesAsync.when(
      data: (data) {
        if (data == null || data.episodes.isEmpty) {
          if (widget.totalEpisodes != null) {
            final currentNum = int.tryParse(_activeEpisode ?? '') ?? 0;
            return currentNum < widget.totalEpisodes!;
          }
          return true; 
        }
        final currentNum = int.tryParse(_activeEpisode ?? '') ?? 0;
        return data.episodes.any((e) => e.number > currentNum);
      },
      loading: () => true,
      error: (_, __) => true,
    );

    return ValueListenableBuilder<bool>(
      valueListenable: _showNextNotifier,
      builder: (context, showNext, _) {
        // El botón es visible si estamos en el umbral del 93% O si el video ha terminado (countdown)
        // PERO solo si hay un siguiente episodio disponible (o si es el modo Reanudar).
        final bool isVisible = (showNext || isCountdown) && (_isAutoplayResume || hasNext);
        
        return Positioned(
          bottom: isMobile ? 120 : 160, 
          right: isMobile ? 16 : 40, 
          child: IgnorePointer(
            ignoring: !isVisible,
            child: Opacity(
              opacity: isVisible ? 1.0 : 0.0, 
              child: Container(
                height: 52,
                constraints: BoxConstraints(minWidth: isMobile ? 120 : 180), 
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: isCountdown ? const Color(0xFFB2B2B2) : Colors.white, 
                  borderRadius: BorderRadius.circular(8), 
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(isVisible ? 0.3 : 0.0),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    )
                  ],
                ),
                child: Stack(
                  children: [
                    // Capa de progreso: Animación de 5 segundos FLUIDA (una sola vez)
                    if (isCountdown)
                      Positioned.fill(
                        child: _NetflixProgressBar(
                          // Usamos una clave que persista durante toda la cuenta atrás
                          // Solo cambia si el modo (Resume vs Autoplay) cambia, pero no con cada segundo
                          key: ValueKey('netflix_persistent_bar_${_isAutoplayResume}'), 
                        ),
                      ),
                    
                    // Contenido: Siempre visible en NEGRO sobre la carga blanca
                    Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: isCountdown 
                            ? (_isAutoplayResume ? _handleResumeAction : () => _navigateToEpisode(true))
                            : () => _navigateToEpisode(true),
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: isMobile ? 14 : 24, vertical: 10),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              AurisIcon(AurisIcons.play, color: Colors.black, size: isMobile ? 26 : 30),
                              SizedBox(width: isMobile ? 8 : 12),
                              Text(
                                label,
                                style: const TextStyle(color: Colors.black, fontSize: 16, fontWeight: FontWeight.w700),
                              ),
                              if (isCountdown) ...[
                                SizedBox(width: isMobile ? 10 : 18),
                                Container(width: 1, height: 24, color: Colors.black12),
                                SizedBox(width: isMobile ? 8 : 12),
                                GestureDetector(
                                  onTap: _isAutoplayResume ? _handleRestartAction : () {
                                    _autoplayTimer?.cancel();
                                    setState(() => _autoplayCountdown = -1);
                                  },
              child: AurisIcon(
                                    _isAutoplayResume ? AurisIcons.restart : AurisIcons.close,
                                    color: Colors.black54,
                                    size: isMobile ? 20 : 22,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildMobileHeader() {
    final bool isMobile = ResponsiveUtils.isMobile(context);
    final screenHeight = MediaQuery.of(context).size.height;
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final bool useMobileLayout = isMobile || screenHeight < 500;
    final bool isTwoPanelOpen = _activeOverlay != PlayerOverlay.none;

    final bool hideBack = _isFullscreen && !isMobile;
    final double iconSize = isTwoPanelOpen ? 20 : (useMobileLayout ? (isLandscape ? 22 : 24) : 30);
    final double spacing = isTwoPanelOpen ? 4 : (useMobileLayout ? (isLandscape ? 6 : 8) : 12);

    final double hPadding = isTwoPanelOpen ? 8 : (useMobileLayout ? 24 : 48);
    final double vPadding = isTwoPanelOpen ? 0 : (useMobileLayout ? (isLandscape ? 6 : 12) : 12);
    final double topInset = MediaQuery.paddingOf(context).top;

    return Positioned(
      top: topInset > 0 ? topInset : 0, 
      left: 0, 
      right: 0, 
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: hPadding, 
          vertical: vPadding,
        ), 
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center, 
          children: [
            IconButton(
              iconSize: iconSize,
              icon: AurisIcon(AurisIcons.arrowLeft, color: Colors.white, size: iconSize),
              onPressed: _exitPlayer, // Senior Fix: Volver a cerrar player por defecto
            ),
            SizedBox(width: spacing),
            IconButton(
              iconSize: iconSize,
              icon: AurisIcon(AurisIcons.chevronDown, color: Colors.white, size: isTwoPanelOpen ? 24 : 32),
              onPressed: _minimizePlayer, // Botón dedicado para minimizar
            ),
            SizedBox(width: spacing),
            Expanded(
              child: Consumer(
                builder: (context, ref, _) {
                  final targetId = ref.watch(remoteControlProvider.select((s) => s.activeTargetDeviceId));
                  final devices = ref.watch(remoteControlProvider.select((s) => s.availableDevices));
                  final targetDevice = devices.firstWhereOrNull((d) => d.id == targetId);

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _displayTitle,
                        style: TextStyle(
                          color: Colors.white, 
                          fontWeight: FontWeight.w700, 
                          fontSize: isTwoPanelOpen ? 14 : (useMobileLayout ? (isLandscape ? 15 : 18) : 18)
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (targetDevice != null)
                        Row(
                          children: [
                            AurisIcon(AurisIcons.cast, color: AurisPalette.brand, size: 12),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                'Reproduciendo en ${targetDevice.name}',
                                style: const TextStyle(color: AurisPalette.brand, fontSize: 11, fontWeight: FontWeight.bold),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        )
                      else if (_isOpEd)
                        Text(
                          '${widget.episode}: ${widget.episodeTitle ?? ""}',
                          style: TextStyle(
                            color: Colors.white70, 
                            fontSize: isTwoPanelOpen ? 11 : (useMobileLayout ? (isLandscape ? 12 : 14) : 14), 
                            fontWeight: FontWeight.bold
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      else if (_activeEpisode != null && !_isMovie)
                        Text(
                          _episodeLabel(),
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: isTwoPanelOpen ? 11 : (useMobileLayout ? (isLandscape ? 12 : 14) : 14),
                            fontWeight: FontWeight.bold
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  );
                },
              ),
            ),
            Builder(
              builder: (context) {
                final currentTrack = _allTracks.isNotEmpty
                    ? _allTracks[_selectedTrackIndex < _allTracks.length ? _selectedTrackIndex : 0]
                    : null;

                String label = currentTrack?.quality ?? _currentTrackQuality;
                if (label.isEmpty) label = _currentLanguage ?? '';

                Color color = AurisPalette.brand;
                if (currentTrack?.color != null) {
                  color = Color(currentTrack!.color!);
                } else {
                  final type = trackQualityType(label);
                  if (type == 'SUB') color = Colors.blueAccent;
                }

                return ActiveSourceBadge(
                  serverName: _currentServerName ?? widget.serverName ?? widget.source,
                  label: label,
                  color: color,
                );
              },
            ),
            const SizedBox(width: 8),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: AurisIcon(AurisIcons.cast, color: Colors.white, size: 20),
              onPressed: _showCastPicker,
            ),
            const SizedBox(width: 12),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: const Icon(Icons.settings_outlined, color: Colors.white, size: 22),
              onPressed: _showSettingsDialog,
            ),
            const SizedBox(width: 12),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              icon: AurisIcon(_isLocked ? AurisIcons.lockClosed : AurisIcons.lockOpen, color: Colors.white, size: 20),
              onPressed: () { 
                setState(() { 
                  _isLocked = !_isLocked; 
                  if (_isLocked) _showControls = false; 
                  else { _showControls = true; _startHideTimer(); } 
                }); 
              },
            ),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildPlayPauseButton({double? size}) {
    final double buttonSize = size ?? (_isMobileDevice ? 64 : 44); // Unificado a 44px
    final Stream<bool> playStream = _enginePlayingStream;
    final bool initialPlay = _enginePlaying;

    return StreamBuilder<bool>(
      stream: playStream, 
      initialData: initialPlay, 
      builder: (context, snapshot) {
        final isPlaying = snapshot.data ?? initialPlay;
        
        String iconData = isPlaying ? AurisIcons.pause : AurisIcons.play;
        if (_isCompleted) iconData = AurisIcons.restart;

        return _buildCircularButton(
          icon: iconData,
          size: buttonSize,
          fill: true,
          onTap: () {
            if (_isCompleted) {
              _autoplayTimer?.cancel();
              setState(() {
                _autoplayCountdown = -1;
                _isCompleted = false;
                _isStabilizing = true;
                _lastStablePositionMs = 0;
              });
              _engineSeek(Duration.zero);
              _enginePlay();
            } else {
              if (isPlaying) {
                _userHasPaused = true;
                _enginePause();
              } else {
                _userHasPaused = false;
                _enginePlay();
              }
              _startHideTimer();
            }
          },
          backgroundColor: _isMobileDevice ? Colors.black.withValues(alpha: 0.15) : null,
          iconSize: _isMobileDevice ? null : 30, // Unificado a 30px para Desktop
        );
      }
    );
  }

  Widget _buildCircularButton({
    required Object icon, 
    required VoidCallback onTap, 
    required double size,
    bool fill = false,
    Color? backgroundColor,
    double? iconSize,
    Color? iconColor,
  }) {
    Widget iconWidget;
    if (icon is String) {
      iconWidget = AurisIcon(
        icon,
        color: iconColor ?? Colors.white,
        size: iconSize ?? (size * 0.55),
      );
    } else {
      iconWidget = Icon(
        icon as IconData, 
        color: iconColor ?? Colors.white, 
        size: iconSize ?? (size * 0.55), 
        fill: fill ? 1.0 : 0.0
      );
    }

    return Container(
      width: size, height: size,
      decoration: BoxDecoration(
        color: backgroundColor ?? Colors.black.withValues(alpha: 0.45),
        shape: BoxShape.circle,
      ),
      padding: const EdgeInsets.all(4), // Margen de 4px para hover balanceado
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(size / 2),
          hoverColor: Colors.white.withValues(alpha: 0.12),
          splashColor: Colors.white.withValues(alpha: 0.08),
          child: Center(
            child: iconWidget,
          ),
        ),
      ),
    );
  }

  Widget _buildCapsuleIconButton({
    required Object icon, 
    required VoidCallback onTap, 
    double size = 24, 
    bool fill = false,
    double minWidth = 48,
    double weight = 300.0, // Peso por defecto consistente
  }) {
    Widget iconWidget;
    if (icon is String) {
      iconWidget = AurisIcon(
        icon,
        color: Colors.white,
        size: size,
      );
    } else {
      iconWidget = Icon(icon as IconData, color: Colors.white, size: size, fill: fill ? 1.0 : 0.0, weight: weight);
    }

    return Container(
      width: minWidth, height: 44, // Unificado a 44px
      padding: const EdgeInsets.all(4), // Inset de 4px para forma de cápsula interna
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18), // Forma de cápsula interna refinada (Radio 18 para alto 36)
          hoverColor: Colors.white.withValues(alpha: 0.12),
          splashColor: Colors.white.withValues(alpha: 0.08),
          child: Center(
            child: iconWidget,
          ),
        ),
      ),
    );
  }

  Widget _buildUnifiedControlsCapsule(bool hasPrevious, bool hasNext) {
    final useMobileLayout = ResponsiveUtils.isMobile(context);
    
    // Senior Visual Normalization: Ajustamos tamaños base y pesos para armonía visual
    final double baseIconSize = useMobileLayout ? 22 : 28;

    return Container(
      height: 44,
      decoration: _controlCapsuleDecoration,
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const SizedBox(width: 4),

          // Anterior
          if (hasPrevious && !_isMovie)
            _buildCapsuleIconButton(
              icon: AurisIcons.backwardStep,
              onTap: () => _navigateToEpisode(false),
              size: baseIconSize + 2,
              fill: true,
              minWidth: 40,
            ),
          
          // Siguiente
          if (hasNext && !_isMovie)
            _buildCapsuleIconButton(
              icon: AurisIcons.forwardStep,
              onTap: () => _navigateToEpisode(true),
              size: baseIconSize + 2,
              fill: true,
              minWidth: 40,
            ),

          // Servidor (oculto en vivo/directo M3U: no hay servidores alternativos)
          if (!_isOpEd && !_isLiveStream)
            _buildCapsuleIconButton(
              icon: AurisIcons.server,
              onTap: _showServerSelector,
              size: baseIconSize - 2,
              minWidth: 40,
            ),

          // Audio / Subtítulos (oculto en vivo/directo M3U)
          if (!_isOpEd && !_isTrailer && !_isLiveStream)
            _buildCapsuleIconButton(
              icon: AurisIcons.subtitles,
              onTap: _showLanguageSelector,
              size: baseIconSize - 2,
              minWidth: 40,
            ),
          
          const SizedBox(width: 4),
        ],
      ),
    );
  }

  Widget _buildSeekCapsule() {
    return Container(
      height: 44, // Unificado a 44px
      decoration: _controlCapsuleDecoration,
      clipBehavior: Clip.antiAlias, 
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 2), // Margen de seguridad inicial
          _buildCapsuleIconButton(
            icon: AurisIcons.backward10,
            onTap: _skipBackward,
            size: 18, // Reducido adicionalmente para mejor jerarquía visual
            minWidth: 48,
          ),
          Container(width: 1, height: 16, color: Colors.white.withValues(alpha: 0.05)),
          _buildCapsuleIconButton(
            icon: AurisIcons.forward10,
            onTap: _skipForward,
            size: 18, // Reducido adicionalmente para mejor jerarquía visual
            minWidth: 48,
          ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }

  Widget _buildNavigationCapsule(bool hasPrevious, bool hasNext) {
    if (_isOpEd || _isTrailer || (!hasPrevious && !hasNext)) return const SizedBox.shrink();
    return Container(
      height: 44, // Unificado a 44px
      decoration: _controlCapsuleDecoration,
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 2),
          if (hasPrevious)
            _buildCapsuleIconButton(
              icon: AurisIcons.backwardStep,
              onTap: () => _navigateToEpisode(false),
              size: 30, // Unificado a 30px
              fill: true,
              minWidth: 48,
            ),
          if (hasPrevious && hasNext) 
            Container(width: 1, height: 16, color: Colors.white.withValues(alpha: 0.05)),
          if (hasNext)
            _buildCapsuleIconButton(
              icon: AurisIcons.forwardStep,
              onTap: () => _navigateToEpisode(true),
              size: 30, // Unificado a 30px
              fill: true,
              minWidth: 48,
            ),
          const SizedBox(width: 2),
        ],
      ),
    );
  }

  Widget _buildDurationCapsule() {
    final Stream<Duration> posStream = _enginePositionStream;
    final Duration initialPos = _enginePosition;

    return StreamBuilder<Duration>(
      stream: posStream,
      initialData: initialPos,
      builder: (context, snapshot) {
        final position = snapshot.data ?? initialPos;
        final duration = _engineDuration;
        return Container(
          height: 44, // Unificado a 44px
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: _controlCapsuleDecoration,
          alignment: Alignment.center,
          child: Text(
            '${_formatDuration(position)} / ${_formatDuration(duration)}',
            style: const TextStyle(
              color: Colors.white, 
              fontSize: 14, 
              fontWeight: FontWeight.bold, 
              letterSpacing: 0.5
            ),
          ),
        );
      }
    );
  }

  Widget _buildMobileCenterControls() {
    final bool isTablet = ResponsiveUtils.isTablet(context);

    if (!_isMobileDevice) return const SizedBox.shrink();
    
    final bool isTwoPanelOpen = _activeOverlay != PlayerOverlay.none;

    final double iconSize = isTwoPanelOpen ? 18 : (isTablet ? 30 : 22);
    final double playSize = isTwoPanelOpen ? 48 : (isTablet ? 72 : 56);
    final double spacing = isTwoPanelOpen ? 32 : (isTablet ? 44 : 50);

    return Center(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center, 
        children: [
          _buildCircularCenterAction(icon: AurisIcons.backward10, size: iconSize, onTap: _skipBackward),
          SizedBox(width: spacing), 
          _buildPlayPauseButton(size: playSize),
          SizedBox(width: spacing),
          _buildCircularCenterAction(icon: AurisIcons.forward10, size: iconSize, onTap: _skipForward),
        ]
      )
    );
  }

  Widget _buildCircularCenterAction({required Object icon, required double size, required VoidCallback onTap}) {
    return _buildCircularButton(
      icon: icon,
      onTap: onTap,
      size: size + 20, 
      fill: true,
      backgroundColor: Colors.black.withValues(alpha: 0.15),
      iconSize: size,
    );
  }

  Widget _buildMobileBottomBar() {
    final isMobile = ResponsiveUtils.isMobile(context);
    final screenHeight = MediaQuery.of(context).size.height;
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final bool useMobileLayout = isMobile || screenHeight < 500;
    final bool isTwoPanelOpen = _activeOverlay != PlayerOverlay.none;

    final screenWidth = MediaQuery.sizeOf(context).width;
    final bool showLabels = screenWidth > 750;

    final double vPadding = isTwoPanelOpen ? 2.0 : (useMobileLayout && isLandscape ? 10 : 16);
    final double hPadding = isTwoPanelOpen ? 12.0 : (useMobileLayout ? 24 : 48);
    final double iconSize = useMobileLayout ? (isLandscape ? 24 : 24) : 30;
    final double spacing = useMobileLayout ? (isLandscape ? 8 : 8) : 12;
    final double playSize = useMobileLayout ? 28 : 44; 

    // Senior Navigation Shield: Verificar si existen episodios anterior/siguiente
    // En vivo/directo M3U no hay episodios: nunca prev/next.
    final episodesAsync = (_isLiveStream || widget.source == 'YouTube' || widget.sourceUrl.contains('youtube.com') || widget.sourceUrl.contains('youtu.be'))
        ? AsyncValue<EpisodesResponse?>.data(EpisodesResponse(episodes: const [], source: widget.source, url: widget.sourceUrl, slug: '', total: 0))
        : ref.watch(episodesProvider(EpisodesParams(
      url: _seriesListUrl,
      source: widget.source,
      title: widget.title,
      season: widget.season,
    )));

    final currentNum = int.tryParse(_activeEpisode ?? '') ?? 0;
    final bool hasPrevious = !_isLiveStream && currentNum > 1;
    final bool hasNext = !_isLiveStream && episodesAsync.when(
      data: (data) {
        if (data == null || data.episodes.isEmpty) {
          if (widget.totalEpisodes != null) return currentNum < widget.totalEpisodes!;
          return true; 
        }
        return data.episodes.any((e) => e.number > currentNum);
      },
      loading: () => true,
      error: (_, __) => true,
    );

    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: hPadding, vertical: vPadding),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildMobileTimeline(),
            if (!isTwoPanelOpen) ...[
              SizedBox(height: isLandscape ? 2 : 12),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: screenWidth - 48),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          IconButton(
                            iconSize: iconSize,
                            icon: AurisIcon(
                              _useVideoFitCycle 
                                ? (_videoFit == BoxFit.contain
                                    ? AurisIcons.aspectRatioSquare
                                    : (_videoFit == BoxFit.fill ? AurisIcons.expand : AurisIcons.exitFullscreen))
                                : (_isFullscreen ? AurisIcons.exitFullscreen : AurisIcons.expand),
                              color: Colors.white,
                              size: iconSize ?? 24,
                            ),
                            onPressed: _toggleFullscreen,
                          ),
                          if (!_isMobileDevice) ...[
                            SizedBox(width: spacing),
                            _buildPlayPauseButton(size: playSize),
                            const SizedBox(width: 12),
                            _buildSeekCapsule(),
                            const SizedBox(width: 12),
                            _buildNavigationCapsule(hasPrevious, hasNext),
                            const SizedBox(width: 12),
                            _buildVolumePill(),
                            const SizedBox(width: 12),
                            _buildDurationCapsule(),
                          ],
                          if (_isMobileDevice) ...[
                            const SizedBox(width: 8),
                            _buildUnifiedControlsCapsule(hasPrevious, hasNext),
                          ],
                        ],
                      ),
                      
                      Row(
                        children: [
                          if (!_isOpEd && !_isMovie && !_isTrailer)
                          IconButton(
                            iconSize: iconSize, 
                            icon: AurisIcon(AurisIcons.videoLib, color: Colors.white, size: iconSize),
                            onPressed: _showEpisodesPanel
                          ),
                          SizedBox(width: spacing),
                          if (!_isOpEd && !_isMovie && !_isTrailer) ...[
                            SizedBox(width: spacing),
                            _PlayerTextButton(onPressed: _skipOpEd, icon: AurisIcons.fastForward, label: 'OP / ED', useBackground: true),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMobileTimeline() {
    final Stream<Duration> posStream = _enginePositionStream;
    final Duration initialPos = _enginePosition;
    final Stream<Duration> bufferStream = _engineBufferStream;
    final Duration initialBuffer = _engineBuffer;

    final double screenWidth = MediaQuery.sizeOf(context).width;
    final double sliderWidth = (screenWidth - 48).clamp(0.0, double.infinity);

    return Column(
      children: [
        Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            // ÁREA DE EVENTOS (Capa invisible para el ratón - Aislada de StreamBuilders)
            if (!_isMobileDevice)
              Positioned.fill(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onHover: (event) {
                    final duration = _engineDuration;
                    if (duration.inMilliseconds <= 0) return;
                    
                    final double localX = event.localPosition.dx - 24; 
                    if (localX >= 0 && localX <= sliderWidth) {
                      final double ms = (localX / sliderWidth) * duration.inMilliseconds;
                      _hoverInfoNotifier.value = Offset(event.localPosition.dx, ms);
                    } else {
                      _hoverInfoNotifier.value = null;
                    }
                  },
                  onExit: (_) => _hoverInfoNotifier.value = null,
                  child: Container(color: Colors.transparent),
                ),
              ),

            // CAPA DE DIBUJO (Solo barras y slider - Se actualizan con el video)
            StreamBuilder<Duration>(
              stream: posStream,
              initialData: initialPos,
              builder: (context, snapshot) {
                final position = snapshot.data ?? initialPos;
                final duration = _engineDuration;
                final double maxMs = duration.inMilliseconds.toDouble().clamp(0.01, double.infinity);
                final double currentMs = position.inMilliseconds.toDouble().clamp(0.0, maxMs);

                return Stack(
                  alignment: Alignment.center,
                  children: [
                    StreamBuilder<Duration>(
                      stream: bufferStream,
                      initialData: initialBuffer,
                      builder: (context, bufSnapshot) {
                        final bPos = bufSnapshot.data ?? initialBuffer;
                        final double bufferValue = (bPos.inMilliseconds / maxMs).clamp(0.0, 1.0);
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: SizedBox(
                            height: 2,
                            child: LinearProgressIndicator(
                              value: bufferValue,
                              backgroundColor: Colors.transparent,
                              valueColor: AlwaysStoppedAnimation<Color>(Colors.white.withOpacity(0.25)),
                            ),
                          ),
                        );
                      },
                    ),
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                        activeTrackColor: AurisPalette.brand,
                        inactiveTrackColor: Colors.white24,
                        thumbColor: AurisPalette.brand,
                        overlayColor: AurisPalette.brand.withOpacity(0.2),
                      ),
                      child: Slider(
                        value: currentMs,
                        max: maxMs,
                        onChangeStart: (_) {
                          _startHideTimer();
                        },
                        onChanged: (value) {
                          final int targetMs = value.toInt();
                          _isStabilizing = true;
                          _isCompleted = false;
                          _lastManualSeekTime = DateTime.now();
                          _lastFrameMs = targetMs;
                          _lastStablePositionMs = targetMs;
                          _engineSeek(Duration(milliseconds: targetMs));
                          _startStabilizationTimer();
                          _updateHistory(positionMs: targetMs, durationMs: duration.inMilliseconds, force: false);
                        },
                        onChangeEnd: (value) {
                          final int targetMs = value.toInt();
                          _updateHistory(positionMs: targetMs, durationMs: duration.inMilliseconds, force: true);
                          _startHideTimer();
                        },
                      ),
                    ),
                  ],
                );
              },
            ),

            // CAPA DE TIEMPO (Independiente de los StreamBuilders y del Layout del video)
            if (!_isMobileDevice)
              IgnorePointer(
                child: ValueListenableBuilder<Offset?>(
                  valueListenable: _hoverInfoNotifier,
                  builder: (context, info, _) {
                    if (info == null) return const SizedBox.shrink();
                    return Positioned(
                      left: 0,
                      right: 0,
                      bottom: 40,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: Transform.translate(
                          offset: Offset(info.dx - 40, 0),
                          child: RepaintBoundary(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(
                                color: Colors.black.withOpacity(0.85),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: Colors.white10),
                              ),
                              child: Text(
                                _formatDuration(Duration(milliseconds: info.dy.toInt())),
                                style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w900),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
        
        // Tiempos Current/Duration (Ocultos en Desktop porque se usa DurationCapsule)
        if (_isMobileDevice)
        StreamBuilder<Duration>(
          stream: posStream,
          initialData: initialPos,
          builder: (context, snapshot) {
            final position = snapshot.data ?? initialPos;
            final duration = _engineDuration;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(_formatDuration(position), style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                  Text(_formatDuration(duration), style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.bold))
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildLockToggle() {
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final bool isTwoPanelOpen = _activeOverlay != PlayerOverlay.none;
    return Positioned(
      top: isTwoPanelOpen ? 8 : (isLandscape ? 45 : 60), 
      right: 16, 
      child: IconButton(
        icon: AurisIcon(_isLocked ? AurisIcons.lockClosed : AurisIcons.lockOpen, color: Colors.white, size: 24),
        onPressed: () { 
          setState(() { 
            _isLocked = !_isLocked; 
            if (_isLocked) _showControls = false; 
            else { _showControls = true; _startHideTimer(); } 
          }); 
        }
      )
    );
  }
}

class _PlayerTextButton extends StatefulWidget {
  final VoidCallback onPressed; final Object icon; final String label; final bool isBold; final bool useBackground;
  const _PlayerTextButton({required this.onPressed, required this.icon, required this.label, this.isBold = false, this.useBackground = false});
  @override State<_PlayerTextButton> createState() => _PlayerTextButtonState();
}

class _PlayerTextButtonState extends State<_PlayerTextButton> {
  bool _isHovered = false;
  @override Widget build(BuildContext context) {
    final isMobile = ResponsiveUtils.isMobile(context);
    final screenHeight = MediaQuery.of(context).size.height;
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final bool useMobileLayout = isMobile || screenHeight < 500;

    final double fontSize = useMobileLayout ? (isLandscape ? 12 : 12) : 16;
    final double iconSize = useMobileLayout ? (isLandscape ? 20 : 20) : 30;

    Widget iconWidget;
    if (widget.icon is String) {
      iconWidget = AurisIcon(widget.icon as String, color: Colors.white, size: iconSize);
    } else {
      iconWidget = Icon(widget.icon as IconData, color: Colors.white, size: iconSize);
    }

    return MouseRegion(
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: AnimatedScale(
            scale: _isHovered ? 1.05 : 1.0,
            duration: const Duration(milliseconds: 200),
            child: InkWell(
                onTap: widget.onPressed,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: useMobileLayout ? (widget.label.isEmpty ? 6 : 10) : 24, 
                      vertical: useMobileLayout ? (isLandscape ? 6 : 6) : 12
                    ),
                    decoration: BoxDecoration(
                        color: widget.useBackground ? (_isHovered ? Colors.white24 : Colors.white10) : (_isHovered ? Colors.white10 : Colors.transparent),
                        borderRadius: BorderRadius.circular(8)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      iconWidget,
                      if (widget.label.isNotEmpty) ...[
                        SizedBox(width: useMobileLayout ? 4 : 8),
                        Text(widget.label, style: TextStyle(color: Colors.white, fontSize: fontSize, fontWeight: widget.isBold ? FontWeight.w900 : FontWeight.bold)),
                      ]
                    ])))));
  }
}

class _NetflixProgressBar extends StatefulWidget {
  const _NetflixProgressBar({super.key});
  @override
  State<_NetflixProgressBar> createState() => _NetflixProgressBarState();
}

class _NetflixProgressBarState extends State<_NetflixProgressBar> {
  double _progress = 0.0;
  late DateTime _startTime;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _startTime = DateTime.now();
    // CRONÓMETRO MANUAL: Garantiza 5 segundos reales independientemente del motor de frames
    _timer = Timer.periodic(const Duration(milliseconds: 16), (timer) {
      final elapsed = DateTime.now().difference(_startTime).inMilliseconds;
      final double newProgress = (elapsed / 5000).clamp(0.0, 1.0);
      
      if (mounted) {
        setState(() {
          _progress = newProgress;
        });
      }
      
      if (newProgress >= 1.0) {
        timer.cancel();
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FractionallySizedBox(
      alignment: Alignment.centerLeft,
      widthFactor: _progress,
      child: Container(
        color: const Color(0xFFFFFFFF),
      ),
    );
  }
}

class _RemoteMandoActionButton extends StatelessWidget {
  final Object icon;
  final String label;
  final VoidCallback onTap;

  const _RemoteMandoActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.05),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            icon is String
                ? AurisIcon(icon as String, color: Colors.white, size: 20)
                : Icon(icon as IconData, color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w900,
                letterSpacing: 0.5,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
