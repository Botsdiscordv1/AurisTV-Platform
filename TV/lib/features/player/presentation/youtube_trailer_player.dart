import 'package:auris_core/auris_core.dart';
import 'package:flutter/material.dart';

/// Tráiler de YouTube en TV.
///
/// Antes montaba aquí su propio WebView cargando `youtube.com/embed` con
/// `origin=https://www.youtube.com`: el origen no coincidía con el de la página
/// y YouTube respondía error 152 ("vídeo no disponible"), además de no aplicar
/// `setMediaPlaybackRequiresUserGesture(false)` ni escuchar `onReady`/`onEnded`
/// reales. Ahora delega en `YoutubeIframeView` (auris_core), el mismo widget que
/// dejó funcionando los tráilers en móvil: HTML propio con
/// `host: youtube-nocookie`, bridge `YtBridge` para `ready`/`ended` y arranque
/// sin gesto.
class YouTubeTrailerPlayerController extends ChangeNotifier {
  final YoutubeIframeController _player = YoutubeIframeController();

  bool _isReady = false;
  bool _isMuted = true;
  bool _isPlaying = false;

  bool get isReady => _isReady;
  bool get isMuted => _isMuted;
  bool get isPlaying => _isPlaying;

  /// El `YoutubeIframeView` se engancha a este controlador para hablarle al
  /// player real (`play`/`pause`/`mute`/`seekTo`).
  YoutubeIframeController get player => _player;

  void markReady() {
    if (!_isReady) {
      _isReady = true;
      notifyListeners();
    }
  }

  void reset() {
    _isReady = false;
    _isPlaying = false;
    notifyListeners();
  }

  Future<void> playVideo() async {
    await _player.play();
    _isPlaying = true;
    notifyListeners();
  }

  Future<void> pauseVideo() async {
    await _player.pause();
    _isPlaying = false;
    notifyListeners();
  }

  Future<void> mute() async {
    await _player.setMuted(true);
    _isMuted = true;
    notifyListeners();
  }

  Future<void> unmute() async {
    await _player.setMuted(false);
    _isMuted = false;
    notifyListeners();
  }

  /// La IFrame API expone volumen, pero aquí solo se usa 0/100: se resuelve con
  /// mute para no añadir otra ruta de JS que pueda desincronizarse.
  Future<void> setVolume(int volume) async {
    final muted = volume <= 0;
    await _player.setMuted(muted);
    _isMuted = muted;
    notifyListeners();
  }

  Future<void> seekTo(int seconds) => _player.seekTo(seconds);

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }
}

class YouTubeTrailerPlayer extends StatelessWidget {
  const YouTubeTrailerPlayer({
    super.key,
    required this.videoId,
    this.controller,
    this.autoPlay = true,
    this.mute = true,
    this.onReady,
    this.onEnded,
  });

  final YouTubeTrailerPlayerController? controller;
  final String videoId;
  final bool autoPlay;
  final bool mute;
  final VoidCallback? onReady;
  final VoidCallback? onEnded;

  @override
  Widget build(BuildContext context) {
    return YoutubeIframeView(
      videoId: videoId,
      controller: controller?.player,
      autoplay: autoPlay,
      muted: mute,
      // El tráiler es fondo de la ficha: sin controles, a sangre y sin la barra
      // de título de YouTube.
      showControls: false,
      cover: true,
      hideChrome: true,
      onReady: () {
        controller?.markReady();
        onReady?.call();
      },
      onEnded: () {
        onEnded?.call();
      },
    );
  }
}
