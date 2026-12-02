import '../../../core/api/api_endpoints.dart';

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
  final int? color;

  const VideoTrackOption({
    required this.label,
    required this.url,
    this.isEmbed = false,
    this.isDownload = false,
    this.headers = const {},
    this.qualities = const [],
    this.quality = '',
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

