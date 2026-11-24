import 'auris_player.dart';
import 'media_kit_player.dart';

/// Crea el motor de reproducción activo.
///
/// Por defecto devuelve [MediaKitPlayer] (mpv) en todas las plataformas. El
/// entrypoint de Web registra aquí su propia factoría (`installShakaEngine()`),
/// de modo que `ActivePlayerNotifier` crea el motor nativo del navegador sin
/// que `auris_core` dependa de código web.
class AurisPlayerFactory {
  AurisPlayerFactory._();

  static AurisPlayer Function()? _builder;

  /// Registra la factoría del motor. Debe llamarse antes de abrir la app.
  static void register(AurisPlayer Function() builder) {
    _builder = builder;
  }

  /// `true` si la plataforma registró un motor propio (Web → Shaka).
  static bool get hasCustomEngine => _builder != null;

  /// Crea una instancia nueva del motor activo.
  static AurisPlayer create() {
    final AurisPlayer Function()? builder = _builder;
    if (builder != null) return builder();
    return MediaKitPlayer();
  }
}
