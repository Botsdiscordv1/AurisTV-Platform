import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

/// Control opcional para hablarle al player del iframe (mute/pausa).
class YoutubeIframeController {
  WebViewController? _web;

  void _attach(WebViewController web) => _web = web;

  Future<void> _run(String js) async {
    try {
      await _web?.runJavaScript(js);
    } catch (_) {}
  }

  Future<void> setMuted(bool muted) => _run(
      muted ? 'if(window.player)player.mute();' : 'if(window.player)player.unMute();');

  Future<void> play() => _run('if(window.player)player.playVideo();');

  Future<void> pause() => _run('if(window.player)player.pauseVideo();');

  Future<void> seekTo(int seconds) =>
      _run('if(window.player)player.seekTo($seconds, true);');

  void dispose() => _web = null;
}

/// Tráiler de YouTube montado con el iframe oficial dentro de un WebView.
///
/// El player del paquete (`youtube_player_iframe` 5.x) deja el contenedor de su
/// `player.html` a cero y el iframe se queda con su tamaño por defecto: en los
/// slots pequeños del layout se veía diminuto (o directamente nada). Aquí el
/// iframe se fija a todo el viewport con CSS y el player se crea con la IFrame
/// API, así que ocupa siempre el hueco que le da el layout.
///
/// Solo Android/iOS: en Web se sigue usando el player del paquete.
class YoutubeIframeView extends StatefulWidget {
  const YoutubeIframeView({
    super.key,
    required this.videoId,
    this.autoplay = true,
    this.muted = false,
    this.showControls = true,
    this.loop = false,
    this.cover = false,
    this.hideChrome = false,
    this.controller,
    this.onReady,
    this.onEnded,
  });

  final String videoId;
  final bool autoplay;
  final bool muted;
  final bool showControls;
  final bool loop;

  /// El vídeo se escala hasta cubrir todo el hueco (recorta los lados), como
  /// `BoxFit.cover`. No se asume 16:9: en este modo se mide la relación real
  /// del contenido (`TrailerContentAspect`) porque un tráiler de cine
  /// occidental viene en 2.39:1 dentro del iframe 16:9 y, si se escala como si
  /// fuese 16:9, quedan franjas negras arriba y abajo. Por defecto el player se
  /// limita a caber entero.
  final bool cover;

  /// Recorta la barra superior de YouTube (título/avatar) que el iframe
  /// muestra aunque no haya controles. Se usa en el hero, donde el vídeo
  /// va de fondo y no debe asomar chrome.
  final bool hideChrome;

  final YoutubeIframeController? controller;

  /// El player ya está listo y arrancó la reproducción.
  final VoidCallback? onReady;

  /// El vídeo terminó (para cerrar la capa del tráiler).
  final VoidCallback? onEnded;

  @override
  State<YoutubeIframeView> createState() => _YoutubeIframeViewState();
}

class _YoutubeIframeViewState extends State<YoutubeIframeView> {
  WebViewController? _web;

