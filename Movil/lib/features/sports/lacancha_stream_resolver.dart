import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:auris_core/core/config/brand_colors.dart';

/// Una variante de la playlist maestra HLS (`#EXT-X-STREAM-INF`).
class LacanchaVariant {
  final String uri;
  final int? bandwidth;
  final int? width;
  final int? height;
  final String? codecs;
  final double? frameRate;

  const LacanchaVariant({
    required this.uri,
    this.bandwidth,
    this.width,
    this.height,
    this.codecs,
    this.frameRate,
  });

  /// Etiqueta corta para el menú de calidades (`720p`, `1080p`…).
  String get label {
    if (height != null && height! > 0) return '${height}p';
    if (bandwidth != null && bandwidth! > 0) {
      return '${(bandwidth! / 1000000).toStringAsFixed(1)} Mbps';
    }
    return 'Auto';
  }

  Map<String, dynamic> toJson() => {
        'uri': uri,
        'bandwidth': bandwidth,
        'width': width,
        'height': height,
        'codecs': codecs,
        'frameRate': frameRate,
      };

  @override
  String toString() =>
      '$label(w:${width ?? '?'},bw:${bandwidth ?? '?'},codecs:${codecs ?? '?'},fps:${frameRate ?? '?'})';
}

/// Stream HLS ya resuelto, listo para abrir en media_kit con sus headers.
class LacanchaResolvedStream {
  final String m3u8;
  final String referer;

  /// Variantes de la playlist maestra. Vacío si el manifiesto es una playlist
  /// de media (una sola calidad) o si no se pudo leer su contenido.
  final List<LacanchaVariant> variants;

  /// Cuerpo del manifiesto cuando se pudo capturar/descargar.
  final String? manifest;

  /// Primeras líneas del manifiesto (sin saltos), para diagnóstico.
  final String? manifestHead;

  /// `true` si la playlist del directo conserva segmentos detrás del borde en
  /// vivo (DVR/EVENT/VOD): solo entonces tiene sentido mostrar timeline y
  /// permitir retroceder. Una ventana deslizante corta vivida siempre al día.
  final bool canSeek;

  const LacanchaResolvedStream({
    required this.m3u8,
    required this.referer,
    this.variants = const [],
    this.manifest,
    this.manifestHead,
    this.canSeek = false,
  });
}

