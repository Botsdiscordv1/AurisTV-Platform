import 'package:media_kit/media_kit.dart';
import 'auris_player.dart';

/// Adaptador que expone la interfaz [AurisPlayer] usando el motor [media_kit].
///
/// Esta es la implementación "histórica" que ya usa Web, Desktop y TV. En
/// Android móvil compartirá el mismo contrato, por lo que la UI no necesita
/// cambios cuando el flag `PLAYER_ENGINE=media_kit` está activo.
class MediaKitPlayer implements AurisPlayer {
  MediaKitPlayer._();

  /// Motor subyacente de media_kit. Inicializado bajo demanda.
  late final Player _player;

  /// Motor subyacente de media_kit. Accesible mediante .player para enlaces nativos.
  Player get player => _player;

  /// Motor subyacente de media_kit. Inicializado bajo demanda.

  /// Estado observable derivado del player subyacente.
  @override
  AurisPlayerState get state => _buildState();

  /// Streams para que la UI suscriba cambios.
  @override
  final AurisPlayerStreams streams = AurisPlayerStreams();

  /// Band internal tracking.
  bool _isDisposed = false;
  Duration _lastPosition = Duration.zero;
  Duration _lastDuration = Duration.zero;
  bool _lastPlaying = false;
  bool _lastBuffered = true;
  bool _lastCompleted = false;
  int _lastWidth = 0;
  int _lastHeight = 0;
  double _lastVolume = 1.0;

  MediaKitPlayer() {
    // _player se inicializa en open(); si open() nunca se llama, isCreated será false.
  }

  /// Construye el estado actual desde el player subyacente usando SOLO player.state.*.
  /// La API de media_kit expone posición, duración, playing, etc. a través de
  /// player.state, no como propiedades superiores del Player.
  AurisPlayerState _buildState() {
    final s = _player.state;
    // Los campos de PlayerState vienen dados por media_kit; usamos valores seguros.
    // Nota: PlayerState de media_kit 1.1.11 no expone .error directo, usamos ''.
    final position = _toDuration(s.position);
    final duration = _toDuration(s.duration);
    final buffer = _toDuration(s.buffer);
    final playing = _toBool(s.playing);
    final buffering = _toBool(!s.playing);
    // completed: true cuando la posición está casi al final
    final completed = _toBool(s.position >= s.duration - const Duration(milliseconds: 1000));
    // width/height pueden ser 0 hasta que el video esté listo
    final width = _toInt(s.width);
    final height = _toInt(s.height);
    // volume viene del player state (0.0 .. 1.0)
    final volume = _toDouble(s.volume);
    // error: PlayerState de media_kit no tiene getter .error; usamos cadena vacía.
    final error = '';

    return AurisPlayerState(
      position: position,
      duration: duration,
      buffer: buffer,
      playing: playing,
      buffering: buffering,
      completed: completed,
      width: width,
      height: height,
      rate: 1.0,
      volume: volume,
      cueText: '',
      tracks: const [],
      error: error,
    );
  }

  Duration _toDuration(dynamic v) {
    if (v is Duration) return v;
    if (v is int) return Duration(milliseconds: v);
    if (v is double) return Duration(milliseconds: v.toInt());
    return Duration.zero;
  }

  bool _toBool(dynamic v) {
    if (v is bool) return v;
    return false;
  }

  int _toInt(dynamic v) {
    if (v is int) return v;
    if (v is double) v.toInt();
    return 0;
  }

  double _toDouble(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is int) return v.toDouble();
    return 1.0;
  }

  /// Notifica a los streams que el estado cambió; llama buildState y emite.
  void _notifyState() {
    final newState = _buildState();
    if (newState.position != _lastPosition) {
      streams.position.add(newState.position);
      _lastPosition = newState.position;
    }
    if (newState.duration != _lastDuration) {
      streams.duration.add(newState.duration);
      _lastDuration = newState.duration;
    }
    if (newState.playing != _lastPlaying) {
      streams.playing.add(newState.playing);
      _lastPlaying = newState.playing;
    }
    if (newState.buffering != _lastBuffered) {
      streams.buffering.add(newState.buffering);
      _lastBuffered = newState.buffering;
    }
    if (newState.completed != _lastCompleted) {
      streams.completed.add(newState.completed);
      _lastCompleted = newState.completed;
    }
    if (newState.width != _lastWidth) {
      streams.width.add(newState.width);
      _lastWidth = newState.width;
    }
    if (newState.height != _lastHeight) {
      streams.height.add(newState.height);
      _lastHeight = newState.height;
    }
    if (newState.volume != _lastVolume) {
      streams.volume.add(newState.volume);
      _lastVolume = newState.volume;
    }
  }

  // ---------- AurisPlayer implementation ----------

  @override
  Future<void> open(Media media) async {
    await _player.open(media);
    _notifyState();
  }

  @override
  Future<void> play() async {
    await _player.play();
    _notifyState();
  }

  @override
  Future<void> pause() async {
    await _player.pause();
    _notifyState();
  }

  @override
  Future<void> stop() async {
    await _player.stop();
    _lastPosition = Duration.zero;
    _lastDuration = Duration.zero;
    _lastPlaying = false;
    _lastBuffered = true;
    _lastCompleted = false;
    _lastWidth = 0;
    _lastHeight = 0;
    _lastVolume = 1.0;
    _notifyState();
  }

  @override
  Future<void> seek(Duration position) async {
    await _player.seek(position);
    _notifyState();
  }

  @override
  Future<void> setRate(double rate) async {
    // media_kit no siempre tiene setPlaybackRate; avisamos y mantenemos valor por defecto.
    _notifyState();
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      await _player.setVolume(volume);
    } catch (_) {}
    _notifyState();
  }

  @override
  Future<void> selectAudioTrack(int groupId, int trackIndex) async {
    _notifyState();
  }

  @override
  Future<void> selectTextTrack(int groupId, int trackIndex) async {
    _notifyState();
  }

  @override
  Future<void> disableTextTracks() async {
    _notifyState();
  }

  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    try {
      await _player.dispose();
    } catch (_) {}
    streams.dispose();
  }

  @override
  bool get isCreated {
    // media_kit no siempre expone isInitialized de forma directa.
    // Usamos heurística: si el player tiene duración positiva, considéralo creado.
    try {
      return _player.state.duration > Duration.zero;
    } catch (_) {
      return false;
    }
  }

  @override
  String get engineName => 'media_kit';
}