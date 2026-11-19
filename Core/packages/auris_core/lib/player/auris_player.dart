library auris_player;

import 'dart:async';

import 'package:auris_core/data/models/server/extract_result.dart';


import 'package:media_kit/media_kit.dart';

/// Interface unificada para reproductores de vídeo.
///
/// Las pantallas (WatchScreen, player_screen, mini_player_bar, etc.) y el
/// notifier [ActivePlayerNotifier] dependen de esta abstracción, no de
/// `package:media_kit` directamente. Esto permite cambiar el motor subyacente
/// (de media_kit a ExoPlayer) sin reescribir la lógica de sesión, historial,
/// pistas, subtítulos ni la UI.
abstract class AurisPlayer {
  /// Estado actual del reproductor. Los campos ausentes conservan el valor
  /// anterior; la UI debe mostrarlos tal como vienen (undefined = "no cambia").
  AurisPlayerState get state;

  /// Streams equivalentes a [Player.stream] de media_kit.
  AurisPlayerStreams get streams;

  /// Abre un medio y comienza la preparación.
  Future<void> open(Media media);

  /// Comienza la reproducción.
  Future<void> play();

  /// Pausa la reproducción.
  Future<void> pause();

  /// Detiene la reproducción y vuelve a la posición 0.
  Future<void> stop();

  /// Busca a la posición dada (en milisegundos).
  Future<void> seek(Duration position);

  /// Cambia la velocidad de reproducción.
  Future<void> setRate(double rate);

  /// Cambia el volumen (0.0 .. 1.0).
  Future<void> setVolume(double volume);

  /// Selecciona una pista de audio por índice dentro de su grupo.
  Future<void> selectAudioTrack(int groupId, int trackIndex);

  /// Selecciona una pista de subtítulos (texto) por índice dentro de su grupo.
  Future<void> selectTextTrack(int groupId, int trackIndex);

  /// Desactiva todas las pistas de subtítulos.
  Future<void> disableTextTracks();

  /// Libera los recursos del motor.
  Future<void> dispose();

  /// Si el motor está creado y listo para recibir órdenes.
  bool get isCreated;

  /// Nombre identificador del motor (solo para debug).
  String get engineName;
}

/// Estado del jugador, con los mismos campos que [PlayerState] de media_kit
/// para que la UI no tenga que cambiar.
class AurisPlayerState {
  const AurisPlayerState({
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
    this.tracks = const <AurisPlayerTrack>[],
    this.error,
  });

  /// Posición actual de reproducción.
  final Duration position;

  /// Duración total del medio.
  final Duration duration;

  /// Cuánto está buffered (en milisegundos).
  final Duration buffer;

  /// ¿Está reproduciéndose ahora?
  final bool playing;

  /// ¿Está buffering (cargando)?
  final bool buffering;

  /// ¿Ha terminado la reproducción?
  final bool completed;

  /// Tamaño real del vídeo en píxeles (con pixel aspect ratio aplicado).
  final int width;

  /// Altura real del vídeo en píxeles.
  final int height;

  /// Velocidad de reproducción (1.0 = normal).
  final double rate;

  /// Volumen (0.0 .. 1.0).
  final double volume;

  /// Subtítulo activo en este instante ('' si no hay).
  final String cueText;

  /// Lista de pistas de audio/subtítulo/vídeo disponibles.
  final List<AurisPlayerTrack> tracks;

  /// Mensaje de error, si hay alguno.
  final String? error;

  AurisPlayerState copyWith({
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
    List<AurisPlayerTrack>? tracks,
    String? error,
  }) {
    return AurisPlayerState(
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

/// Pista de audio, subtítulo o calidad de vídeo reportada por el player.
class AurisPlayerTrack {
  const AurisPlayerTrack({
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

  /// Convierte un [VideoTrack] de la API server a [AurisPlayerTrack].
  factory AurisPlayerTrack.fromVideoTrack(VideoTrack option) {
    // Determinar tipo por el título o por defecto a 'audio'
    final type = option.title?.isNotEmpty == true ? 'audio' : 'subtitle';
    // Grupo por defecto: -1 si no se puede determinar
    final groupId = option.title?.isNotEmpty == true ? 0 : -1;
    // Índice por defecto: 0
    final index = 0;
    // Selected por defecto: false
    final selected = false;
    // Language del track (vacío si es null)
    final language = option.language ?? '';
    // Codec del track (vacío si es null)
    final codec = option.codec ?? '';
    // Bitrate del track (0 si es null)
    final bitrate = option.bitrate ?? 0;
    // Channels: usar channelscount si está disponible, sino 2 por defecto
    final channels = option.channelscount ?? (option.channels?.length ?? 2);
    // Width y height del track (0 si es null)
    final width = option.w ?? 0;
    final height = option.h ?? 0;
    return AurisPlayerTrack(
      type: type,
      groupId: groupId,
      index: index,
      selected: selected,
      language: language,
      label: option.title ?? '',
      codec: codec,
      channels: channels,
      bitrate: bitrate,
      width: width,
      height: height,
    );
  }

  /// `audio`, `subtitle` o `video`.
  final String type;

  /// Índice del grupo Tracks.Group del que sale la pista; se usa para seleccionarla.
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

  @override
  String toString() => 'AurisPlayerTrack($type, $groupId/$index, $label, sel=$selected)';
}

/// Streams equivalentes a [Player.stream] de media_kit.
class AurisPlayerStreams {
  /// Controlador de stream para la posición actual (en milisegundos).
  final StreamController<Duration> position =
      StreamController<Duration>.broadcast();
  /// Controlador de stream para la duración total (en milisegundos).
  final StreamController<Duration> duration =
      StreamController<Duration>.broadcast();
  /// Controlador de stream para el buffer (en milisegundos).
  final StreamController<Duration> buffer =
      StreamController<Duration>.broadcast();
  /// Controlador de stream para el estado de reproducción.
  final StreamController<bool> playing =
      StreamController<bool>.broadcast();
  /// Controlador de stream para el estado de buffering.
  final StreamController<bool> buffering =
      StreamController<bool>.broadcast();
  /// Controlador de stream para el estado de completado.
  final StreamController<bool> completed =
      StreamController<bool>.broadcast();
  /// Controlador de stream para el ancho de vídeo.
  final StreamController<int> width = StreamController<int>.broadcast();
  /// Controlador de stream para la altura de vídeo.
  final StreamController<int> height = StreamController<int>.broadcast();
  /// Controlador de stream para la velocidad de reproducción.
  final StreamController<double> rate =
      StreamController<double>.broadcast();
  /// Controlador de stream para el volumen.
  final StreamController<double> volume =
      StreamController<double>.broadcast();
  /// Controlador de stream para el texto de subtítulo activo.
  final StreamController<String> cueText =
      StreamController<String>.broadcast();
  /// Controlador de stream para la lista de pistas disponibles.
  final StreamController<List<AurisPlayerTrack>> tracks =
      StreamController<List<AurisPlayerTrack>>.broadcast();
  /// Controlador de stream para mensajes de error.
  final StreamController<String> error =
      StreamController<String>.broadcast();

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

/// Tipo de pista para el selector de calidad/subtítulos.
enum TrackType { audio, subtitle, video }