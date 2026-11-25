import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../../core/config/player_config.dart';

/// Configuración del motor de reproducción de Android.
///
/// Cambia [kSelectedPlayerEngine] en `core/config/player_config.dart`
/// para alternar entre 'exo' (Media3) y 'media_kit' (MPV).
class ExoPlayerConfig {
  ExoPlayerConfig._();

  static const String engine = kSelectedPlayerEngine;

  /// `true` cuando la configuración pide el motor nativo ExoPlayer.
  static bool get useExoPlayer => engine == 'exo';
}

/// Pista (audio, subtítulo o calidad de vídeo) reportada por ExoPlayer.
class ExoPlayerTrack {
  const ExoPlayerTrack({
    required this.type,
    required this.groupId,
    required this.index,
    required this.selected,
    required this.language,
    required this.label,
    required this.codec,
    required this.channels,
    required this.bitrate,
    required this.width,
    required this.height,
  });

  /// `audio`, `subtitle` o `video`.
  final String type;

  /// Grupo Tracks.Group del que sale la pista; se usa para seleccionarla.
  final int groupId;

  /// Índice dentro del grupo.
  final int index;

  final bool selected;
  final String language;
  final String label;
  final String codec;
  final int channels;
  final int bitrate;
  final int width;
  final int height;

  bool get isAudio => type == 'audio';
  bool get isSubtitle => type == 'subtitle';
  bool get isVideo => type == 'video';

  String get displayLabel {
    if (label.isNotEmpty) return label;
    if (language.isNotEmpty) return language.toUpperCase();
    if (isVideo && width > 0 && height > 0) return '${height}p';
    return isAudio ? 'Audio' : 'Subtítulo';
  }

  /// Agrupador para el selector de calidad (height o bitrate).
  int get qualityHeight => height;

