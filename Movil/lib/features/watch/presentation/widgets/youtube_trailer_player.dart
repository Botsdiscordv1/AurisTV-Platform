import 'package:auris_core/auris_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:youtube_player_iframe/youtube_player_iframe.dart' as yt;

/// Tráiler de YouTube para `/watch`.
///
/// Reproduce el iframe oficial en vez de extraer el stream: no depende de los
/// clientes de InnerTube (poToken / SABR) ni de `YoutubeResolver`, así que no
/// aparece el 403 intermitente que rompía el motor nativo.
///
/// En Android el iframe se monta con `YoutubeIframeView` (WebView propio al
/// 100 % del slot): el HTML del paquete deja el contenedor a cero y el iframe se
/// quedaba con su tamaño por defecto. En Web se mantiene el player del paquete.
///
/// La pantalla completa NO es una ruta: es el estado de layout que ya resuelve
/// `AdaptiveWatchLayout`, por eso aquí solo se pide `onExpand` y el propio
/// widget se limita a ocupar el slot que el layout le da.
class YoutubeTrailerPlayer extends StatefulWidget {
  const YoutubeTrailerPlayer({
    super.key,
    required this.videoId,
    this.title,
    this.isFullscreen = false,
    this.onExpand,
    this.onBack,
  });

  final String videoId;
  final String? title;

  /// Modo pantalla completa del layout (no del iframe).
  final bool isFullscreen;

  /// Alterna el estado de pantalla completa en `AdaptiveWatchLayout`.
  final VoidCallback? onExpand;

  /// Vuelve: el watch decide si sale de fullscreen o cierra la ruta.
  final VoidCallback? onBack;

  @override
  State<YoutubeTrailerPlayer> createState() => _YoutubeTrailerPlayerState();
}

class _YoutubeTrailerPlayerState extends State<YoutubeTrailerPlayer> {
  /// Player del paquete: solo en Web, donde monta un `iframe` real en el DOM.
  yt.YoutubePlayerController? _webController;

  /// WebView del iframe oficial en Android (lo crea `YoutubeIframeView`).
  YoutubeIframeController? _iframeController;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) {
      _webController = yt.YoutubePlayerController.fromVideoId(
        videoId: widget.videoId,
        autoPlay: true,
        params: const yt.YoutubePlayerParams(
          showControls: true,
          showFullscreenButton: false,
          mute: false,
          loop: false,
          showVideoAnnotations: false,
          playsInline: true,
          strictRelatedVideos: true,
          enableKeyboard: false,
          enableCaption: false,
        ),
      );
      return;
    }

    _iframeController = YoutubeIframeController();
  }

  @override
  void dispose() {
    _webController?.close();
    _iframeController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Colors.black,
      child: Column(
        children: [
          _buildTopBar(context),
          // La barra va fuera del área del iframe a propósito: así sus toques
          // no compiten con la platform view del WebView.
          Expanded(
            child: _webController != null
                ? yt.YoutubePlayer(controller: _webController!)
                : YoutubeIframeView(
                    videoId: widget.videoId,
                    controller: _iframeController,
                    autoplay: true,
                    // Los controles (calidad, subtítulos, play) los pone YouTube:
                    // dibujarlos encima chocaría con la platform view.
                    showControls: true,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Volver',
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            onPressed: widget.onBack ?? () => Navigator.maybePop(context),
          ),
          Expanded(
            child: Text(
              widget.title ?? 'Tráiler',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (widget.onExpand != null)
            IconButton(
              tooltip: widget.isFullscreen
                  ? 'Salir de pantalla completa'
                  : 'Pantalla completa',
              icon: Icon(
                widget.isFullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                color: Colors.white,
              ),
              onPressed: widget.onExpand,
            ),
        ],
      ),
    );
  }
}
