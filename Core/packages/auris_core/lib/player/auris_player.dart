library auris_player;

import 'dart:async';

/// Interface unificada para reproductores de vídeo.
///
/// Las pantallas (WatchScreen, clean_embedded_player, mini_player_bar, etc.) y
/// el notifier [ActivePlayerNotifier] dependen de esta abstracción, no de un
/// motor concreto. Esto permite cambiar el motor subyacente sin reescribir la
/// lógica de sesión, historial, pistas, subtítulos ni la UI:
///
/// * **Web** → `ShakaPlayer` (Shaka Player sobre MSE/EME, el motor nativo del
///   navegador). HLS/DASH adaptativos, calidades reales y subtítulos del
///   contenedor.
/// * **Android / iOS / Desktop** → `MediaKitPlayer` (mpv).
abstract class AurisPlayer {
  /// Estado actual del reproductor.
  AurisPlayerState get state;

  /// Streams de cambios del reproductor.
  AurisPlayerStreams get streams;

  /// Abre una URL de stream y comienza la preparación.
  ///
  /// [headers] se aplican como cabeceras HTTP de la petición del medio (en Web
  /// requieren que el servidor permita CORS para esas cabeceras).
  Future<void> openUrl(
    String url, {
    Map<String, String> headers = const {},
    bool play = true,
    String? mimeType,
  });

  /// Comienza la reproducción.
  Future<void> play();

  /// Pausa la reproducción.
  Future<void> pause();

  /// Detiene la reproducción y vuelve a la posición 0.
  Future<void> stop();

  /// Busca a la posición dada.
  Future<void> seek(Duration position);

  /// Cambia la velocidad de reproducción.
  Future<void> setRate(double rate);

  /// Cambia el volumen en la escala **0..100** (100 = máximo del medio; el
  /// boost por encima de 100 se aplica fuera del motor).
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

/// Estado del jugador que consume la UI.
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
    this.volume = 100.0,
    this.cueText = '',
    this.tracks = const <AurisPlayerTrack>[],
    this.live = false,
    this.error,
  });

  /// Posición actual de reproducción.
  final Duration position;

  /// Duración total del medio.
  final Duration duration;

  /// Cuánto está bufferizado.
  final Duration buffer;

  /// ¿Está reproduciéndose ahora?
  final bool playing;

  /// ¿Está buffering (cargando)?
  final bool buffering;

  /// ¿Ha terminado la reproducción?
  final bool completed;

  /// Ancho real del vídeo en píxeles.
  final int width;

  /// Alto real del vídeo en píxeles.
  final int height;

  /// Velocidad de reproducción (1.0 = normal).
  final double rate;

  /// Volumen (0..100).
  final double volume;

  /// Subtítulo activo en este instante ('' si no hay).
  final String cueText;

  /// Pistas de audio/subtítulo disponibles.
  final List<AurisPlayerTrack> tracks;

  /// ¿Es un directo?
  final bool live;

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
    bool? live,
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
      live: live ?? this.live,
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
    this.id = '',
  });

  /// `audio`, `subtitle` o `video`.
  final String type;

  /// Índice del grupo del que sale la pista; se usa para seleccionarla.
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

  /// Identificador de la pista dentro del motor (id de Shaka, id de mpv...).
  final String id;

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
  String toString() =>
      'AurisPlayerTrack($type, $groupId/$index, $label, sel=$selected)';
}

/// Canal de eventos del motor: la UI solo puede escuchar; emitir es
/// responsabilidad del motor ([AurisPlayerStreams]).
class _EngineChannel<T> {
  final StreamController<T> _controller = StreamController<T>.broadcast();

  Stream<T> get stream => _controller.stream;

  void add(T value) {
    if (!_controller.isClosed) _controller.add(value);
  }

  void close() => _controller.close();
}

/// Streams de cambios del reproductor.
class AurisPlayerStreams {
  final _EngineChannel<Duration> _position = _EngineChannel<Duration>();
  final _EngineChannel<Duration> _duration = _EngineChannel<Duration>();
  final _EngineChannel<Duration> _buffer = _EngineChannel<Duration>();
  final _EngineChannel<bool> _playing = _EngineChannel<bool>();
  final _EngineChannel<bool> _buffering = _EngineChannel<bool>();
  final _EngineChannel<bool> _completed = _EngineChannel<bool>();
  final _EngineChannel<int> _width = _EngineChannel<int>();
  final _EngineChannel<int> _height = _EngineChannel<int>();
  final _EngineChannel<double> _rate = _EngineChannel<double>();
  final _EngineChannel<double> _volume = _EngineChannel<double>();
  final _EngineChannel<String> _cueText = _EngineChannel<String>();
  final _EngineChannel<List<AurisPlayerTrack>> _tracks =
      _EngineChannel<List<AurisPlayerTrack>>();
  final _EngineChannel<String> _error = _EngineChannel<String>();

  Stream<Duration> get position => _position.stream;
  Stream<Duration> get duration => _duration.stream;
  Stream<Duration> get buffer => _buffer.stream;
  Stream<bool> get playing => _playing.stream;
  Stream<bool> get buffering => _buffering.stream;
  Stream<bool> get completed => _completed.stream;
  Stream<int> get width => _width.stream;
  Stream<int> get height => _height.stream;
  Stream<double> get rate => _rate.stream;
  Stream<double> get volume => _volume.stream;
  Stream<String> get cueText => _cueText.stream;
  Stream<List<AurisPlayerTrack>> get tracks => _tracks.stream;
  Stream<String> get error => _error.stream;

  void emitPosition(Duration value) => _position.add(value);
  void emitDuration(Duration value) => _duration.add(value);
  void emitBuffer(Duration value) => _buffer.add(value);
  void emitPlaying(bool value) => _playing.add(value);
  void emitBuffering(bool value) => _buffering.add(value);
  void emitCompleted(bool value) => _completed.add(value);
  void emitWidth(int value) => _width.add(value);
  void emitHeight(int value) => _height.add(value);
  void emitRate(double value) => _rate.add(value);
  void emitVolume(double value) => _volume.add(value);
  void emitCueText(String value) => _cueText.add(value);
  void emitTracks(List<AurisPlayerTrack> value) => _tracks.add(value);
  void emitError(String value) => _error.add(value);

  void dispose() {
    _position.close();
    _duration.close();
    _buffer.close();
    _playing.close();
    _buffering.close();
    _completed.close();
    _width.close();
    _height.close();
    _rate.close();
    _volume.close();
    _cueText.close();
    _tracks.close();
    _error.close();
  }
}

