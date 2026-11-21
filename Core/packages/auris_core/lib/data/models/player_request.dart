/// Parámetros necesarios para abrir el reproductor en la ruta de watch.
///
/// Sustituye al antiguo `PlayerScreen` como objeto de transporte: la pantalla
/// que reproduce es el watch/embed, así que aquí solo viajan los datos de la
/// sesión (contenido, fuente, episodio y metadatos), nunca UI.
class PlayerRequest {
  final String contentId;
  final String sourceUrl;
  final String source;
  final String? episode;
  final int? season;
  final String? serverName;
  final int? startPosition;
  final String? category;

  /// Kind granular ('anime', 'series', 'movie', ...) para historial fiel.
  final String? kind;
  final int? year;
  final String? certification;
  final int? totalEpisodes;
  final String? title;
  final String? metadataTitle;
  final String? episodeTitle;
  final String? posterUrl;
  final String? bannerUrl;
  final String? logoUrl;
  final String? video720;
  final String? video1080;

  /// Reproducción en vivo: no escribe historial ni propone reanudar.
  final bool skipResume;
  final bool isLive;

  const PlayerRequest({
    required this.contentId,
    required this.sourceUrl,
    this.source = '',
    this.episode,
    this.season,
    this.serverName,
    this.startPosition,
    this.category,
    this.kind,
    this.year,
    this.certification,
    this.totalEpisodes,
    this.title,
    this.metadataTitle,
    this.episodeTitle,
    this.posterUrl,
    this.bannerUrl,
    this.logoUrl,
    this.video720,
    this.video1080,
    this.skipResume = false,
    this.isLive = false,
  });
}
