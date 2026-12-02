import 'package:auris_core/data/models/server/extract_result.dart';
import 'package:flutter_test/flutter_test.dart';

/// Los tests reproducen el orden real del SSE de
/// `/api/extract/stream?...&preferredLang=LAT`: primero llegan 3 embeds
/// (VEEV/STREAMPLAY/STREAMTAPE) y después los streams directos
/// (VOE/MIXDROPP). Antes "gana el primero" fijaba el embed en `result.url`.
void main() {
  VideoTrackOption track(
    String label, {
    bool isEmbed = false,
    bool isDownload = false,
    String quality = 'HD',
    String lang = '',
    String url = '',
    Map<String, String> headers = const {},
  }) =>
      VideoTrackOption(
        label: label,
        url: url.isEmpty ? 'https://cdn.example/$label' : url,
        isEmbed: isEmbed,
        isDownload: isDownload,
        quality: quality,
        lang: lang,
        headers: headers,
      );

  group('extractTrackScore', () {
    test('el stream directo puntúa más que el embed', () {
      final int direct = extractTrackScore(track('voe'));
      final int embed = extractTrackScore(track('veev', isEmbed: true));
      expect(direct, greaterThan(embed));
    });

    test('el idioma preferido desempata entre directos', () {
      final int lat = extractTrackScore(track('voe', lang: 'LAT'),
          preferredLang: 'LAT');
      final int sub = extractTrackScore(track('mixdropp', lang: 'SUB'),
          preferredLang: 'LAT');
      expect(lat, greaterThan(sub));
    });

    test('una descarga nunca se elige sola', () {
      final int download = extractTrackScore(track('dl', isDownload: true));
      final int embed = extractTrackScore(track('veev', isEmbed: true));
      expect(download, lessThan(embed));
    });
  });

  group('rankExtractTracks', () {
    test('ordena embeds primero de llegada → directos primero', () {
      // Orden real del SSE: 3 embeds y después los directos.
      final List<VideoTrackOption> sseOrder = [
        track('veev', isEmbed: true, lang: 'LAT'),
        track('streamplay', isEmbed: true, lang: 'LAT'),
        track('streamtape', isEmbed: true, lang: 'LAT'),
        track('voe', lang: 'LAT'),
        track('voe2', lang: 'LAT'),
        track('mixdropp', lang: 'LAT'),
      ];

      final ranked = rankExtractTracks(sseOrder, preferredLang: 'LAT');

      expect(ranked.first.label, 'voe',
          reason: 'el primer directo debe ganarle a cualquier embed');
      expect(ranked.any((t) => t.isEmbed), isTrue,
          reason: 'los embeds siguen disponibles para elegir a mano');
      // Entre iguales se conserva el orden de llegada (estable).
      expect(ranked.take(3).map((t) => t.label).toList(),
          ['voe', 'voe2', 'mixdropp']);
      expect(ranked.skip(3).map((t) => t.label).toList(),
          ['veev', 'streamplay', 'streamtape']);
    });

    test('con idioma preferido, el directo en ese idioma va primero', () {
      final List<VideoTrackOption> tracks = [
        track('sub-es', lang: 'SUB'),
        track('lat', lang: 'LAT'),
        track('embed-lat', isEmbed: true, lang: 'LAT'),
      ];

      final ranked = rankExtractTracks(tracks, preferredLang: 'LAT');

      expect(ranked.first.label, 'lat');
      // El embed en el idioma preferido pierde contra el directo en otro.
      expect(ranked[1].label, 'sub-es');
      expect(ranked.last.label, 'embed-lat');
    });
  });

  group('rankExtractResult', () {
    test('reescribe url/headers a la mejor pista (directo, no embed)', () {
      const Map<String, String> directHeaders = {
        'Referer': 'https://cinehdplus.org/'
      };
      final result = ExtractResult(
        url: 'https://veev.to/e/abc', // lo que fijaba "gana el primero"
        headers: const {'Referer': 'https://cinehdplus.org/'},
        tracks: [
          track('veev',
              isEmbed: true, lang: 'LAT', url: 'https://veev.to/e/abc'),
          track('voe',
              lang: 'LAT',
              url: 'https://api.auristv.dpdns.org/api/hls/stream.m3u8?x=1',
              headers: directHeaders),
        ],
      );

      final ranked = rankExtractResult(result, preferredLang: 'LAT');

      expect(ranked.url, contains('hls/stream.m3u8'),
          reason: 'result.url debe apuntar al directo, no al embed');
      expect(ranked.headers, directHeaders);
      expect(ranked.tracks.first.label, 'voe');
    });

    test('sin tracks no cambia nada', () {
      final result = ExtractResult(url: 'https://x', headers: const {});
      expect(rankExtractResult(result).url, 'https://x');
    });

    test('una sola pista rellena la url vacía (snapshot SSE inicial)', () {
      final result = ExtractResult(
        url: '',
        headers: const {},
        tracks: [track('veev', isEmbed: true, lang: 'LAT')],
      );

      final ranked = rankExtractResult(result, preferredLang: 'LAT');

      expect(ranked.url, 'https://cdn.example/veev');
    });
  });

  group('pickTrackIndexByLanguage', () {
    test('prefiere el directo aunque el embed llegue primero y coincida idioma', () {
      final tracks = [
        track('veev', isEmbed: true, lang: 'LAT'),
        track('streamplay', isEmbed: true, lang: 'LAT'),
        track('voe', lang: 'LAT'),
        track('mixdropp', lang: 'SUB'),
      ];

      // Objetivo DUB (latino): el embed es DUB pero no es reproducible.
      expect(tracks[pickTrackIndexByLanguage(tracks, 'DUB')].label, 'voe');
      expect(tracks[pickTrackIndexByLanguage(tracks, 'SUB')].label, 'mixdropp');
    });

    test('si solo hay embeds, usa el embed (fallback)', () {
      final tracks = [
        track('veev', isEmbed: true, quality: 'SUB-ES'),
        track('streamplay', isEmbed: true, quality: 'DUB-MX'),
      ];

      expect(tracks[pickTrackIndexByLanguage(tracks, 'DUB')].label,
          'streamplay');
    });

    test('quality "HD" sin tipo cae al lang del SSE', () {
      final tracks = [
        track('a', quality: 'HD', lang: 'SUB'),
        track('b', quality: 'HD', lang: 'LAT'),
      ];

      expect(tracks[pickTrackIndexByLanguage(tracks, 'DUB')].label, 'b');
      expect(tracks[pickTrackIndexByLanguage(tracks, 'SUB')].label, 'a');
    });
  });
}
