import 'auris_exo_player.dart';

/// Cesión de una reproducción viva entre dos vistas de la plataforma (watch
/// embebido → pantalla completa `/player`).
///
/// El watch y el player grande comparten UN solo motor: al pulsar expandir se
/// deja aquí el `AurisExoPlayer` que ya está sonando, con el stream resuelto,
/// sus headers y la posición real. La pantalla completa lo adopta en vez de
/// re-extraer la fuente y reabrir el stream (eso era el spinner de segundos).
/// Al volver atrás el motor se devuelve para que el watch siga sin cortes.
class PlaybackHandoff {
  PlaybackHandoff._();

  /// Motor nativo que sigue reproduciendo. `null` si el cambio lo hace
  /// media_kit (en ese modo el `Player` ya es global y no hay nada que ceder).
  static AurisExoPlayer? engine;

  /// Stream ya resuelto y sus cabeceras HTTP.
  static String streamUrl = '';
  static Map<String, String> headers = const <String, String>{};

  /// Posición del motor en el momento de la cesión.
  static Duration position = Duration.zero;

  /// `true` mientras la pantalla completa posee el motor. El watch que lo cedió
  /// no debe pararlo en su dispose (seguiría sonando allí).
  static bool adoptedByFullscreen = false;

  /// El motor lo creó la pantalla completa (no lo cedió el watch). Si se deja
  /// aquí al entrar a PiP, al terminar la sesión hay que liberarlo en vez de
  /// devolverlo a un watch que no existe.
  static bool disposeWhenReleased = false;

  static bool get hasStream => streamUrl.isNotEmpty;

  static void transfer({
    required String streamUrl,
    required Map<String, String> headers,
    required Duration position,
    AurisExoPlayer? engine,
    bool disposeWhenReleased = false,
  }) {
    PlaybackHandoff.engine = engine;
    PlaybackHandoff.streamUrl = streamUrl;
    PlaybackHandoff.headers = headers;
    PlaybackHandoff.position = position;
    PlaybackHandoff.disposeWhenReleased = disposeWhenReleased;
    PlaybackHandoff.adoptedByFullscreen = false;
  }

  static void clear() {
    engine = null;
    adoptedByFullscreen = false;
    disposeWhenReleased = false;
    streamUrl = '';
    headers = const <String, String>{};
    position = Duration.zero;
  }
}
