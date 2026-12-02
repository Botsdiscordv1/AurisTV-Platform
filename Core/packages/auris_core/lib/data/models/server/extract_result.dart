import '../../../core/api/api_endpoints.dart';
import '../../../core/utils/source_utils.dart';

class QualityOption {
  final String key;
  final String label;
  final String url;
  final Map<String, String> headers;
  final int? height;
  final int? bandwidth;

  const QualityOption({
    required this.key,
    required this.label,
    required this.url,
    this.headers = const {},
    this.height,
    this.bandwidth,
  });

  factory QualityOption.fromJson(Map<String, dynamic> json) {
    final rawUrl = json['url'] as String? ?? '';
    return QualityOption(
      key: json['key'] as String? ?? '',
      label: json['label'] as String? ?? '',
      url: ApiEndpoints.fixUrl(rawUrl),
      headers: (json['headers'] as Map<String, dynamic>?)
              ?.map((k, v) => MapEntry(k, v.toString())) ??
          {},
      height: json['height'] as int?,
      bandwidth: json['bandwidth'] as int?,
    );
  }
}

class VideoTrackOption {
  final String label;
  final String url;
  final bool isEmbed;
  final bool isDownload;
  final Map<String, String> headers;
  final List<QualityOption> qualities;
  final String quality;

  /// Idioma real de la pista (`"lang": "LAT"` en el SSE). Va aparte de
  /// `quality`, que en la mayoría de servidores es solo la resolución ('HD')
  /// y por eso no sirve para elegir idioma.
  final String lang;
  final int? color;

  const VideoTrackOption({
    required this.label,
    required this.url,
    this.isEmbed = false,
    this.isDownload = false,
    this.headers = const {},
    this.qualities = const [],
    this.quality = '',
    this.lang = '',
    this.color,
  });

  VideoTrackOption copyWith({
    String? label,
    String? url,
    bool? isEmbed,
    bool? isDownload,
    Map<String, String>? headers,
    List<QualityOption>? qualities,
    String? quality,
    String? lang,
    int? color,
  }) {
    return VideoTrackOption(
      label: label ?? this.label,
      url: url ?? this.url,
      isEmbed: isEmbed ?? this.isEmbed,
      isDownload: isDownload ?? this.isDownload,
      headers: headers ?? this.headers,
      qualities: qualities ?? this.qualities,
      quality: quality ?? this.quality,
      lang: lang ?? this.lang,
      color: color ?? this.color,
    );
  }

  factory VideoTrackOption.fromJson(Map<String, dynamic> json) {
    final rawUrl = json['url'] as String? ?? '';
    return VideoTrackOption(
      label: json['label'] as String? ?? '',
      url: ApiEndpoints.fixUrl(rawUrl),
      isEmbed: json['isEmbed'] as bool? ?? false,
      isDownload: json['isDownload'] as bool? ?? false,
      lang: json['lang'] as String? ?? '',
      headers: (json['headers'] as Map<String, dynamic>?)
              ?.map((k, v) => MapEntry(k, v.toString())) ??
          {},
      qualities: (json['qualities'] as List<dynamic>?)
              ?.map((q) => QualityOption.fromJson(q as Map<String, dynamic>))
              .toList() ??
          const [],
      quality: json['quality'] as String? ?? '',
      color: json['color'] is int ? json['color'] : (json['color'] is String ? int.tryParse(json['color'].toString().replaceAll('#', '0xFF')) : null),
    );
  }
}

class ExtractResult {
  final String url;
  final Map<String, String> headers;
  final List<VideoTrackOption> tracks;
  final List<QualityOption> qualities;

  const ExtractResult({
    required this.url,
    required this.headers,
    this.tracks = const [],
    this.qualities = const [],
  });

  ExtractResult copyWith({
    String? url,
    Map<String, String>? headers,
    List<VideoTrackOption>? tracks,
    List<QualityOption>? qualities,
  }) {
    return ExtractResult(
      url: url ?? this.url,
      headers: headers ?? this.headers,
      tracks: tracks ?? this.tracks,
      qualities: qualities ?? this.qualities,
    );
  }

  factory ExtractResult.fromJson(Map<String, dynamic> json) {
    final rawUrl = json['url'] as String? ?? '';
    return ExtractResult(
      url: ApiEndpoints.fixUrl(rawUrl),
      headers: (json['headers'] as Map<String, dynamic>?)
              ?.map((k, v) => MapEntry(k, v.toString())) ??
          {},
      tracks: (json['tracks'] as List<dynamic>?)
              ?.map((t) => VideoTrackOption.fromJson(t as Map<String, dynamic>))
              .toList() ??
          const [],
      qualities: (json['qualities'] as List<dynamic>?)
              ?.map((q) => QualityOption.fromJson(q as Map<String, dynamic>))
              .toList() ??
          const [],
    );
  }
}

// ============================================================================
// Ranking de pistas: directo > embed, y idioma preferido primero.
// ============================================================================

