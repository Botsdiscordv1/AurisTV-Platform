import 'package:flutter/widgets.dart';

/// Pinta la capa de vídeo del motor activo cuando la plataforma no usa la
/// textura de `media_kit` (Web → `<video>` gestionado por Shaka Player).
typedef WebVideoSurfaceBuilder = Widget Function({
  required double aspectRatio,
  Key? key,
});

/// Punto de inyección de la superficie de vídeo web.
///
/// `auris_core` no puede importar `dart:ui_web` (no compila en Android/iOS/
/// Desktop), así que el entrypoint de Web registra aquí un builder que devuelve
/// su `HtmlElementView`. Con `null` se usa la textura de media_kit, que es el
/// comportamiento del resto de plataformas.
class WebVideoSurface {
  WebVideoSurface._();

  static WebVideoSurfaceBuilder? builder;

  /// `true` si hay una superficie web registrada.
  static bool get isAvailable => builder != null;

  /// Construye la superficie registrada o `null` si no hay ninguna.
  static Widget? build({required double aspectRatio, Key? key}) {
    final WebVideoSurfaceBuilder? b = builder;
    if (b == null) return null;
    return b(aspectRatio: aspectRatio, key: key);
  }
}
