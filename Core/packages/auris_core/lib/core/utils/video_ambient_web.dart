import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

/// Motivos ya reportados: se registra cada uno una sola vez para no llenar la
/// consola con el muestreo de cada 5 s.
final Set<String> _loggedReasons = <String>{};

void _logOnce(String reason, String message) {
  if (_loggedReasons.add(reason)) debugPrint('[AMBIENT] sample: $message');
}

@JS('document')
external JSObject get _document;

@JS('fetch')
external JSPromise<JSObject> _jsFetch(JSString input, JSObject init);

/// Valores medidos en el APK de YouTube (clase `kjv`, config cinemática):
///  * refresco del frame: 5000 ms (adelanto de 4500 ms), crossfade 2500 ms (0,5×).
///  * escala del fondo: 2,0 × 2,0 (`kjv.f` → `kjw(2.0f, 2.0f)`).
///  * radio del degradado: mitad del lado menor del vídeo, en dp (`rkd.b`).
///  * **no hay blur en el cliente**: en el APK ningún `BlurMaskFilter` ni
///    `RenderEffect` toca el bitmap cinemático; llega ya difuminado desde el
///    pipeline de miniaturas. Aquí se copia el frame sin `filter: blur()`: el
///    suavizado lo da el reescalado del buffer diminuto y el degradado radial lo
///    pone la máscara geométrica que aplica [AmbientVideoLayer].
const int _kBufferWidth = 110;
const int _kBufferHeight = 75;

/// Copia el frame actual del `<video>` a un buffer diminuto.
///
/// El buffer de 110×75 es lo que da el degradado al estirarlo sobre el halo: al
/// reducir tanto se promedian los píxeles y queda el color del cuadro sin
/// detalle, sin necesidad de desenfocar.
Uint8List? sampleVideoAmbientFrameImpl() {
  try {
    final video = _findVideo();
    if (video == null) {
      _logOnce(
        'no-video',
        'ningún <video> utilizable todavía '
            '(${_countVideos()} en el DOM, ninguno con frames)',
      );
      return null;
    }

    // Un `<video>` con `src` http(s) de otro origen y sin `crossOrigin` deja el
    // canvas contaminado: `drawImage` funciona pero leer los píxeles lanza
    // `SecurityError`. Los MP4 directos (proxy) caen en ese caso, los HLS no
    // (hls.js los sirve por MSE con `blob:`). Si el servidor permite CORS se
    // activa `crossOrigin='anonymous'` para poder leer los píxeles.
    if (!_ensureCorsReadable(video)) {
      // Todavía no se sabe si el origen permite CORS: dibujar ahora dejaría el
      // canvas contaminado y llenaría la consola de `SecurityError` en cada
      // tick. Se espera al siguiente muestreo (los reintentos del arranque son
      // de 300 ms, así que el primer frame llega enseguida).
      _logOnce(
        'cors-pending',
        'esperando confirmación de CORS antes de leer el frame',
      );
      return null;
    }

    final int videoWidth =
        video.getProperty<JSNumber?>('videoWidth'.toJS)?.toDartInt ?? 0;
    if (videoWidth <= 0) {
      _logOnce('no-frames', '<video> sin frames todavía (videoWidth=0)');
      return null;
    }

    final canvas = _document.callMethod<JSObject>(
      'createElement'.toJS,
      'canvas'.toJS,
    );
    canvas.setProperty('width'.toJS, _kBufferWidth.toJS);
    canvas.setProperty('height'.toJS, _kBufferHeight.toJS);

    final ctx = canvas.callMethod<JSObject?>('getContext'.toJS, '2d'.toJS);
    if (ctx == null) {
      _logOnce('no-2d', 'el canvas 2d no está disponible');
      return null;
    }

    ctx.callMethodVarArgs<JSAny?>(
      'drawImage'.toJS,
      <JSAny>[
        video,
        0.toJS,
        0.toJS,
        _kBufferWidth.toJS,
        _kBufferHeight.toJS,
      ],
    );

    // Un frame oscuro (escena nocturna, opening en negro, bandas del letterbox)
    // produce un ambiente que se lee como negro y el halo desaparece. Se mide su
    // luminancia y, si es bajo, se aclara conservando el tono.
    _liftDarkFrame(ctx, canvas);

    final dataUrl = canvas.callMethod<JSString>('toDataURL'.toJS, 'image/png'.toJS);
    final String text = dataUrl.toDart;
    final int comma = text.indexOf(',');
    if (comma < 0) return null;
    return base64Decode(text.substring(comma + 1));
  } catch (e) {
    // Canvas contaminado o API no disponible: se usa el arte del contenido.
    _logOnce('throw', 'fallo al leer el frame ($e)');
    return null;
  }
}

