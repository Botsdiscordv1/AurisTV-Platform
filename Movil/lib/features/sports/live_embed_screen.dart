import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

const String _kBrowserUa =
    'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

/// Corta los anuncios del embed (`aclib.runPop`, intersticiales, popunder).
///
/// El embed de lacancha inyecta un popunder que se dispara al tocar el play:
/// en un navegador con bloqueador no pasa nada, pero en el WebView (sin
/// ventanas múltiples) el `window.open` acaba sustituyendo la página del
/// reproductor por el anuncio. Aquí se anula `window.open` y se descartan los
/// clics que intenten salir del dominio del embed. El corte fuerte lo hace
/// además el `NavigationDelegate`, que descarta la navegación del frame
/// principal fuera del dominio del embed (los subframes se dejan pasar para no
/// romper el player). Como el script del anuncio también se queda el click del
/// play, el vídeo se arranca por JS con `_kAutoPlaySource`.
const String _kNoAdsSource = r'''
(function(){
  try{
    if (!window.__aurisNoAds){
      window.__aurisNoAds = true;
      window.open = function(){ return null; };
    }
  }catch(e){}
  try{
    if (!window.__aurisNoAdsClick){
      window.__aurisNoAdsClick = true;
      document.addEventListener('click', function(ev){
        var a = ev.target && ev.target.closest ? ev.target.closest('a[href]') : null;
        if (!a) return;
        try{
          var u = new URL(a.href, location.href);
          if (u.protocol.indexOf('http') === 0 && u.host && u.host !== location.host){
            ev.preventDefault();
            ev.stopImmediatePropagation();
          }
        }catch(e){}
        // El player arranca en silencio tras el autoplay: el primer toque
        // dentro del reproductor ya es un gesto de usuario y sirve para
        // activar el sonido.
        try{
          var v = document.querySelector('video');
          if (v && v.muted){
            v.muted = false;
            v.volume = 1;
            var p = v.play();
            if (p && p.catch) p.catch(function(){});
          }
        }catch(e){}
      }, true);
    }
  }catch(e){}
})();
''';

/// Fuerza el sonido del vídeo tras un toque explícito en el botón de la app.
const String _kUnmuteSource = r'''
(function(){
  try{
    var v = document.querySelector('video');
    if (!v) return;
    v.muted = false;
    v.volume = 1;
    var p = v.play();
    if (p && p.catch) p.catch(function(){});
  }catch(e){}
})();
''';

/// Arranca el vídeo sin pasar por el botón del player: el script de anuncios
/// del embed engancha el click del play y, al bloquearle el popup, se queda el
/// click y el vídeo nunca empieza. `play()` directo no dispara ese handler.
const String _kAutoPlaySource = r'''
(function(){
  try{
    var v = document.querySelector('video');
    if (!v) return;
    var p = v.play();
    if (p && p.catch) p.catch(function(){});
  }catch(e){}
})();
''';

/// Reproductor **in-app** de un embed de lacancha (evento Live).
///
/// Antes, cuando el resolvedor de m3u8 no encontraba el manifiesto, el embed se
/// abría en el navegador externo y el usuario salía de la app. Aquí el HTML del
/// embed se carga en un WebView a pantalla completa con el `Referer` y el UA del
/// sitio (necesarios para que el CDN acepte la reproducción), así el partido se
/// ve dentro de Auris.
class LiveEmbedScreen extends StatefulWidget {
  const LiveEmbedScreen({
    super.key,
    required this.embedUrl,
    this.title,
    this.referer,
  });

  final String embedUrl;
  final String? title;

  /// Si no llega, se usa el origen del propio embed.
  final String? referer;

  @override
  State<LiveEmbedScreen> createState() => _LiveEmbedScreenState();
}

class _LiveEmbedScreenState extends State<LiveEmbedScreen> {
  WebViewController? _controller;
  bool _loading = true;
  bool _failed = false;

  /// Dominio del embed: solo se permite navegar (frame principal) dentro de
  /// él. Cualquier otro destino es el anuncio que secuestra el reproductor.
  String get _embedHost =>
      Uri.tryParse(widget.embedUrl)?.host.toLowerCase() ?? '';

  bool _isEmbedHost(String host) {
    if (host.isEmpty) return true;
    final allowed = _embedHost;
    if (allowed.isEmpty) return true;
    return host == allowed ||
        host.endsWith('.$allowed') ||
        allowed.endsWith('.$host');
  }

