/// Web: no hay `dart:io`, así que no se puede abrir el socket por IP ni hacer
/// TLS con SNI manual. Devuelve `null` y el llamador sigue su curso normal.
class DohTransport {
  DohTransport._();

  static Future<String?> fetchText(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 12),
  }) async =>
      null;
}