/// Luminancia media a la que se normaliza el frame: por debajo, el ambiente se
/// aclara con un `screen` de blanco.
const double _kLiftLuma = 0.55;

/// Aclarado máximo aplicado a un frame totalmente negro (alfa del `screen`).
const double _kMaxLift = 0.45;

/// Sube el brillo del buffer cuando el cuadro es oscuro.
///
/// El halo del modo ambiente toma los colores del propio vídeo, así que en
/// escenas oscuras quedaba negro sobre negro. Se mide la luminancia media en una
/// sonda diminuta (16×11, para que el muestreo no sea un único píxel) y se pinta
/// un `screen` de blanco proporcional a lo oscuro que sea el cuadro: los negros
/// suben, los blancos se quedan en blanco y el tono sobrevive.
void _liftDarkFrame(JSObject ctx, JSObject canvas) {
  final probe = _document.callMethod<JSObject>(
    'createElement'.toJS,
    'canvas'.toJS,
  );
  probe.setProperty('width'.toJS, 16.toJS);
  probe.setProperty('height'.toJS, 11.toJS);
  final probeCtx = probe.callMethod<JSObject?>('getContext'.toJS, '2d'.toJS);
  if (probeCtx == null) return;
  probeCtx.callMethodVarArgs<JSAny?>(
    'drawImage'.toJS,
    <JSAny>[
      canvas,
      0.toJS,
      0.toJS,
      16.toJS,
      11.toJS,
    ],
  );
  final JSObject data = probeCtx
      .callMethod<JSObject>(
        'getImageData'.toJS,
        0.toJS,
        0.toJS,
        16.toJS,
        11.toJS,
      )
      .getProperty<JSObject>('data'.toJS);

  const int pixels = 16 * 11;
  double sum = 0;
  for (int i = 0; i < pixels; i++) {
    final int o = i * 4;
    final double r = data.getProperty<JSNumber>('$o'.toJS).toDartInt / 255;
    final double g = data.getProperty<JSNumber>('${o + 1}'.toJS).toDartInt / 255;
    final double b = data.getProperty<JSNumber>('${o + 2}'.toJS).toDartInt / 255;
    sum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }
  final double luma = sum / pixels;
  final double lift =
      ((_kLiftLuma - luma) / _kLiftLuma).clamp(0.0, 1.0) * _kMaxLift;
  if (lift < 0.02) return;

  ctx.setProperty('globalCompositeOperation'.toJS, 'screen'.toJS);
  ctx.setProperty(
    'fillStyle'.toJS,
    'rgba(255,255,255,${lift.toStringAsFixed(3)})'.toJS,
  );
  ctx.callMethodVarArgs<JSAny?>(
    'fillRect'.toJS,
    <JSAny>[0.toJS, 0.toJS, _kBufferWidth.toJS, _kBufferHeight.toJS],
  );
  ctx.setProperty('globalCompositeOperation'.toJS, 'source-over'.toJS);

  _logOnce(
    'lift-${(lift * 10).round()}',
    'frame oscuro (luma=${luma.toStringAsFixed(2)}): aclarado '
        '${(lift * 100).round()}%',
  );
}

/// Número de elementos `<video>` presentes en el documento (diagnóstico).
int _countVideos() {
  try {
    final nodes = _document.callMethod<JSObject>(
      'querySelectorAll'.toJS,
      'video'.toJS,
    );
    return nodes.getProperty<JSNumber>('length'.toJS).toDartInt;
  } catch (_) {
    return -1;
  }
}

