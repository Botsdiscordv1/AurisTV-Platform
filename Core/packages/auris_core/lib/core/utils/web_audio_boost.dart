import 'web_audio_boost_stub.dart'
    if (dart.library.js_interop) 'web_audio_boost_web.dart' as impl;

/// Aplica una ganancia de audio al `<video>` de la página.
///
/// `1.0` es volumen normal; `2.0` equivale al boost del 200 %. En plataformas
/// que no son Web no hace nada: ahí el boost lo maneja el propio motor o no
/// existe.
void applyWebAudioBoost(double gain) => impl.applyWebAudioBoostImpl(gain);
