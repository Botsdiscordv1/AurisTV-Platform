import 'dart:async';
import 'dart:convert';

/// Un evento SSE ya decodificado.
class SseEvent {
  /// Nombre del evento (`event:`); por defecto `message`.
  final String type;

  /// Datos del evento (`data:`), con las líneas múltiples unidas por `\n`.
  final String data;

  /// Identificador opcional (`id:`).
  final String? id;

  const SseEvent({required this.type, required this.data, this.id});

  @override
  String toString() => 'SseEvent($type, ${data.length} chars)';
}

/// Decodifica un stream `text/event-stream` según la spec de WHATWG:
///
/// - Acepta finales de línea `\n`, `\r\n` y `\r` (incluso `\r\n` partido entre
///   dos chunks).
/// - Los campos pueden venir sin espacio después de los dos puntos.
/// - Varias líneas `data:` se unen con `\n` y se entregan en un solo evento.
/// - Las líneas de comentario (`:`) y los keep-alives se ignoran.
/// - Un evento sin `data` no se emite (no tiene contenido útil).
///
/// El bytes→texto se hace con `utf8.decoder`, que mantiene el estado entre
/// chunks: un carácter multibyte partido entre dos paquetes de red no rompe la
/// decodificación (antes `utf8.decode(chunk)` lanzaba FormatException y mataba
/// el stream completo).
Stream<SseEvent> decodeSse(Stream<List<int>> bytes) async* {
  final StringBuffer data = StringBuffer();
  String eventType = 'message';
  String? lastId;
  bool hasData = false;
  String buffer = '';

  void reset() {
    data.clear();
    eventType = 'message';
    hasData = false;
  }

  /// Cierra el evento en curso (si tiene datos) y limpia el estado.
  SseEvent? takeEvent() {
    if (!hasData) {
      reset();
      return null;
    }
    final String payload = data.toString();
    final SseEvent event = SseEvent(
      type: eventType,
      // La spec elimina el último salto de línea del bloque data.
      data: payload.endsWith('\n')
          ? payload.substring(0, payload.length - 1)
          : payload,
      id: lastId,
    );
    reset();
    return event;
  }

  void handleField(String line) {
    if (line.isEmpty || line.startsWith(':')) return;

    final int colon = line.indexOf(':');
    final String field = colon == -1 ? line : line.substring(0, colon);
    var value = colon == -1 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);

    switch (field) {
      case 'event':
        eventType = value.isEmpty ? 'message' : value;
        break;
      case 'data':
        data.write(value);
        data.write('\n');
        hasData = true;
        break;
      case 'id':
        if (!value.contains('\u0000')) lastId = value;
        break;
      default:
        // `retry:` y campos desconocidos se ignoran.
        break;
    }
  }

  await for (final chunk in bytes.transform(utf8.decoder)) {
    buffer += chunk;
    int start = 0;
    int i = 0;

    while (i < buffer.length) {
      final int unit = buffer.codeUnitAt(i);
      if (unit != 0x0A && unit != 0x0D) {
        i++;
        continue;
      }
      // Un CR al final del chunk puede ser la primera mitad de un CRLF:
      // esperamos al siguiente chunk para no inventar una línea vacía.
      if (unit == 0x0D && i + 1 >= buffer.length) break;

      final bool isCrLf = unit == 0x0D && buffer.codeUnitAt(i + 1) == 0x0A;
      final String line = buffer.substring(start, i);
      i += isCrLf ? 2 : 1;
      start = i;

      if (line.isEmpty) {
        final SseEvent? event = takeEvent();
        if (event != null) yield event;
      } else {
        handleField(line);
      }
    }

    buffer = buffer.substring(start);
  }

  // Restos sin salto de línea final (servidores que cierran el cuerpo así).
  if (buffer.endsWith('\r')) {
    buffer = buffer.substring(0, buffer.length - 1);
  }
  if (buffer.isNotEmpty) {
    handleField(buffer);
    buffer = '';
  }

  final SseEvent? tail = takeEvent();
  if (tail != null) yield tail;
}
