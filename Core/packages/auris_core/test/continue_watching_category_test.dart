import 'package:flutter_test/flutter_test.dart';
import 'package:auris_core/data/providers/library_providers.dart';
import 'package:auris_core/data/models/playback_history.dart';

/// Reproduce el bug real de la fila "Continuar Viendo" por pestaña:
///  - Una obra de anime abierta desde la pestaña "Series" (o desde Inicio
///    con `type == series`) guarda `category='series'` pero `kind='anime'`.
///    Con el filtro viejo (que solo miraba `category`) la tarjeta NO aparecía
///    en Animes y SÍ se colaba en Series.
///  - Entradas antiguas sin `kind`/`type` se clasifican por fuente/URL.
PlaybackHistory _history({
  String? category,
  String? kind,
  String? type,
  String? source,
  String? url,
  String title = 'Obra',
}) =>
    PlaybackHistory(
      contentId: title,
      title: title,
      positionInMilliseconds: 10 * 60 * 1000,
      durationInMilliseconds: 24 * 60 * 1000,
      updatedAt: DateTime.now(),
      category: category,
      kind: kind,
      type: type,
      source: source,
      url: url,
    );

void main() {
  group('continueWatchingMatchesCategory — bug "Animes no muestra / Series cuela"', () {
    test('category="series" pero kind="anime" → va a Animes, NO a Series', () {
      final h = _history(category: 'series', kind: 'anime', title: 'Frieren');

      expect(continueWatchingMatchesCategory(h, 'animes'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'inicio'), isTrue);
    });

    test('category="anime" normal → va a Animes', () {
      final h = _history(category: 'anime', kind: 'anime', title: 'Dandadan');

      expect(continueWatchingMatchesCategory(h, 'animes'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'películas'), isFalse);
    });

    test('kind="movie_anime" → Animes (nunca Películas)', () {
      final h = _history(category: 'movie', kind: 'movie_anime', title: 'Kimi no Na wa');

      expect(continueWatchingMatchesCategory(h, 'animes'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'películas'), isFalse);
    });

    test('type="Series" con category="anime" sigue siendo anime (gana la señal anime)', () {
      final h = _history(category: 'anime', type: 'Series', title: 'One Piece');

      expect(continueWatchingMatchesCategory(h, 'animes'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
    });

    test('Serie de verdad → Series, ni Animes ni Películas', () {
      final h = _history(category: 'series', kind: 'series', title: 'Breaking Bad');

      expect(continueWatchingMatchesCategory(h, 'series'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'animes'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'películas'), isFalse);
    });

    test('Película → Películas, ni Series ni Animes', () {
      final h = _history(category: 'movie', kind: 'movie', title: 'Inception');

      expect(continueWatchingMatchesCategory(h, 'películas'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'animes'), isFalse);
    });

    test('KDrama → KDramas', () {
      final h = _history(category: 'kdrama', kind: 'kdrama', title: 'Crash Landing');

      expect(continueWatchingMatchesCategory(h, 'kdrama'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'animes'), isFalse);
    });

    test('Entrada antigua sin kind/type: fuente exclusiva de anime → Animes', () {
      final h = _history(
        category: 'series',
        source: 'JKAnime',
        url: 'https://jkanime.net/una-obra/',
        title: 'Sin kind',
      );

      expect(continueWatchingMatchesCategory(h, 'animes'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
    });

    test('Entrada sin ninguna señal de categoría → solo se muestra en Inicio', () {
      final h = _history(title: 'Desconocido');

      expect(continueWatchingMatchesCategory(h, 'inicio'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'animes'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'series'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'películas'), isFalse);
      expect(continueWatchingMatchesCategory(h, 'kdrama'), isFalse);
    });

    test('Película de dorama (movie_dorama) → Películas y KDramas, nunca Animes', () {
      final h = _history(category: 'movie_dorama', kind: 'movie_dorama', title: 'Dorama la peli');

      expect(continueWatchingMatchesCategory(h, 'películas'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'kdrama'), isTrue);
      expect(continueWatchingMatchesCategory(h, 'animes'), isFalse);
    });
  });
}