/// Hook de JS inyectado en el documento del embed.
///
/// Envuelve `fetch`, `XMLHttpRequest` y el setter de `src` de los media para
/// reportar **todas** las peticiones (`AurisReq`) y, cuando la petición es un
/// `.m3u8`, también su cuerpo (`AurisManifest`), de donde salen las variantes.
/// Es idempotente: se puede reinyectar en cada `onProgress`.
const String _kHookSource = r'''
(function(){
  try{
    if (window.__aurisHookV2) return undefined;
    window.__aurisHookV2 = true;
    window.__aurisSeen = window.__aurisSeen || [];
    function isHls(u){
      return typeof u === 'string' &&
        /\.m3u8|\.m3u(\?|$)|format=m3u8|index\.m3u|playlist\.m3u/i.test(u);
    }
    function post(ch, msg){
      try{
        var c = window[ch];
        if (c && c.postMessage) c.postMessage(typeof msg === 'string' ? msg : JSON.stringify(msg));
      }catch(e){}
    }
    function report(u, kind){
      try{
        if (u === undefined || u === null) return;
        var s = String(u);
        if (!s || s.length > 2000) return;
        if (s.indexOf('data:') === 0 || s.indexOf('blob:') === 0) return;
        if (window.__aurisSeen.indexOf(s) === -1){
          if (window.__aurisSeen.length < 400) window.__aurisSeen.push(s);
          post('AurisReq', {url: s, kind: kind || ''});
        }
        if (isHls(s)) post('AurisStream', s);
      }catch(e){}
    }
    function manifest(u, body){
      try{
        if (!body) return;
        post('AurisManifest', {url: String(u), body: String(body).slice(0, 60000)});
      }catch(e){}
    }
    if (!window.__aurisFetchWrapped){
      window.__aurisFetchWrapped = true;
      var of = window.fetch;
      if (of){
        window.fetch = function(input, init){
          var u = typeof input === 'string' ? input : (input && input.url) || '';
          report(u, 'fetch');
          var p = of.apply(this, arguments);
          try{
            if (isHls(u) && p && p.then){
              p.then(function(res){
                try{
                  res.clone().text().then(function(t){ manifest(u, t); }).catch(function(){});
                }catch(e){}
              }).catch(function(){});
            }
          }catch(e){}
          return p;
        };
      }
    }
    if (!window.__aurisXhrWrapped){
      window.__aurisXhrWrapped = true;
      var ox = XMLHttpRequest.prototype.open;
      var os = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(m, u){
        try{ this.__aurisUrl = u; report(u, 'xhr'); }catch(e){}
        return ox.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function(){
        var x = this;
        try{
          if (isHls(x.__aurisUrl)){
            x.addEventListener('load', function(){
              try{ manifest(x.__aurisUrl, x.responseText); }catch(e){}
            });
          }
        }catch(e){}
        return os.apply(this, arguments);
      };
    }
    try{
      var d = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
      if (d && d.set && !window.__aurisSrcWrapped){
        window.__aurisSrcWrapped = true;
        Object.defineProperty(HTMLMediaElement.prototype, 'src', {
          configurable: true,
          get: d.get,
          set: function(v){ try{ report(v, 'media.src'); }catch(e){} return d.set.call(this, v); }
        });
      }
    }catch(e){}
    return undefined;
  }catch(e){ return undefined; }
})();
''';

/// Anula el popunder del embed: aquí solo interesa el manifiesto.
const String _kNoAdsSource = r'''
(function(){
  try{ if (!window.__aurisNoAds){ window.__aurisNoAds = true; window.open = function(){ return null; }; } }catch(e){}
})();
''';

/// Arranca la reproducción (en silencio) por todas las vías conocidas: el
/// elemento `<video>`, la API de JW Player y los botones de play. El player no
/// pide el manifiesto hasta que empieza a reproducir.
const String _kDriveSource = r'''
(function(){
  function tryPlay(el){
    try{ el.muted = true; var p = el.play(); if (p && p.catch) p.catch(function(){}); }catch(e){}
  }
  try{ var vs = document.querySelectorAll('video'); for (var i=0;i<vs.length;i++) tryPlay(vs[i]); }catch(e){}
  try{
    if (window.jwplayer){
      var jw = window.jwplayer();
      if (jw){
        try{ jw.mute(); }catch(e){}
        try{ jw.play(); }catch(e){}
        try{
          if (jw.getPlaylist){
            var pl = jw.getPlaylist();
            if (pl) window.AurisReq && window.AurisReq.postMessage(JSON.stringify({
              url: 'jw:playlist:' + JSON.stringify(pl).slice(0, 4000), kind: 'jw'
            }));
          }
        }catch(e){}
        try{
          if (jw.getConfig){
            var cfg = jw.getConfig() || {};
            if (cfg.file) window.AurisReq && window.AurisReq.postMessage(JSON.stringify({url: 'jw:file:' + cfg.file, kind: 'jw'}));
            if (cfg.sources) window.AurisReq && window.AurisReq.postMessage(JSON.stringify({url: 'jw:sources:' + JSON.stringify(cfg.sources).slice(0, 3000), kind: 'jw'}));
          }
        }catch(e){}
      }
    }
  }catch(e){}
  try{
    var sels = ['.jw-icon-playback','.jw-display-icon-container','.jw-display-icon-display','.vjs-big-play-button','button[aria-label*="lay" i]','[class*="play-button"]'];
    sels.forEach(function(s){
      document.querySelectorAll(s).forEach(function(el){ try{ el.click(); }catch(e){} });
    });
  }catch(e){}
  try{
    var frames = [];
    document.querySelectorAll('iframe').forEach(function(f){ if (f.src) frames.push(f.src); });
    if (frames.length) window.AurisFrame && window.AurisFrame.postMessage(JSON.stringify(frames));
  }catch(e){}
  try{
    var rs = performance.getEntriesByType('resource').map(function(e){ return e.name; });
    if (rs.length) window.AurisReq && window.AurisReq.postMessage(JSON.stringify({url: 'perf:' + JSON.stringify(rs.slice(-80)), kind: 'perf'}));
  }catch(e){}
  return undefined;
})();
''';