/// El `<video>` que media_kit monta como platform view. Se elige el de mayor
/// tamaño para no confundirlo con carteles u otros vídeos de la página.
JSObject? _findVideo() {
  final nodes = _document.callMethod<JSObject>(
    'querySelectorAll'.toJS,
    'video'.toJS,
  );
  final length = nodes.getProperty<JSNumber>('length'.toJS).toDartInt;
  JSObject? best;
  int bestArea = 0;
  for (int i = 0; i < length; i++) {
    final node = nodes.callMethod<JSObject?>('item'.toJS, i.toJS);
    if (node == null) continue;
    final int w = node.getProperty<JSNumber?>('videoWidth'.toJS)?.toDartInt ?? 0;
    final int h = node.getProperty<JSNumber?>('videoHeight'.toJS)?.toDartInt ?? 0;
    final int area = w * h;
    if (area > bestArea) {
      bestArea = area;
      best = node;
    }
  }
  return best;
}

/// Resultado de la sonda CORS por URL: `'pending'`, `'ok'` o `'rejected'`.
/// Se guarda en `globalThis` para sobrevivir a los rebuilds y no repetir la
/// petición cada 5 s.
JSObject _corsCache() {
  final JSObject? existing =
      globalContext.getProperty<JSObject?>('__aurisAmbientCors'.toJS);
  if (existing != null) return existing;
  final JSObject fresh = JSObject();
  globalContext.setProperty('__aurisAmbientCors'.toJS, fresh);
  return fresh;
}

/// Deja el `<video>` en un estado legible desde canvas, sin romper el playback.
///
/// Devuelve `true` cuando el canvas se puede leer ya (mismo origen, `blob:` de
/// MSE o CORS confirmado); `false` mientras la sonda CORS sigue en curso, para
/// no contaminar el canvas dibujando antes de tiempo.
///
/// Solo actúa con `src` http(s) de otro origen (un `blob:` de MSE nunca
/// contamina). Antes de tocar nada sondea el servidor con un `GET` simple
/// (`HEAD` no está soportado por el proxy y `Range` dispararía preflight, que
/// el proxy tampoco permite); si responde CORS se reabre el mismo `src` con
/// `crossOrigin='anonymous'` conservando posición y reproducción. Si el medio
/// falla al recargar, se revierte al modo normal.
bool _ensureCorsReadable(JSObject video) {
  final String src =
      video.getProperty<JSString?>('currentSrc'.toJS)?.toDart ?? '';
  if (src.isEmpty) return true;
  if (!src.startsWith('http://') && !src.startsWith('https://')) return true;

  final Uri? uri = Uri.tryParse(src);
  if (uri == null || uri.origin == Uri.base.origin) return true;

  final JSObject cache = _corsCache();
  final String? state = cache.getProperty<JSString?>(src.toJS)?.toDart;
  final String crossOrigin =
      video.getProperty<JSString?>('crossOrigin'.toJS)?.toDart ?? '';

  if (crossOrigin == 'anonymous') {
    // Ya se activó para este origen. Si la sonda había rechazado esta URL (por
    // ejemplo tras cambiar de episodio), se quita para que el medio cargue.
    if (state == 'rejected') _reload(video, src, crossOrigin: false);
    return true;
  }
  if (state == 'ok') {
    // El origen ya se validó antes (el canvas se pudo leer). Al cambiar de
    // episodio o de fuente, media_kit crea un `<video>` nuevo sin el atributo:
    // sin reaplicarlo el canvas queda contaminado para siempre y el ambiente se
    // queda en el arte del contenido.
    _reload(video, src, crossOrigin: true);
    return true;
  }
  if (state != null) return false; // 'pending': ya hay una sonda en curso.

  cache.setProperty(src.toJS, 'pending'.toJS);

  final JSObject init = JSObject();
  init.setProperty('method'.toJS, 'GET'.toJS);
  init.setProperty('mode'.toJS, 'cors'.toJS);
  init.setProperty('credentials'.toJS, 'omit'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);

  _jsFetch(src.toJS, init).toDart.then(
    (JSObject response) {
      final int status =
          response.getProperty<JSNumber?>('status'.toJS)?.toDartInt ?? 0;
      final String type =
          response.getProperty<JSString?>('type'.toJS)?.toDart ?? '';

      // Solo interesaban las cabeceras: se corta la descarga del vídeo entero.
      final JSObject? body = response.getProperty<JSObject?>('body'.toJS);
      if (body != null) {
        try {
          body.callMethod<JSAny?>('cancel'.toJS);
        } catch (_) {}
      }

      if ((status == 200 || status == 206) && type == 'cors') {
        cache.setProperty(src.toJS, 'ok'.toJS);
        _logOnce('cors-ok', 'CORS aceptado en ${uri.origin}: frame legible');
        _reload(video, src, crossOrigin: true);
      } else {
        cache.setProperty(src.toJS, 'rejected'.toJS);
        _logOnce(
          'cors-reject',
          'CORS rechazado en ${uri.origin} (status=$status type=$type): '
              'canvas contaminado, se usa el arte del contenido',
        );
        // El elemento ya venía con `crossOrigin` de una URL anterior: con esta
        // el servidor no permite CORS, así que se quita para que cargue.
        final String applied =
            video.getProperty<JSString?>('crossOrigin'.toJS)?.toDart ?? '';
        if (applied == 'anonymous') {
          _reload(video, src, crossOrigin: false);
        }
      }
    },
    onError: (Object _) {
      cache.setProperty(src.toJS, 'rejected'.toJS);
    },
  );

  // Sonda lanzada: hasta que responda no se puede leer el canvas.
  return false;
}

