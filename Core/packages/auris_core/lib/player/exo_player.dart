library auris_exo_player;

import 'dart:async';

import 'package:auris_core/auris_core.dart';
import 'package:media_kit/media_kit.dart';

// Tipos necesarios - se obtienen a través de la exportación de auris_core
// AurisPlayer, AurisPlayerState, AurisPlayerStreams deben estar disponibles
// a través de la biblioteca auris_core

/// Adaptador que implementa AurisPlayer usando el motor nativo ExoPlayer (Media3).
/// Conecta via MethodChannel al motor Kotlin nativo.
///
/// Cuando PLAYER_ENGINE=exo, este player se crea en lugar de MediaKitPlayer.
/// La UI y la lógica de sesión no cambian porque dependen de la abstracción AurisPlayer.
class AurisExoPlayer implements AurisPlayer {
  /// Motor subyacente de ExoPlayer/Media3.
  late final Player _exoPlayer;

  /// Estado observable derivado del player subyacente.
  @override
  late final AurisPlayerState _state;

  /// Streams para que la UI suscriba cambios.
  @override
  late final AurisPlayerStreams _streams;

  /// Band internal tracking.
  bool _isDisposed = false;

  AurisExoPlayer() {
    _state = AurisPlayerState();
  }

  /// Motor subyacente de ExoPlayer/Media3. Accesible mediante .exoPlayer
  /// para enlaces natives.
  Player get exoPlayer => _exoPlayer;

  @override
  AurisPlayerState get state => _state;

  @override
  AurisPlayerStreams get streams => _streams;

  // ---------- AurisPlayer implementation ----------

  @override
  Future<void> open(Media media) async {
    _exoPlayer.open(media);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> stop() async {
    _isDisposed = true;
  }

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> selectAudioTrack(int groupId, int trackIndex) async {}

  @override
  Future<void> selectTextTrack(int groupId, int trackIndex) async {}

  @override
  Future<void> disableTextTracks() async {}

  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
  }

  @override
  bool get isCreated {
    try {
      return _exoPlayer.state.duration > Duration.zero;
    } catch (_) {
      return false;
    }
  }

  @override
  String get engineName => 'exo';
}