  /// Relación de aspecto real del contenido (16:9 en anime/series, ~2.39 en
  /// tráileres de cine). Solo se usa en modo `cover`.
  double _aspect = TrailerContentAspect.fallback;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) return;
    _boot();
  }

  /// En `cover` se mide primero la relación del vídeo: si no, un tráiler 2.39:1
  /// se escala como 16:9 y el hero se queda con bandas negras.
  Future<void> _boot() async {
    if (widget.cover) {
      final measured = await TrailerContentAspect.resolve(widget.videoId);
      if (_disposed || !mounted) return;
      _aspect = measured;
    }
    if (_disposed || !mounted) return;

    final web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..addJavaScriptChannel(
        'YtBridge',
        onMessageReceived: (message) {
          final data = message.message;
          if (data == 'ready') {
            widget.onReady?.call();
          } else if (data == 'state:0') {
            widget.onEnded?.call();
          }
        },
      )
      ..loadHtmlString(_html(), baseUrl: 'https://www.youtube-nocookie.com');

    // Sin esto el WebView exige un toque para arrancar el audio y el tráiler
    // se queda en el poster.
    final platform = web.platform;
    if (platform is AndroidWebViewController) {
      platform.setMediaPlaybackRequiresUserGesture(false);
    }

    widget.controller?._attach(web);
    setState(() => _web = web);
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant YoutubeIframeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.muted != widget.muted) {
      widget.controller?.setMuted(widget.muted);
    }
  }

  /// `origin` y `host` van a youtube-nocookie: con el default
  /// `https://www.youtube.com` el embed se cree alojado en YouTube y responde
  /// error 152 ("vídeo no disponible").
  String _html() {
    final id = widget.videoId;
    final muted = widget.muted ? 1 : 0;
    final controls = widget.showControls ? 1 : 0;
    final loop = widget.loop ? 1 : 0;
    final autoplay = widget.autoplay ? 1 : 0;
    // `max()` da el tamaño mínimo que cubre el viewport manteniendo 16:9
    // (100vw x 56.25vw o 177.78vh x 100vh, el mayor de los dos).
    // `hideChrome` recorta la barra superior de YouTube (título/avatar) que el
    // iframe muestra aunque no haya controles: se agranda el player y se centra,
    // dejando 80px de chrome fuera del viewport por arriba y por abajo.
    final crop = widget.hideChrome ? 80.0 : 0.0;
    final cropW = crop * 16 / 9; // mantiene 16:9 al agrandar
    // El iframe siempre mide 16:9, pero el contenido puede ser 2.39:1 (cine
    // occidental) y venir con bandas dentro. Para cubrir el hueco hay que
    // escalar por la relación del *contenido*: ancho >= alto*r, que da
    // `r*100vh` (para r = 16/9 vuelve a ser 177.78vh) y la altura 16:9 de ese
    // ancho, `r*56.25vh` (100vh para r = 16/9).
    final r = _aspect;
    final coverW = 'max(100vw, ${(r * 100).toStringAsFixed(2)}vh)';
    final coverH = 'max(56.25vw, ${(r * 56.25).toStringAsFixed(2)}vh)';
    final frame = widget.cover
        ? '''
        top: 50% !important; left: 50% !important;
        transform: translate(-50%, -50%) !important;
        width: calc($coverW + ${cropW}px) !important;
        height: calc($coverH + ${crop}px) !important;'''
        : '''
        top: ${-crop}px !important; left: 0 !important;
        width: 100% !important; height: calc(100% + ${crop * 2}px) !important;''';
    return '''
<!DOCTYPE html>
<html>
  <head>
    <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no" />
    <style>
      html, body { margin: 0; padding: 0; height: 100%; background: #000; overflow: hidden; }
      #player, iframe {
        position: absolute !important;$frame
        border: 0; display: block;
      }
    </style>
  </head>
  <body>
    <div id="player"></div>
    <script>
      var tag = document.createElement('script');
      tag.src = 'https://www.youtube.com/iframe_api';
      var first = document.getElementsByTagName('script')[0];
      first.parentNode.insertBefore(tag, first);

      function notify(message) {
        try { YtBridge.postMessage(message); } catch (e) {}
      }

      function onYouTubeIframeAPIReady() {
        window.player = new YT.Player('player', {
          videoId: '$id',
          host: 'https://www.youtube-nocookie.com',
          playerVars: {
            autoplay: $autoplay,
            playsinline: 1,
            controls: $controls,
            // `modestbranding`/`showinfo` están deprecados y ya no hacen nada;
            // lo que sí funciona: sin anotaciones, sin teclado y sin botón de
            // pantalla completa propio (el layout ya lo resuelve).
            rel: 0,
            iv_load_policy: 3,
            cc_load_policy: 0,
            disablekb: 1,
            fs: 0,
            mute: $muted,
            loop: $loop,
            origin: 'https://www.youtube-nocookie.com',
            enablejsapi: 1
          },
          events: {
            onReady: function (event) {
              if ($muted === 1) { try { event.target.mute(); } catch (e) {} }
              if ($autoplay === 1) { try { event.target.playVideo(); } catch (e) {} }
              notify('ready');
            },
            onStateChange: function (event) {
              notify('state:' + event.data);
            }
          }
        });
      }
    </script>
  </body>
</html>
''';
  }

  @override
  Widget build(BuildContext context) {
    final web = _web;
    if (kIsWeb || web == null) {
      return const ColoredBox(color: Colors.black);
    }
    // `ExcludeFocus`: la platform view del WebView no debe entrar en el árbol
    // de foco; si no, en TV el D-pad puede caer dentro del iframe y perderse.
    return ClipRect(
      child: SizedBox.expand(
        child: ExcludeFocus(
          child: WebViewWidget(controller: web),
        ),
      ),
    );
  }
}

