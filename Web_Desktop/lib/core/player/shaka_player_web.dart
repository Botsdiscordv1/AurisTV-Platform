import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:auris_core/auris_core.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;
import 'dart:ui_web' as ui_web;

/// Puente JS → Dart de Shaka Player (ver `web/auris_shaka.js`).
@JS('AurisShaka')
external ShakaBridge get _shaka;

extension type ShakaBridge._(JSObject _) implements JSObject {
  external bool isSupported();
  external bool attach(String hostId);
  external JSPromise<JSAny?> load(
    String url,
    String headersJson,
    String? mimeType,
  );
  external void play();
  external void pause();
  external void seek(double seconds);
  external void setVolume(double value);
  external void setRate(double rate);
  external void selectAudioTrack(int index);
  external void selectTextTrack(int index);
  external void disableTextTracks();
  external String state();
  external void dispose();
}

/// Motor de reproducción WEB basado en **Shaka Player** (MSE/EME del
/// navegador): HLS/DASH adaptativos, selección de calidad y pistas del
/// contenedor, sin mpv ni WebAssembly.
///
/// Implementa [AurisPlayer], así que la UI del watch, el mini player y la
/// sesión (historial, reanudar, pistas) siguen funcionando sin cambios.
class ShakaPlayer implements AurisPlayer {
  ShakaPlayer() {
    ensureViewFactory();
    _current = this;
    attachCurrentHost();
    _supported = _shaka.isSupported();
    if (_supported) {
      _poll = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => _refresh(),
      );
    } else {
      _state = _state.copyWith(
        error: 'Shaka Player no está disponible en este navegador',
        buffering: false,
      );
    }
  }

  /// Tipo de plataforma del `<video>` compartido. Solo puede existir una
  /// superficie a la vez (full o mini): al remontarse, el mismo elemento se
  /// reengancha y la reproducción continúa.
  static const String viewType = 'auris-shaka-video-host';

  static ShakaPlayer? _current;

  /// Instancia activa (la crea `ActivePlayerNotifier`).
  static ShakaPlayer? get current => _current;

  static bool _factoryRegistered = false;
  static String? _pendingHostId;

  /// Registra el tipo de plataforma del `<video>`.
  ///
  /// Debe ejecutarse al instalar el motor, no al construirlo: la superficie
  /// puede montarse (primer frame del watch) antes de que el provider cree la
  /// instancia, y Flutter lanzaría `unregistered_view_type`.
  static void ensureViewFactory() {
    if (_factoryRegistered) return;
    _factoryRegistered = true;
    ui_web.platformViewRegistry.registerViewFactory(viewType, (int viewId) {
      final String id = 'auris-shaka-host-$viewId';
      _pendingHostId = id;
      final web.HTMLDivElement host =
          web.document.createElement('div') as web.HTMLDivElement;
      host.id = id;
      host.className = 'auris-shaka-host';
      host.style
        ..width = '100%'
        ..height = '100%'
        ..backgroundColor = '#000'
        // El host y el `<video>` son DOM dentro de una platform view: si
        // interceptan los punteros, Flutter nunca ve el clic y el
        // `GestureDetector` del embed (play/pause al pulsar el vídeo) no
        // dispara. Con `none` el evento cae en el lienzo de Flutter. El vídeo
        // no necesita punteros: no lleva controles nativos.
        ..pointerEvents = 'none';
      return host;
    });
  }

  @override
  final AurisPlayerStreams streams = AurisPlayerStreams();

  AurisPlayerState _state = const AurisPlayerState();
  Timer? _poll;
  bool _supported = false;
  bool _loaded = false;
  bool _disposed = false;
  int _openSeq = 0;
  String _currentUrl = '';

  @override
  AurisPlayerState get state => _state;

  /// Engancha el `<video>` al último host montado por Flutter.
  ///
  /// No necesita una instancia del motor: el puente JS recuerda el host y mete
  /// el vídeo en cuanto exista el elemento, así da igual si la superficie se
  /// monta antes o después de crear el motor.
  static void attachCurrentHost() {
    final String? hostId = _pendingHostId;
    if (hostId == null) return;
    try {
      // Si Flutter aún no insertó el host, el puente JS reintenta solo.
      _shaka.attach(hostId);
    } catch (e) {
      debugPrint('[ShakaPlayer] attach error: $e');
    }
  }

  /// Registra la instancia en su host y (re)engancha el `<video>`.
  void attachToHost() => attachCurrentHost();

  void _refresh() {
    if (_disposed || !_loaded) return;
    final AurisPlayerState next;
    try {
      final Map<String, dynamic> json =
          jsonDecode(_shaka.state()) as Map<String, dynamic>;
      final List<AurisPlayerTrack> tracks = <AurisPlayerTrack>[];
      for (final dynamic raw in (json['tracks'] as List<dynamic>? ?? const [])) {
        final Map<String, dynamic> t = raw as Map<String, dynamic>;
        final String type = (t['type'] as String?) ?? '';
        tracks.add(AurisPlayerTrack(
          type: type,
          groupId: 0,
          index: (t['index'] as num?)?.toInt() ?? 0,
          selected: t['selected'] == true,
          language: (t['language'] as String?) ?? '',
          label: (t['label'] as String?) ?? '',
          codec: '',
          channels: 0,
          bitrate: 0,
          width: 0,
          height: 0,
          id: (t['id'] as String?) ?? '',
        ));
      }
      final String error = (json['error'] as String?) ?? '';
      next = AurisPlayerState(
        position: _durationOf((json['pos'] as num?)?.toDouble()),
        duration: _durationOf((json['dur'] as num?)?.toDouble()),
        buffer: _durationOf((json['buf'] as num?)?.toDouble()),
        playing: json['playing'] == true,
        buffering: json['buffering'] == true,
        completed: json['completed'] == true,
        width: (json['w'] as num?)?.toInt() ?? 0,
        height: (json['h'] as num?)?.toInt() ?? 0,
        rate: (json['rate'] as num?)?.toDouble() ?? 1.0,
        volume: (json['volume'] as num?)?.toDouble() ?? 100.0,
        tracks: tracks,
        live: json['live'] == true,
        error: error.isEmpty ? null : error,
      );
    } catch (e) {
      debugPrint('[ShakaPlayer] state parse error: $e');
      return;
    }
    _emit(next);
  }

  static Duration _durationOf(double? seconds) {
    if (seconds == null || !seconds.isFinite || seconds <= 0) {
      return Duration.zero;
    }
    return Duration(milliseconds: (seconds * 1000).round());
  }

  void _emit(AurisPlayerState next) {
    final AurisPlayerState prev = _state;
    _state = next;
    if (next.position != prev.position) streams.emitPosition(next.position);
    if (next.duration != prev.duration) streams.emitDuration(next.duration);
    if (next.buffer != prev.buffer) streams.emitBuffer(next.buffer);
    if (next.playing != prev.playing) streams.emitPlaying(next.playing);
    if (next.buffering != prev.buffering) streams.emitBuffering(next.buffering);
    if (next.completed != prev.completed) streams.emitCompleted(next.completed);
    if (next.width != prev.width) streams.emitWidth(next.width);
    if (next.height != prev.height) streams.emitHeight(next.height);
    if (next.rate != prev.rate) streams.emitRate(next.rate);
    if (next.volume != prev.volume) streams.emitVolume(next.volume);
    if (next.error != prev.error && next.error != null) {
      streams.emitError(next.error!);
    }
    final String a = jsonEncode(next.tracks.map((t) => '${t.type}:${t.id}:${t.selected}').toList());
    final String b = jsonEncode(prev.tracks.map((t) => '${t.type}:${t.id}:${t.selected}').toList());
    if (a != b) streams.emitTracks(next.tracks);
  }

  @override
  Future<void> openUrl(
    String url, {
    Map<String, String> headers = const {},
    bool play = true,
    String? mimeType,
  }) async {
    if (!_supported) {
      streams.emitError('Shaka Player no está disponible en este navegador');
      return;
    }
    attachToHost();
    // Cambios rápidos de episodio/servidor: solo el último load manda; los
    // rechazos de un load superado por otro no son errores de reproducción.
    final int seq = ++_openSeq;
    // Sin MIME explícito Shaka hace un `HEAD` al stream para adivinarlo. Los
    // proxies del backend (`/api/proxy/video?url=…`) no responden a HEAD y la
    // carga moría con `Shaka Error 4000` (y el `load` sin resolver).
    final String? type = mimeType ?? inferMimeType(url);
    // El puente JS conserva el `currentTime` del <video> al cargar con hls.js
    // (para no perder el punto en cambios de pista/calidad). En un stream
    // nuevo (p. ej. cambio de episodio) eso arrastraba la posición del
    // episodio anterior: se pone el video en 0 antes de cargar. La reanudación
    // del episodio nuevo la aplica CleanEmbeddedPlayer con el historial.
    if (url != _currentUrl) {
      _currentUrl = url;
      try {
        _shaka.pause();
        _shaka.seek(0);
      } catch (_) {}
    }
    try {
      await _shaka
          .load(url, jsonEncode(headers), type)
          .toDart
          .timeout(const Duration(seconds: 45));
      if (seq != _openSeq || _disposed) return;
      _loaded = true;
      _refresh();
      if (play) {
        _shaka.play();
      }
    } catch (e) {
      if (seq != _openSeq || _disposed) return;
      debugPrint('[ShakaPlayer] load error: $e');
      streams.emitError('No se pudo cargar el stream: $e');
    }
  }

  @override
  Future<void> play() async {
    if (_supported) _shaka.play();
  }

  @override
  Future<void> pause() async {
    if (_supported) _shaka.pause();
  }

  @override
  Future<void> stop() async {
    if (!_supported) return;
    _shaka.pause();
    _shaka.seek(0);
    _loaded = false;
    _emit(const AurisPlayerState());
  }

  @override
  Future<void> seek(Duration position) async {
    if (_supported) _shaka.seek(position.inMilliseconds / 1000.0);
  }

  @override
  Future<void> setRate(double rate) async {
    if (_supported) _shaka.setRate(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    if (_supported) _shaka.setVolume((volume.clamp(0, 100)) / 100.0);
  }

  @override
  Future<void> selectAudioTrack(int groupId, int trackIndex) async {
    if (_supported) _shaka.selectAudioTrack(trackIndex);
  }

  @override
  Future<void> selectTextTrack(int groupId, int trackIndex) async {
    if (_supported) _shaka.selectTextTrack(trackIndex);
  }

  @override
  Future<void> disableTextTracks() async {
    if (_supported) _shaka.disableTextTracks();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _loaded = false;
    _poll?.cancel();
    _poll = null;
    try {
      _shaka.dispose();
    } catch (_) {}
    if (identical(_current, this)) _current = null;
    streams.dispose();
  }

  /// Deduce el MIME de un stream a partir de su extensión real.
  ///
  /// Mira también dentro del parámetro `url=` de los proxies del backend, que
  /// es donde vive el nombre del fichero (`…/api/proxy/video?url=…%2Fvideo.mp4`).
  /// Devuelve `null` cuando no hay extensión reconocible: en ese caso Shaka
  /// conserva su propia detección.
  static String? inferMimeType(String url) {
    String target = url;
    for (int depth = 0; depth < 3; depth++) {
      final Uri? uri = Uri.tryParse(target);
      final String? nested = uri?.queryParameters['url'];
      if (nested == null || nested.isEmpty || nested == target) break;
      target = nested;
    }
    final String path = Uri.tryParse(target)?.path ?? target;
    final int dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return null;
    switch (path.substring(dot + 1).toLowerCase()) {
      case 'm3u8':
        return 'application/x-mpegurl';
      case 'mpd':
        return 'application/dash+xml';
      case 'mp4':
      case 'm4v':
      case 'mov':
        return 'video/mp4';
      case 'webm':
        return 'video/webm';
      case 'ts':
        return 'video/mp2t';
      case 'mp3':
        return 'audio/mpeg';
      default:
        return null;
    }
  }

  @override
  bool get isCreated => _loaded;

  @override
  String get engineName => 'shaka';
}