  void _injectNoAds(WebViewController controller) {
    controller.runJavaScript(_kNoAdsSource);
  }

  String get _referer {
    final given = widget.referer?.trim() ?? '';
    if (given.isNotEmpty) return given;
    final uri = Uri.tryParse(widget.embedUrl);
    if (uri == null) return 'https://lacancha.tv/';
    return '${uri.origin}/';
  }

  @override
  void initState() {
    super.initState();
    _createController();
  }

  void _createController() {
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black);

    controller.setNavigationDelegate(
      NavigationDelegate(
        onPageStarted: (_) {
          _injectNoAds(controller);
          if (mounted) {
            setState(() {
              _loading = true;
              _failed = false;
            });
          }
        },
        onPageFinished: (_) {
          _injectNoAds(controller);
          _startPlayback(controller);
          if (mounted) {
            setState(() => _loading = false);
          }
        },
        onNavigationRequest: (request) {
          final url = request.url;
          if (url.startsWith('about:') ||
              url.startsWith('data:') ||
              url.startsWith('blob:')) {
            return NavigationDecision.navigate;
          }
          // Los subframes (CDN/player) se dejan pasar: bloquearlos puede
          // romper la reproducción. El anuncio se lleva al frame principal.
          if (request.isMainFrame == false) {
            return NavigationDecision.navigate;
          }
          try {
            if (_isEmbedHost(Uri.parse(url).host.toLowerCase())) {
              return NavigationDecision.navigate;
            }
          } catch (_) {}
          debugPrint('[liveEmbed] navegación bloqueada (anuncio): $url');
          return NavigationDecision.prevent;
        },
        onWebResourceError: (error) {
          // Los errores de subrecursos no deben tumbar el reproductor: solo
          // se marca fallo si la página principal no cargó.
          if (error.isForMainFrame == false) return;
          if (mounted) {
            setState(() {
              _failed = true;
              _loading = false;
            });
          }
        },
      ),
    );

    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      platform.setMediaPlaybackRequiresUserGesture(false);
    }

    controller.loadRequest(
      Uri.parse(widget.embedUrl),
      headers: {'Referer': _referer, 'User-Agent': _kBrowserUa},
    );

    _controller = controller;
  }

  void _startPlayback(WebViewController controller) {
    for (final seconds in const [2, 4, 7, 11, 16, 24]) {
      Future.delayed(Duration(seconds: seconds), () {
        if (!mounted) return;
        controller.runJavaScript(_kAutoPlaySource);
      });
    }
  }

  void _retry() {
    setState(() {
      _failed = false;
      _loading = true;
    });
    _controller?.loadRequest(
      Uri.parse(widget.embedUrl),
      headers: {'Referer': _referer, 'User-Agent': _kBrowserUa},
    );
  }

  Future<void> _openExternally() async {
    final uri = Uri.tryParse(widget.embedUrl);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            _buildTopBar(context),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (controller != null) WebViewWidget(controller: controller),
                  if (_loading)
                    const Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  if (_failed)
                    ColoredBox(
                      color: Colors.black,
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.wifi_off_rounded,
                                  color: Colors.white54, size: 40),
                              const SizedBox(height: 12),
                              const Text(
                                'No se pudo cargar el reproductor del evento.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: Colors.white70, fontSize: 14),
                              ),
                              const SizedBox(height: 16),
                              Wrap(
                                spacing: 12,
                                children: [
                                  FilledButton(
                                    onPressed: _retry,
                                    child: const Text('Reintentar'),
                                  ),
                                  OutlinedButton(
                                    onPressed: _openExternally,
                                    child: const Text('Abrir en navegador'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    return SizedBox(
      height: 52,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Volver',
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Expanded(
            child: Text(
              widget.title?.trim().isNotEmpty == true
                  ? widget.title!
                  : 'Evento en vivo',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Activar sonido',
            icon: const Icon(Icons.volume_up_rounded, color: Colors.white70),
            onPressed: () => _controller?.runJavaScript(_kUnmuteSource),
          ),
          IconButton(
            tooltip: 'Abrir en navegador',
            icon: const Icon(Icons.open_in_new, color: Colors.white70),
            onPressed: _openExternally,
          ),
        ],
      ),
    );
  }
}