/// Puntuación de una pista para elegirla automáticamente.
///
/// El SSE de `/api/extract/stream` emite primero los embeds (`isEmbed: true`,
/// páginas tipo `veev.to/e/...` que el motor nativo NO puede reproducir) y
/// solo después los streams directos HLS/MP4. Sin este orden, "gana el
/// primero" dejaba elegido el embed y ninguna plataforma reproducía nada.
///
/// - Stream directo (HLS/MP4): 10
/// - Embed: 0
/// - Coincide con el idioma preferido: +1
/// - Descarga (`isDownload`): nunca se elige sola (-1)
int extractTrackScore(VideoTrackOption track, {String preferredLang = ''}) {
  if (track.isDownload) return -1;
  int score = track.isEmbed ? 0 : 10;
  if (_matchesPreferredLang(track, preferredLang)) score += 1;
  return score;
}

/// ¿La pista está en el idioma preferido (`LAT`/`CAST`/`SUB`)?
///
/// Usa el campo `lang` del SSE cuando existe y si no infiere desde `quality`
/// (p. ej. `SUB-ES`, `DUB-MX`) con las mismas reglas que `trackQualityType`.
bool _matchesPreferredLang(VideoTrackOption track, String preferredLang) {
  final String pref = preferredLang.toUpperCase();
  if (pref.isEmpty) return false;

  final String lang = track.lang.toUpperCase();
  if (lang.isNotEmpty) {
    if (lang == pref) return true;
    // `SUB` es el original con subtítulos: el servidor lo etiqueta EN/ENG.
    if (pref == 'SUB' && (lang == 'EN' || lang == 'ENG')) return true;
    return false;
  }

  final String type = trackQualityType(track.quality);
  if (type.isEmpty) return false;
  if (pref == 'LAT') return type == 'DUB';
  if (pref == 'CAST') return type == 'CAST';
  if (pref == 'SUB') return type == 'SUB';
  return false;
}

/// Ordena las pistas: directas antes que embeds y con el idioma preferido
/// primero. Orden estable: a igual puntuación se conserva el orden de llegada.
List<VideoTrackOption> rankExtractTracks(
  List<VideoTrackOption> tracks, {
  String preferredLang = '',
}) {
  if (tracks.length <= 1) return tracks;
  final List<({int i, VideoTrackOption t})> indexed = [
    for (int i = 0; i < tracks.length; i++) (i: i, t: tracks[i]),
  ];
  indexed.sort((a, b) {
    final int sa = extractTrackScore(a.t, preferredLang: preferredLang);
    final int sb = extractTrackScore(b.t, preferredLang: preferredLang);
    if (sa != sb) return sb.compareTo(sa);
    return a.i.compareTo(b.i);
  });
  return [for (final e in indexed) e.t];
}

/// Reordena `tracks` y reescribe `url`/`headers`/`qualities` para que apunten
/// a la mejor pista. Así el consumidor que solo mira `result.url` (los guards
/// "cambió la URL" de los players) termina apuntando al stream directo y no
/// al primer embed que llegó.
ExtractResult rankExtractResult(
  ExtractResult result, {
  String preferredLang = '',
}) {
  if (result.tracks.isEmpty) return result;
  final List<VideoTrackOption> ranked =
      rankExtractTracks(result.tracks, preferredLang: preferredLang);
  final VideoTrackOption best = ranked.first;
  // Solo se reescribe la URL si aporta algo: misma URL no cambia nada.
  if (best.url.isEmpty || best.url == result.url) {
    return result.copyWith(tracks: ranked);
  }
  return ExtractResult(
    url: best.url,
    headers: best.headers.isNotEmpty ? best.headers : result.headers,
    tracks: ranked,
    qualities: best.qualities.isNotEmpty ? best.qualities : result.qualities,
  );
}

/// Índice de la pista a elegir entre `tracks` para un tipo de idioma objetivo
/// (`DUB`/`CAST`/`SUB`). Prefiere siempre las pistas directas: los embeds solo
/// se consideran si no hay ningún stream directo disponible.
///
/// El idioma se comprueba en `quality` (`SUB-ES`, `DUB-MX`) y también en el
/// campo `lang` del SSE (`LAT`/`CAST`/`SUB`), porque muchos servidores mandan
/// `quality: "HD"` y ahí el tipo no dice nada.
///
/// Reglas (iguales a las del selector histórico): tipo objetivo → SUB →
/// DUB → CAST → primera directa disponible.
int pickTrackIndexByLanguage(List<VideoTrackOption> tracks, String targetType) {
  if (tracks.isEmpty) return 0;
  final List<int> direct = [
    for (int i = 0; i < tracks.length; i++)
      if (!tracks[i].isEmbed) i,
  ];
  final List<int> pool = direct.isNotEmpty
      ? direct
      : [for (int i = 0; i < tracks.length; i++) i];

  bool matches(VideoTrackOption t, String type) {
    if (trackQualityType(t.quality) == type) return true;
    final String lang = t.lang.toUpperCase();
    if (lang.isEmpty) return false;
    switch (type) {
      case 'DUB':
        return lang == 'LAT' || lang == 'DUB';
      case 'CAST':
        return lang == 'CAST';
      case 'SUB':
        return lang == 'SUB' || lang == 'EN' || lang == 'ENG';
    }
    return false;
  }

  int find(String type) =>
      pool.firstWhere((i) => matches(tracks[i], type), orElse: () => -1);

  final int target = find(targetType);
  if (target >= 0) return target;
  final int sub = find('SUB');
  if (sub >= 0) return sub;
  final int dub = find('DUB');
  if (dub >= 0) return dub;
  final int cast = find('CAST');
  if (cast >= 0) return cast;
  return pool.first;
}

