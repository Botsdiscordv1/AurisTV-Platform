import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Cómo recibe la entrada el reproductor embebido.
///
/// No cambia los controles ni el estado del player: solo qué gestos y ayudas se
/// habilitan. Web/Desktop vive de hover + teclado; Android/iOS, de toque.
enum EmbeddedInputMode {
  /// Ratón y teclado: el hover revela los controles y los atajos responden.
  desktop,

  /// Táctil: sin hover ni atajos de teclado (el toque y la pulsación larga ya
  /// los maneja el `GestureDetector` del player).
  touch,

  /// Resuelve por plataforma en tiempo de ejecución.
  auto,
}

/// `true` si [mode] debe comportarse como entrada táctil.
bool isEmbeddedTouchInput(EmbeddedInputMode mode) {
  switch (mode) {
    case EmbeddedInputMode.touch:
      return true;
    case EmbeddedInputMode.desktop:
      return false;
    case EmbeddedInputMode.auto:
      if (kIsWeb) return false;
      return defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;
  }
}

/// Pinta la capa de vídeo del reproductor embebido.
///
/// Con `null` el player usa la superficie del motor activo: el `<video>` de
/// Shaka en Web o la textura de `media_kit` (`Video`) en escritorio. Android
/// puede inyectar aquí una superficie nativa (`FittedMobileVideoSurface`) sin
/// duplicar los controles ni el estado del player.
typedef EmbeddedVideoLayerBuilder = Widget Function(
  BuildContext context, {
  required Player player,
  VideoController? controller,
  required double aspectRatio,
});