const String _kBrowserUa =
    'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

/// Resuelve el `embed_url` de un stream lacancha a un m3u8 jugable por
/// media_kit, con las variantes de la playlist maestra si las hay.
///
/// Carga el embed en un WebView que **renderiza de verdad** (visible, sin
/// opacidad casi nula), inyecta el hook de red, arranca el player en silencio y
/// lee de dónde sale el `.m3u8`. Devuelve `null` si no se resuelve (timeout o
/// embed caído), para que el llamador caiga al reproductor embed.
///
/// Con [diagnostics] el diálogo no se cierra al fallar y muestra el registro de
/// peticiones capturadas (para depurar el embed de un evento concreto).
Future<LacanchaResolvedStream?> resolveLacanchaStream(
  BuildContext context,
  String embedUrl, {
  bool diagnostics = false,
}) async {
  final referer = '${Uri.tryParse(embedUrl)?.origin ?? ''}/';
  if (!context.mounted) return null;
  return showDialog<LacanchaResolvedStream>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ResolverDialog(
      embedUrl: embedUrl,
      referer: referer,
      diagnostics: diagnostics,
    ),
  );
}

class _ResolverDialog extends StatefulWidget {
  final String embedUrl;
  final String referer;
  final bool diagnostics;

  const _ResolverDialog({
    required this.embedUrl,
    required this.referer,
    this.diagnostics = false,
  });

  @override
  State<_ResolverDialog> createState() => _ResolverDialogState();
}

class _ResolverDialogState extends State<_ResolverDialog> {
  late final WebViewController _controller;
  Timer? _poll;
  Timer? _timeout;
  bool _done = false;

  final List<String> _log = <String>[];
  final List<String> _candidates = <String>[];
  String? _candidate;
  String? _manifestBody;
  String _videoState = '';
  Timer? _resolveTimer;
  bool _resolving = false;

  bool get _debug => widget.diagnostics;