/// Relación de aspecto real del contenido de un vídeo de YouTube.
///
/// YouTube sirve siempre el reproductor en 16:9, así que un tráiler 2.39:1
/// (cine occidental) se ve con bandas negras arriba y abajo dentro del iframe;
/// escalar ese iframe como si todo fuese imagen deja franjas en el hero. Las
/// miniaturas (`hqdefault`, `maxresdefault`) son un lienzo 16:9 con el fotograma
/// dentro, así que midiendo sus bandas se obtiene la relación real. Si algo
/// falla se asume 16:9, que es lo que había antes.
class TrailerContentAspect {
  TrailerContentAspect._();

  static const double fallback = 16 / 9;

  static final Map<String, double> _cache = {};
  static final Dio _dio = Dio();

  /// Primero la miniatura grande (fotograma limpio) y luego las de respaldo.
  static const List<String> _thumbs = ['maxresdefault', 'sddefault', 'hqdefault'];

  static Future<double> resolve(String videoId) async {
    final cached = _cache[videoId];
    if (cached != null) return cached;

    var ratio = fallback;
    for (final name in _thumbs) {
      final bytes = await _download(videoId, name);
      if (bytes == null) continue;
      final measured = await _measure(bytes);
      if (measured != null) {
        ratio = measured;
        break;
      }
    }
    _cache[videoId] = ratio;
    return ratio;
  }

  static Future<Uint8List?> _download(String videoId, String name) async {
    try {
      final res = await _dio
          .get<List<int>>(
            'https://i.ytimg.com/vi/$videoId/$name.jpg',
            options: Options(responseType: ResponseType.bytes),
          )
          .timeout(const Duration(seconds: 3));
      final data = res.data;
      if (data == null || data.isEmpty) return null;
      return Uint8List.fromList(data);
    } catch (_) {
      return null;
    }
  }

  /// Alto del fotograma dentro del lienzo 16:9 -> relación del contenido.
  static Future<double?> _measure(Uint8List bytes) async {
    ui.Image? image;
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final w = image.width;
      final h = image.height;
      if (w == 0 || h == 0) return null;
      final buffer = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (buffer == null) return null;
      final px = buffer.buffer.asUint8List();

      final stepX = math.max(1, w ~/ 48);
      bool hasContent(int y) {
        var sum = 0, count = 0;
        for (var x = 0; x < w; x += stepX) {
          final i = (y * w + x) * 4;
          sum += (px[i] * 299 + px[i + 1] * 587 + px[i + 2] * 114) ~/ 1000;
          count++;
        }
        return count > 0 && sum / count > 26;
      }

      var top = 0;
      while (top < h && !hasContent(top)) {
        top++;
      }
      if (top >= h) return null; // miniatura entera negra
      var bottom = h - 1;
      while (bottom > top && !hasContent(bottom)) {
        bottom--;
      }

      final contentHeight = bottom - top + 1;
      // Una banda mayor que el 65 % de la miniatura no es letterbox: es una
      // imagen oscura y la medida no es fiable.
      if (contentHeight < h * 0.35) return null;
      return _snap(w / contentHeight);
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
    }
  }

  /// Ajusta la medida a las relaciones que realmente se usan, para no escalar
  /// por un valor espurio de unos pocos píxeles.
  static double? _snap(double ratio) {
    if (ratio < 1.55 || ratio > 2.62) return null;
    if (ratio < 1.84) return 16 / 9;
    if (ratio < 1.98) return 1.85; // 1.85:1 (flat)
    if (ratio < 2.2) return 2.0; // 2.00:1 (IMAX digital)
    return 2.39; // scope
  }
}