  static ExoPlayerTrack fromMap(Map<Object?, Object?> map) {
    return ExoPlayerTrack(
      type: (map['type'] as String?) ?? '',
      groupId: (map['groupId'] as num?)?.toInt() ?? -1,
      index: (map['index'] as num?)?.toInt() ?? -1,
      selected: (map['selected'] as bool?) ?? false,
      language: (map['language'] as String?) ?? '',
      label: (map['label'] as String?) ?? '',
      codec: (map['codec'] as String?) ?? '',
      channels: (map['channels'] as num?)?.toInt() ?? 0,
      bitrate: (map['bitrate'] as num?)?.toInt() ?? 0,
      width: (map['width'] as num?)?.toInt() ?? 0,
      height: (map['height'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  String toString() => 'ExoPlayerTrack($type, $groupId/$index, $label, sel=$selected)';
}

/// Estado observable del motor, con los mismos nombres que el `PlayerState` de
/// media_kit para que la UI no cambie.
class ExoPlayerState {
  const ExoPlayerState({
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffer = Duration.zero,
    this.playing = false,
    this.buffering = true,
    this.completed = false,
    this.width = 0,
    this.height = 0,
    this.rate = 1.0,
    this.volume = 1.0,
    this.cueText = '',
    this.tracks = const <ExoPlayerTrack>[],
    this.error,
  });

  final Duration position;
  final Duration duration;
  final Duration buffer;
  final bool playing;
  final bool buffering;
  final bool completed;

  /// Tamaño real del vídeo en píxeles (ya con pixel aspect ratio aplicado).
  final int width;
  final int height;

  final double rate;
  final double volume;

  /// Subtítulo activo en este instante ('' si no hay).
  final String cueText;

  final List<ExoPlayerTrack> tracks;
  final String? error;

  List<ExoPlayerTrack> get audioTracks =>
      tracks.where((t) => t.isAudio).toList(growable: false);

  List<ExoPlayerTrack> get subtitleTracks =>
      tracks.where((t) => t.isSubtitle).toList(growable: false);

  List<ExoPlayerTrack> get videoTracks =>
      tracks.where((t) => t.isVideo).toList(growable: false);

  ExoPlayerTrack? get selectedAudio => _firstSelected(audioTracks);

  ExoPlayerTrack? get selectedSubtitle => _firstSelected(subtitleTracks);

  static ExoPlayerTrack? _firstSelected(List<ExoPlayerTrack> tracks) {
    for (final ExoPlayerTrack track in tracks) {
      if (track.selected) return track;
    }
    return null;
  }

  ExoPlayerState copyWith({
    Duration? position,
    Duration? duration,
    Duration? buffer,
    bool? playing,
    bool? buffering,
    bool? completed,
    int? width,
    int? height,
    double? rate,
    double? volume,
    String? cueText,
    List<ExoPlayerTrack>? tracks,
    String? error,
  }) {
    return ExoPlayerState(
      position: position ?? this.position,
      duration: duration ?? this.duration,
      buffer: buffer ?? this.buffer,
      playing: playing ?? this.playing,
      buffering: buffering ?? this.buffering,
      completed: completed ?? this.completed,
      width: width ?? this.width,
      height: height ?? this.height,
      rate: rate ?? this.rate,
      volume: volume ?? this.volume,
      cueText: cueText ?? this.cueText,
      tracks: tracks ?? this.tracks,
      error: error ?? this.error,
    );
  }
}

/// Streams equivalentes a `Player.stream` de media_kit.
class ExoPlayerStreams {
  final StreamController<Duration> position = StreamController.broadcast();
  final StreamController<Duration> duration = StreamController.broadcast();
  final StreamController<Duration> buffer = StreamController.broadcast();
  final StreamController<bool> playing = StreamController.broadcast();
  final StreamController<bool> buffering = StreamController.broadcast();
  final StreamController<bool> completed = StreamController.broadcast();
  final StreamController<int> width = StreamController.broadcast();
  final StreamController<int> height = StreamController.broadcast();
  final StreamController<double> rate = StreamController.broadcast();
  final StreamController<double> volume = StreamController.broadcast();
  final StreamController<String> cueText = StreamController.broadcast();
  final StreamController<List<ExoPlayerTrack>> tracks = StreamController.broadcast();
  final StreamController<String> error = StreamController.broadcast();

  void dispose() {
    position.close();
    duration.close();
    buffer.close();
    playing.close();
    buffering.close();
    completed.close();
    width.close();
    height.close();
    rate.close();
    volume.close();
    cueText.close();
    tracks.close();
    error.close();
  }
}

/// Reproductor nativo Android (Media3 / ExoPlayer) con la forma del player de
/// media_kit. Cada instancia vive en el proceso pero su motor Kotlin se crea
/// explícitamente con [open] y se libera con [dispose].
class AurisExoPlayer {
  AurisExoPlayer() : id = _nextId++;

  final int id;
  ExoPlayerState _state = const ExoPlayerState();
  final ExoPlayerStreams streams = ExoPlayerStreams();

  static const MethodChannel _channel = MethodChannel('auris/exo_player');
  static final Map<int, AurisExoPlayer> _instances = <int, AurisExoPlayer>{};
  static int _nextId = 1;
  static bool _handlerInstalled = false;

  /// Motor que está reproduciendo ahora mismo (el último abierto y aún vivo).
  ///
  /// Lo usa la ventana PiP: al entrar, el árbol se sustituye por
  /// `PipVideoContainer` y la pantalla del reproductor se desmonta, pero el
  /// motor nativo sigue sonando. Sin esta referencia el PiP no tenía superficie
  /// que montar y caía al póster del episodio (vídeo estático).
  static final ValueNotifier<AurisExoPlayer?> active =
      ValueNotifier<AurisExoPlayer?>(null);

  bool _created = false;
  bool _disposed = false;
  bool _seeking = false;

  ExoPlayerState get state => _state;

  bool get isCreated => _created;

  static void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      final args = call.arguments;
      if (args is! Map) return;
      final int? playerId = (args['playerId'] as num?)?.toInt();
      final AurisExoPlayer? player = playerId == null ? null : _instances[playerId];
      if (player == null) return;
      switch (call.method) {
        case 'onState':
          player._applyState(args.cast<Object?, Object?>());
          break;
      }
    });
  }

  Future<void> _invoke(String method, [Map<String, Object?> extra = const {}]) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>(method, <String, Object?>{
        'playerId': id,
        ...extra,
      });
    } on PlatformException catch (e) {
      _error('$method: ${e.message}');
    } on MissingPluginException {
      _error('canal auris/exo_player no disponible');
    }
  }

  /// Crea el motor Kotlin y abre la URL con sus headers HTTP.
  ///
  /// [headers] viaja a `DefaultHttpDataSource` (Referer, Cookie, User-Agent),
  /// que es lo que mpv recibía como `referrer`/`user-agent`.
  Future<void> open(
    String url, {
    Map<String, String> headers = const <String, String>{},
    Duration startAt = Duration.zero,
    bool autoplay = true,
  }) async {
    _installHandler();
    _instances[id] = this;
    active.value = this;
    if (!_created) {
      _created = true;
      await _invoke('create');
    }
    await _invoke('open', <String, Object?>{
      'url': url,
      'headers': headers,
      'startMs': startAt.inMilliseconds,
      'autoplay': autoplay,
    });
  }

  Future<void> play() => _invoke('play');

  Future<void> pause() => _invoke('pause');

  Future<void> playOrPause() async {
    if (_state.playing) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> stop() => _invoke('stop');

  Future<void> seek(Duration position) async {
    _seeking = true;
    _publishPosition(position);
    await _invoke('seek', <String, Object?>{'positionMs': position.inMilliseconds});
    // El tick nativo confirma la nueva posición; se libera el flag al volver.
    Timer(const Duration(milliseconds: 900), () => _seeking = false);
  }

  Future<void> setRate(double rate) => _invoke('setRate', <String, Object?>{'rate': rate});

  Future<void> setVolume(double volume) =>
      _invoke('setVolume', <String, Object?>{'volume': volume.clamp(0.0, 1.0)});

  /// Ritmo del tick de estado del motor nativo (ms).
  ///
  /// Con los controles ocultos no hace falta 4 Hz de posición: bajarlo a 1 Hz
  /// reduce a la mitad el puente Kotlin→Dart y los repintados del timeline.
  Future<void> setTickMs(int ms) =>
      _invoke('setTickMs', <String, Object?>{'ms': ms});

  /// Boost de volumen por encima del 100% (LoudnessEnhancer nativo).
  ///
  /// Solo lo usa el fullscreen del embed y no toca el volumen del sistema:
  /// [gainMb] son milibelios extra (600 mB ≈ 200% percibido).
  Future<void> setBoost(bool enabled, {int gainMb = 600}) =>
      _invoke('setBoost', <String, Object?>{
        'enabled': enabled,
        'gainMb': gainMb,
      });

  /// ExoPlayer no separa tono de velocidad sin un AudioProcessor.
  Future<void> setPitch(double pitch) async {}

  Future<void> selectAudioTrack(ExoPlayerTrack track) =>
      _invoke('selectAudioTrack', <String, Object?>{
        'groupId': track.groupId,
        'index': track.index,
      });

  Future<void> selectSubtitleTrack(ExoPlayerTrack track) =>
      _invoke('selectTextTrack', <String, Object?>{
        'groupId': track.groupId,
        'index': track.index,
      });

  Future<void> disableSubtitles() => _invoke('disableTextTracks');

  /// El nativo manda ticks parciales (posición/buffer) y estados completos
  /// (pistas, subtítulo, error). Los campos ausentes conservan el valor previo.
  void _applyState(Map<Object?, Object?> map) {
    Duration dur(String key, Duration fallback) {
      final Object? raw = map[key];
      return raw is num ? Duration(milliseconds: raw.toInt()) : fallback;
    }

    bool flag(String key, bool fallback) => (map[key] as bool?) ?? fallback;

    final Object? rawTracks = map['tracks'];
    final List<ExoPlayerTrack> tracks = rawTracks is List
        ? rawTracks
            .whereType<Map<Object?, Object?>>()
            .map(ExoPlayerTrack.fromMap)
            .toList(growable: false)
        : _state.tracks;

    _publish(ExoPlayerState(
      position: dur('positionMs', _state.position),
      duration: dur('durationMs', _state.duration),
      buffer: dur('bufferedMs', _state.buffer),
      playing: flag('playing', _state.playing),
      buffering: flag('buffering', _state.buffering),
      completed: flag('completed', _state.completed),
      width: (map['width'] as num?)?.toInt() ?? _state.width,
      height: (map['height'] as num?)?.toInt() ?? _state.height,
      rate: (map['rate'] as num?)?.toDouble() ?? _state.rate,
      volume: (map['volume'] as num?)?.toDouble() ?? _state.volume,
      cueText: (map['cueText'] as String?) ?? _state.cueText,
      tracks: tracks,
      error: map.containsKey('error') ? map['error'] as String? : _state.error,
    ));
  }

  void _publish(ExoPlayerState next) {
    final ExoPlayerState prev = _state;
    _state = next;

    if (prev.playing != next.playing) streams.playing.add(next.playing);
    if (prev.buffering != next.buffering) streams.buffering.add(next.buffering);
    if (prev.completed != next.completed) streams.completed.add(next.completed);
    if (prev.duration != next.duration) streams.duration.add(next.duration);
    if (prev.buffer != next.buffer) streams.buffer.add(next.buffer);
    if (prev.width != next.width) streams.width.add(next.width);
    if (prev.height != next.height) streams.height.add(next.height);
    if (prev.rate != next.rate) streams.rate.add(next.rate);
    if (prev.volume != next.volume) streams.volume.add(next.volume);
    if (prev.cueText != next.cueText) streams.cueText.add(next.cueText);
    if (!_sameTracks(prev.tracks, next.tracks)) streams.tracks.add(next.tracks);

    if (!_seeking && prev.position != next.position) {
      streams.position.add(next.position);
    }
  }

  void _publishPosition(Duration position) {
    _state = _state.copyWith(position: position);
    streams.position.add(position);
  }

  void _error(String message) {
    debugPrint('[ExoPlayer] $message');
    _state = _state.copyWith(error: message);
    streams.error.add(message);
  }

  static bool _sameTracks(List<ExoPlayerTrack> a, List<ExoPlayerTrack> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i].groupId != b[i].groupId ||
          a[i].index != b[i].index ||
          a[i].selected != b[i].selected) {
        return false;
      }
    }
    return true;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _instances.remove(id);
    if (identical(active.value, this)) active.value = null;
    _invoke('dispose');
    streams.dispose();
  }
}
