import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

@JS('document')
external JSObject get _document;

/// Aplica ganancia de audio (`1.0` = normal, `2.0` = 200 %) al `<video>` que
/// media_kit monta en la página.
///
/// El elemento `<video>` tiene el volumen limitado a 1.0, así que el boost se
/// hace enrutando su audio por un `GainNode` de WebAudio. No toca el volumen
/// del sistema ni el del dispositivo: solo la señal del reproductor.
///
/// Igual que en `player_screen`, el `AudioContext` se crea **solo** cuando
/// hace falta boost (o ya existía): engancharlo con ganancia 1.0 puede dejar
/// el vídeo en silencio si el navegador no permite el grafo por CORS.
void applyWebAudioBoostImpl(double gain) {
  try {
    final nodes =
        _document.callMethod<JSObject>('querySelectorAll'.toJS, 'video'.toJS);
    final int length =
        nodes.getProperty<JSNumber>('length'.toJS).toDartInt;
    for (int i = 0; i < length; i++) {
      final JSObject? video =
          nodes.callMethod<JSObject?>('item'.toJS, i.toJS);
      if (video == null) continue;
      try {
        _applyToVideo(video, gain);
      } catch (_) {
        // Un <video> concreto puede estar en un estado raro; se ignora.
      }
    }
  } catch (e) {
    debugPrint('[AUDIO-BOOST] no se pudo aplicar la ganancia: $e');
  }
}

void _applyToVideo(JSObject video, double gain) {
  JSObject? ctx = video.getProperty<JSObject?>('_aurisAudioCtx'.toJS);

  if (ctx == null) {
    if (gain <= 1.0) return;
    final JSAny? ctor = globalContext.getProperty<JSAny?>('AudioContext'.toJS) ??
        globalContext.getProperty<JSAny?>('webkitAudioContext'.toJS);
    if (ctor == null || ctor.isUndefinedOrNull) return;

    final JSObject created = (ctor as JSFunction).callAsConstructor<JSObject>();
    final JSObject source =
        created.callMethod<JSObject>('createMediaElementSource'.toJS, video);
    final JSObject gainNode = created.callMethod<JSObject>('createGain'.toJS);
    source.callMethod<JSAny?>('connect'.toJS, gainNode);
    gainNode.callMethod<JSAny?>(
      'connect'.toJS,
      created.getProperty<JSObject>('destination'.toJS),
    );

    video.setProperty('_aurisAudioCtx'.toJS, created);
    video.setProperty('_aurisGainNode'.toJS, gainNode);
    ctx = created;
  }

  final String state =
      ctx.getProperty<JSString?>('state'.toJS)?.toDart ?? '';
  if (state == 'suspended') {
    final JSAny? resumed = ctx.callMethod<JSAny?>('resume'.toJS);
    if (resumed is JSPromise) {
      resumed.toDart.then((_) {}, onError: (Object _) {});
    }
  }

  final JSObject? gainNode =
      video.getProperty<JSObject?>('_aurisGainNode'.toJS);
  if (gainNode == null) return;
  final JSObject gainParam = gainNode.getProperty<JSObject>('gain'.toJS);
  final double now =
      ctx.getProperty<JSNumber>('currentTime'.toJS).toDartDouble;
  // Rampa corta: evita chasquidos al mover el slider.
  gainParam.callMethodVarArgs<JSAny?>(
    'setTargetAtTime'.toJS,
    <JSAny?>[gain.toJS, now.toJS, 0.01.toJS],
  );
}