/// Superficie del reproductor (el `<video>` que Shaka pinta).
class ShakaVideoSurface extends StatefulWidget {
  const ShakaVideoSurface({super.key, required this.aspectRatio});

  final double aspectRatio;

  @override
  State<ShakaVideoSurface> createState() => _ShakaVideoSurfaceState();
}

class _ShakaVideoSurfaceState extends State<ShakaVideoSurface> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ShakaPlayer.attachCurrentHost();
    });
  }

  @override
  Widget build(BuildContext context) {
    // El elemento se ajusta dentro del hueco con la relación de aspecto real,
    // igual que hacía la textura de media_kit.
    return Center(
      child: AspectRatio(
        aspectRatio: widget.aspectRatio <= 0 ? 16 / 9 : widget.aspectRatio,
        child: const HtmlElementView(viewType: ShakaPlayer.viewType),
      ),
    );
  }
}

/// Instala Shaka como motor de la app Web y conecta la superficie de vídeo.
void installShakaEngine() {
  ShakaPlayer.ensureViewFactory();
  AurisPlayerFactory.register(() => ShakaPlayer());
  WebVideoSurface.builder = ({
    required double aspectRatio,
    Key? key,
  }) {
    return ShakaVideoSurface(
      key: key,
      aspectRatio: aspectRatio,
    );
  };
}
