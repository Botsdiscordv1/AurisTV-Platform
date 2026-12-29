import 'package:auris_core/auris_core.dart';
import 'package:flutter_test/flutter_test.dart';

/// "Continuar Viendo" siempre en formato horizontal (16:9), sin modo adaptativo.
void main() {
  group('SectionComposer: Continuar Viendo nunca degrada a poster', () {
    test('sin bannerUrl en los items sigue siendo wide', () {
      final raw = [
        HomeLayoutSection(
          type: HomeSectionType.continueWatching,
          title: 'Continuar Viendo',
          presentation: SectionPresentation.wide,
          data: [
            MediaItem(id: '1', title: 'A', posterUrl: 'https://x/p1.jpg', type: MediaType.anime),
            MediaItem(id: '2', title: 'B', posterUrl: 'https://x/p2.jpg', type: MediaType.anime),
            MediaItem(id: '3', title: 'C', posterUrl: 'https://x/p3.jpg', type: MediaType.anime),
          ],
        ),
      ];

      final composed = SectionComposer.compose(raw);
      expect(composed.single.presentation, SectionPresentation.wide);
    });

    test('con serverFormat poster sigue siendo wide (exenta del SDUI para esta fila)', () {
      final raw = [
        HomeLayoutSection(
          type: HomeSectionType.continueWatching,
          title: 'Continuar Viendo',
          serverFormat: 'poster',
          presentation: SectionPresentation.poster,
          data: [
            MediaItem(id: '1', title: 'A', posterUrl: 'https://x/p1.jpg', type: MediaType.anime),
          ],
        ),
      ];

      final composed = SectionComposer.compose(raw);
      expect(composed.single.presentation, SectionPresentation.wide);
    });

    test('otras secciones conservan el CONTENT INTEGRITY CHECK (wide → poster)', () {
      final raw = [
        HomeLayoutSection(
          type: HomeSectionType.editorial,
          title: 'Novedades',
          presentation: SectionPresentation.wide,
          data: [
            MediaItem(id: '1', title: 'A', posterUrl: 'https://x/p1.jpg', type: MediaType.anime),
            MediaItem(id: '2', title: 'B', posterUrl: 'https://x/p2.jpg', type: MediaType.anime),
            MediaItem(id: '3', title: 'C', posterUrl: 'https://x/p3.jpg', type: MediaType.anime),
          ],
        ),
      ];

      final composed = SectionComposer.compose(raw);
      expect(composed.single.presentation, SectionPresentation.poster);
    });
  });

  group('continueCardImage: la tarjeta siempre recibe 16:9', () {
    test('pide al proxy recorte w×h exacto 16:9 con fit=cover', () {
      final h = PlaybackHistory(
        contentId: 'c1',
        positionInMilliseconds: 1000,
        durationInMilliseconds: 10000,
        updatedAt: DateTime(2026, 1, 1),
        posterUrl: 'https://cdn.jkanime.net/vertical/poster.jpg',
      );

      final out = continueCardImage(h, width: 800);
      expect(out.contains('w=800'), true);
      expect(out.contains('h=450'), true);
      expect(out.contains('fit=cover'), true);
    });

    test('prefiere bannerUrl (horizontal) sobre posterUrl', () {
      final h = PlaybackHistory(
        contentId: 'c2',
        positionInMilliseconds: 1000,
        durationInMilliseconds: 10000,
        updatedAt: DateTime(2026, 1, 1),
        posterUrl: 'https://cdn.jkanime.net/vertical/poster.jpg',
        bannerUrl: 'https://cdn.jkanime.net/horizontal/backdrop.jpg',
      );

      final out = continueCardImage(h, width: 1280);
      expect(out.contains(Uri.encodeComponent('https://cdn.jkanime.net/horizontal/backdrop.jpg')), true);
      expect(out.contains('w=1280'), true);
      expect(out.contains('h=720'), true);
    });

    test('sin ninguna imagen devuelve cadena vacía', () {
      final h = PlaybackHistory(
        contentId: 'c3',
        positionInMilliseconds: 1000,
        durationInMilliseconds: 10000,
        updatedAt: DateTime(2026, 1, 1),
      );

      expect(continueCardImage(h, width: 800), '');
    });
  });
}