/// Reabre el mismo `src` conservando la posición y el estado de reproducción.
///
/// `crossOrigin` se fija antes de asignar `src` (es lo único que decide si el
/// fetch del medio usa CORS). Un `error` revierte a la carga normal para no
/// dejar el reproductor roto.
void _reload(
  JSObject video,
  String src, {
  required bool crossOrigin,
  bool? playing,
}) {
  final bool wasPlaying = playing ??
      !(video.getProperty<JSBoolean?>('paused'.toJS)?.toDart ?? true);
  final double at =
      video.getProperty<JSNumber?>('currentTime'.toJS)?.toDartDouble ?? 0;

  late final JSFunction restoreTime;
  restoreTime = ((JSAny? event) {
    video.callMethod<JSAny?>(
      'removeEventListener'.toJS,
      'loadedmetadata'.toJS,
      restoreTime,
    );
    try {
      video.setProperty('currentTime'.toJS, at.toJS);
    } catch (_) {}
  }).toJS;

  late final JSFunction resume;
  resume = ((JSAny? event) {
    video.callMethod<JSAny?>('removeEventListener'.toJS, 'canplay'.toJS, resume);
    if (!wasPlaying) return;
    final JSAny? played = video.callMethod<JSAny?>('play'.toJS);
    if (played is JSPromise) {
      played.toDart.then((_) {}, onError: (Object _) {});
    }
  }).toJS;

  late final JSFunction onError;
  onError = ((JSAny? event) {
    video.callMethod<JSAny?>('removeEventListener'.toJS, 'error'.toJS, onError);
    if (!crossOrigin) return;

    // Un error suelto con CORS (un seek, un segmento cortado) no significa que
    // el origen no lo permita: se reintenta una vez antes de degradar, porque
    // degradar deja el canvas contaminado y el ambiente pierde los colores del
    // vídeo hasta el siguiente cambio de stream.
    final JSObject cache = _corsCache();
    final String retryKey = '$src#retry';
    final int retries =
        cache.getProperty<JSNumber?>(retryKey.toJS)?.toDartInt ?? 0;
    if (retries < 1) {
      cache.setProperty(retryKey.toJS, (retries + 1).toJS);
      _reload(video, src, crossOrigin: true, playing: wasPlaying);
      return;
    }

    // Con CORS el medio no cargó (token caducado, cabecera, ...): se vuelve al
    // modo normal y se marca la URL para no reintentarlo.
    cache.setProperty(src.toJS, 'rejected'.toJS);
    _reload(video, src, crossOrigin: false, playing: wasPlaying);
  }).toJS;

  video.callMethod<JSAny?>('addEventListener'.toJS, 'loadedmetadata'.toJS, restoreTime);
  video.callMethod<JSAny?>('addEventListener'.toJS, 'error'.toJS, onError);
  if (wasPlaying) {
    video.callMethod<JSAny?>('addEventListener'.toJS, 'canplay'.toJS, resume);
  }

  if (crossOrigin) {
    video.setProperty('crossOrigin'.toJS, 'anonymous'.toJS);
  } else {
    video.callMethod<JSAny?>('removeAttribute'.toJS, 'crossorigin'.toJS);
  }
  video.setProperty('src'.toJS, src.toJS);
  video.callMethod<JSAny?>('load'.toJS);
}