  @override
  void initState() {
    super.initState();
    debugPrint('[LacanchaResolver] embed=${widget.embedUrl}');
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..addJavaScriptChannel('AurisStream', onMessageReceived: (msg) {
        _addCandidate(msg.message);
      })
      ..addJavaScriptChannel('AurisManifest', onMessageReceived: (msg) {
        _onManifestMessage(msg.message);
      })
      ..addJavaScriptChannel('AurisReq', onMessageReceived: (msg) {
        _onRequestMessage(msg.message);
      })
      ..addJavaScriptChannel('AurisFrame', onMessageReceived: (msg) {
        _note('frames → ${msg.message}');
      })
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          _injectHooks();
        },
        onProgress: (progress) {
          // Reinyectar en cada tramo: el documento nuevo pisa el primer
          // inject de onPageStarted y el player puede crear su loader después.
          if (progress < 100) _injectHooks();
        },
        onPageFinished: (_) {
          _injectHooks();
          for (final seconds in const [
            1, 2, 4, 6, 9, 12, 16, 20, 25, 30
          ]) {
            Future.delayed(Duration(seconds: seconds), () {
              if (_done) return;
              _injectHooks();
              _controller.runJavaScript(_kDriveSource);
              _pollVideoState();
            });
          }
        },
        onNavigationRequest: (request) {
          if (_debug) {
            _note('nav ${request.isMainFrame ? 'main' : 'sub'} → ${request.url}');
          }
          final url = request.url;
          if (request.isMainFrame == false) return NavigationDecision.navigate;
          if (url.startsWith('about:') ||
              url.startsWith('data:') ||
              url.startsWith('blob:')) {
            return NavigationDecision.navigate;
          }
          final allowed =
              Uri.tryParse(widget.embedUrl)?.host.toLowerCase() ?? '';
          try {
            final host = Uri.parse(url).host.toLowerCase();
            if (allowed.isEmpty ||
                host == allowed ||
                host.endsWith('.$allowed') ||
                allowed.endsWith('.$host')) {
              return NavigationDecision.navigate;
            }
          } catch (_) {}
          return NavigationDecision.prevent;
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == false) return;
          _note('error main: ${error.description} (${error.errorCode})');
        },
      ))
      ..loadRequest(Uri.parse(widget.embedUrl), headers: {
        'Referer': widget.referer,
        'User-Agent': _kBrowserUa,
      });

    // Respaldo: lee el registro de peticiones, el estado del vídeo y las
    // peticiones de resource timing (recoge también lo que el hook no pille,
    // p. ej. si el player usa un loader propio o un service worker).
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_done) return;
      _controller
          .runJavaScriptReturningResult(r'''
(function(){
  try{
    var out = [];
    if (window.__aurisSeen) out = out.concat(window.__aurisSeen.slice(-80));
    try{
      var rs = performance.getEntriesByType('resource');
      for (var i = Math.max(0, rs.length - 80); i < rs.length; i++){
        var n = rs[i].name;
        if (n.indexOf('http') === 0 && out.indexOf(n) === -1) out.push(n);
      }
    }catch(e){}
    var v = document.querySelector('video');
    var vst = v ? ('paused=' + v.paused + ' ready=' + v.readyState +
      ' rs=' + v.buffered.length + ' src=' + (v.currentSrc || v.src || 'none')) : 'no-video';
    return JSON.stringify({urls: out, video: vst});
  }catch(e){ return JSON.stringify({urls: [], video: 'err'}); }
})();
''')
          .then((raw) {
        if (_done) return;
        _ingestPoll(raw.toString());
      }).catchError((_) {});
    });
    _timeout = Timer(
      Duration(seconds: _debug ? 45 : 25),
      () {
        if (_debug) {
          if (!mounted) return;
          _note('timeout de la sonda');
          setState(() {});
        } else {
          _finish(null);
        }
      },
    );
  }

  void _injectHooks() {
    _controller.runJavaScript(_kHookSource);
    _controller.runJavaScript(_kNoAdsSource);
  }

  void _pollVideoState() {
    _controller.runJavaScriptReturningResult(r'''
(function(){
  try{
    var v = document.querySelector('video');
    if (!v) return 'no-video';
    return 'paused=' + v.paused + ' ready=' + v.readyState +
      ' t=' + v.currentTime.toFixed(1) + ' src=' + ((v.currentSrc || v.src || 'none').slice(0, 160));
  }catch(e){ return 'err'; }
})();
''').then((raw) {
      if (!mounted) return;
      setState(() => _videoState = raw.toString());
    }).catchError((_) {});
  }

  void _note(String line) {
    debugPrint('[AURIS_DIAG] $line');
    if (!mounted) return;
    setState(() {
      _log.add(line);
      if (_log.length > 60) _log.removeAt(0);
    });
  }

  void _onRequestMessage(String message) {
    try {
      final decoded = jsonDecode(message);
      if (decoded is Map) {
        final url = decoded['url']?.toString() ?? '';
        final kind = decoded['kind']?.toString() ?? '';
        if (url.startsWith('perf:')) {
          final list = jsonDecode(url.substring(5));
          if (list is List) {
            for (final n in list) {
              _considerUrl(n.toString(), 'perf');
            }
          }
          return;
        }
        if (url.startsWith('jw:')) {
          _note('$kind → ${url.length > 220 ? '${url.substring(0, 220)}…' : url}');
          _considerUrl(url, kind);
          return;
        }
        _considerUrl(url, kind);
      }
    } catch (_) {
      _considerUrl(message, 'raw');
    }
  }

  void _considerUrl(String raw, String kind) {
    if (raw.isEmpty) return;
    // Los datos de JW llegan con prefijo y pueden esconder la URL del stream.
    final m = RegExp(r'https?://[^"\s\\]+').firstMatch(raw);
    final url = m?.group(0);
    if (url == null) return;
    final interesting =
        RegExp(r'\.m3u8|\.m3u(\?|$)|manifest|playlist', caseSensitive: false)
            .hasMatch(url);
    if (interesting) {
      _addCandidate(url);
    } else if (_debug && RegExp(r'play|stream|embed|jw|\.ts(\?|$)').hasMatch(url)) {
      _note('[$kind] $url');
    }
  }

  /// El player pide primero la playlist de una calidad (`tracks-…/mono…`) y
  /// después la maestra (`index.m3u8`). Se guardan todas para elegir la maestra.
  void _addCandidate(String url) {
    if (url.isEmpty || _candidates.contains(url)) return;
    _candidates.add(url);
    _note('HLS → $url');
    _scheduleResolve();
  }

  /// `true` si la URL parece la playlist maestra (no una variante suelta).
  bool _isMasterish(String url) {
    final lower = url.toLowerCase();
    if (RegExp(r'/tracks-|/mono\.|\.ts(\.m3u8)?$').hasMatch(lower)) return false;
    return lower.contains('index.m3u8') ||
        lower.contains('master') ||
        lower.contains('playlist');
  }

  void _scheduleResolve() {
    if (_done || _resolving) return;
    _resolveTimer?.cancel();
    // Pequeña espera: en el mismo instante llegan la variante, la maestra y el
    // cuerpo del manifiesto; así se elige la maestra con sus variantes.
    _resolveTimer = Timer(const Duration(milliseconds: 600), () {
      _resolveTimer = null;
      _resolveCandidate();
    });
  }

  void _onManifestMessage(String message) {
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map) return;
      final url = decoded['url']?.toString() ?? '';
      final body = decoded['body']?.toString() ?? '';
      if (body.isEmpty) return;
      final isMaster = body.contains('#EXT-X-STREAM-INF');
      _note('manifiesto ${isMaster ? 'MAESTRO' : 'media'} ← $url (${body.length} B)');
      if (!_candidates.contains(url)) _candidates.insert(0, url);
      if (isMaster) {
        _manifestBody = body;
      } else {
        _manifestBody ??= body;
      }
      _resolveCandidate();
    } catch (_) {}
  }

  void _ingestPoll(String raw) {
    // runJavaScriptReturningResult devuelve el JSON entre comillas y escapado.
    var text = raw.trim();
    if (text.startsWith('"') && text.endsWith('"')) {
      try {
        final unquoted = jsonDecode(text);
        if (unquoted is String) text = unquoted;
      } catch (_) {}
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      final urls = decoded['urls'];
      if (urls is List) {
        for (final u in urls) {
          _considerUrl(u.toString(), 'poll');
        }
      }
      final video = decoded['video']?.toString() ?? '';
      if (video.isNotEmpty && video != _videoState) {
        setState(() => _videoState = video);
        if (_debug) debugPrint('[AURIS_DIAG] video $video');
      }
    } catch (_) {}
  }

  /// Tenemos una URL candidata: intenta completar con su manifiesto (para las
  /// variantes) y cierra el diálogo.
  Future<void> _resolveCandidate() async {
    if (_done || _resolving) return;
    if (_candidates.isEmpty) return;
    _resolveTimer?.cancel();
    final url = _candidates.firstWhere(_isMasterish, orElse: () => _candidates.first);
    _resolving = true;
    try {
      var body = _manifestBody;
      if (body == null || !body.contains('#EXT-X-STREAM-INF')) {
        body = await _downloadManifest(url);
        if (body != null && !body.contains('#EXT-X-STREAM-INF')) {
          // Descargamos una playlist de media: es reproducible tal cual, sin
          // variantes que ofrecer.
          _note('playlist de media (sin variantes)');
        }
      }
      final variants =
          body == null ? const <LacanchaVariant>[] : _parseVariants(body, url);
      _candidate = url;
      _note('URL elegida: $url');
      _note('variantes: ${variants.length}');
      if (variants.isNotEmpty) {
        for (final v in variants) {
          debugPrint('[AURIS_DIAG]   ${v.label} ${v.width}x${v.height} '
              'bw=${v.bandwidth} ${v.codecs} fps=${v.frameRate} ${v.uri}');
        }
      }
      // ¿La playlist permite retroceder? Se mira la playlist de media de la
      // calidad elegida (o el propio `body` si ya era una playlist de media).
      var canSeek = false;
      String? mediaBody;
      if (variants.isNotEmpty) {
        mediaBody = await _fetchManifestInPage(variants.first.uri);
      } else if (body != null && !body.contains('#EXT-X-STREAM-INF')) {
        mediaBody = body;
      }
      if (mediaBody != null) canSeek = _playlistAllowsRewind(mediaBody);
      _note('permite retroceder: $canSeek');

      String? head;
      if (body != null) {
        head = body
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .take(5)
            .join(' | ');
      }
      debugPrint('[AURIS_DIAG] cabecera manifiesto: $head');
      if (_debug) {
        // En modo sonda se queda abierto para leer el resultado.
        return;
      }
      _finish(LacanchaResolvedStream(
        m3u8: url,
        referer: widget.referer,
        variants: variants,
        manifest: body,
        manifestHead: head,
        canSeek: canSeek,
      ));
    } finally {
      _resolving = false;
    }
  }

  /// Descarga la playlist desde la propia página: el CDN rechaza peticiones
  /// sin la sesión/cookies del WebView (403 desde `dart:io`).
  Future<String?> _fetchManifestInPage(String url) async {
    try {
      final js = '(async function(){try{'
          'var r=await fetch(${jsonEncode(url)},{credentials:"include",cache:"no-store"});'
          'var t=await r.text();'
          'return JSON.stringify({status:r.status,body:String(t).slice(0,300000)});'
          '}catch(e){return JSON.stringify({status:0,body:""});}})()';
      final raw = await _controller
          .runJavaScriptReturningResult(js)
          .timeout(const Duration(seconds: 10));
      var text = raw.toString().trim();
      if (text.startsWith('"') && text.endsWith('"')) {
        try {
          final unquoted = jsonDecode(text);
          if (unquoted is String) text = unquoted;
        } catch (_) {}
      }
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        final status = decoded['status'];
        final body = decoded['body']?.toString() ?? '';
        if (body.contains('#EXTM3U')) {
          return body;
        }
        _note('fetch en página HTTP $status (${body.length} B)');
      }
    } catch (e) {
      _note('fetch en página error: $e');
    }
    return null;
  }

  Future<String?> _downloadManifest(String url) async {
    final inPage = await _fetchManifestInPage(url);
    if (inPage != null && inPage.isNotEmpty) return inPage;
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final request = await client.getUrl(Uri.parse(url));
        request.headers.set('Referer', widget.referer);
        request.headers.set('User-Agent', _kBrowserUa);
        request.headers.set('Accept', '*/*');
        final response = await request.close().timeout(const Duration(seconds: 10));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          _note('manifiesto HTTP ${response.statusCode}');
          return null;
        }
        final body = await response.transform(utf8.decoder).join();
        _note('manifiesto descargado (${body.length} B)');
        return body;
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      _note('manifiesto error: $e');
      return null;
    }
  }

  /// Una playlist de directo permite retroceder si es VOD/EVENT, tiene
  /// `#EXT-X-ENDLIST` o su ventana guarda al menos un par de minutos.
  bool _playlistAllowsRewind(String playlist) {
    if (playlist.contains('#EXT-X-ENDLIST')) return true;
    final type = RegExp(r'#EXT-X-PLAYLIST-TYPE:\s*(\w+)', caseSensitive: false)
        .firstMatch(playlist)
        ?.group(1)
        ?.toUpperCase();
    if (type == 'VOD' || type == 'EVENT') return true;
    var seconds = 0.0;
    for (final m in RegExp(r'#EXTINF:\s*([0-9.]+)').allMatches(playlist)) {
      seconds += double.tryParse(m.group(1) ?? '') ?? 0;
    }
    return seconds >= 120;
  }

  List<LacanchaVariant> _parseVariants(String manifest, String baseUrl) {
    final lines = const LineSplitter().convert(manifest);
    final base = Uri.tryParse(baseUrl);
    final variants = <LacanchaVariant>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      final attrsRaw = line.substring(line.indexOf(':') + 1);
      final attrs = <String, String>{};
      // Separa por comas respetando los valores entrecomillados.
      final re = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
      for (final m in re.allMatches(attrsRaw)) {
        attrs[m.group(1)!] = (m.group(2) ?? '').replaceAll('"', '').trim();
      }
      String? uriLine;
      for (var j = i + 1; j < lines.length; j++) {
        final candidate = lines[j].trim();
        if (candidate.isEmpty || candidate.startsWith('#')) continue;
        uriLine = candidate;
        break;
      }
      if (uriLine == null) continue;
      String abs = uriLine;
      try {
        abs = (base ?? Uri.parse(baseUrl)).resolve(uriLine).toString();
      } catch (_) {}
      int? w;
      int? h;
      final res = attrs['RESOLUTION'];
      if (res != null && res.contains('x')) {
        final parts = res.split('x');
        w = int.tryParse(parts[0]);
        h = int.tryParse(parts[1]);
      }
      variants.add(LacanchaVariant(
        uri: abs,
        bandwidth: int.tryParse(attrs['BANDWIDTH'] ?? ''),
        width: w,
        height: h,
        codecs: attrs['CODECS'],
        frameRate: double.tryParse(attrs['FRAME-RATE'] ?? ''),
      ));
    }
    variants.sort((a, b) => (b.height ?? 0).compareTo(a.height ?? 0));
    return variants;
  }

  void _finish(LacanchaResolvedStream? result) {
    if (_done) return;
    _done = true;
    _poll?.cancel();
    _timeout?.cancel();
    if (mounted) Navigator.of(context).pop(result);
  }

  @override
  void dispose() {
    _poll?.cancel();
    _timeout?.cancel();
    _resolveTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _debug,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // El WebView se pinta de verdad (tamaño real, opacidad 1): con una
            // opacidad casi nula Android no crea la superficie de vídeo y el
            // player no llega a pedir el manifiesto.
            WebViewWidget(controller: _controller),
            // Velo para que el embed no se vea mientras conecta, pero sin
            // ocultar el WebView al compositor.
            const IgnorePointer(
              child: ColoredBox(color: Color(0xB3000000)),
            ),
            SafeArea(
              child: Column(
                children: [
                  const Spacer(),
                  Container(
                    margin: const EdgeInsets.all(16),
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: const Color(0xE6101010),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: AurisPalette.brand,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                _candidate == null
                                    ? 'Conectando con el servidor...'
                                    : 'Manifiesto localizado',
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 14),
                              ),
                            ),
                          ],
                        ),
                        if (_videoState.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            _videoState,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 10,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ],
                        if (_debug) ...[
                          const SizedBox(height: 10),
                          Flexible(
                            child: SingleChildScrollView(
                              child: Text(
                                _log.isEmpty
                                    ? '(sin capturas todavía)'
                                    : _log.join('\n'),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 9,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              TextButton(
                                onPressed: () => _finish(null),
                                child: const Text('Cerrar sonda'),
                              ),
                              TextButton(
                                onPressed: () {
                                  _injectHooks();
                                  _controller.runJavaScript(_kDriveSource);
                                },
                                child: const Text('Reintentar play'),
                              ),
                            ],
                          ),
                        ],
                      ],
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
}
