import 'package:auris_core/auris_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// "Continuar Viendo" se sirve de `bannerUrl ?? posterUrl` (continueCardImage):
/// si el historial guarda el hero/póster del DETALLE en bannerUrl, la tarjeta
/// muestra el detalle en lugar del episodio (bug de Movil). Estos tests
/// fijan el contrato de resolución que las 3 apps usan al escribir historial:
/// thumb del episodio en curso > hero del detalle.
void main() {
  List<EpisodeInfo> eps() => const [
        EpisodeInfo(number: 6, id: 61, thumbnail: 'https://cdn/ep6.jpg'),
        EpisodeInfo(number: 7, id: 71, thumbnail: 'https://cdn/ep7.jpg'),
        // Episodio sin thumbnail: debe caer al fallback, no a ''.
        EpisodeInfo(number: 8, id: 81),
      ];

  const detailHero = 'https://cdn/hero-del-detalle.jpg';

  late ProviderContainer container;
  ActivePlayerNotifier notifier() => container.read(activePlayerProvider.notifier);

  Future<void> openSession({required String episode}) async {
    await notifier().play(
      item: MediaItem(
        id: 'Dara-san',
        title: 'Dara-san',
        posterUrl: 'https://cdn/poster-del-detalle.jpg',
        bannerUrl: detailHero,
        type: MediaType.anime,
      ),
      url: 'https://stream.example/ep.m3u8',
      episode: episode,
      // Solo registra la sesión: no crea motor ni abre stream en el test.
      triggerOpen: false,
      createPlayer: false,
    );
  }

  setUp(() => container = ProviderContainer());
  tearDown(() => container.dispose());

  group('episodeThumbnail: thumb del episodio en curso', () {
    test('devuelve el thumb del episodio, no el póster del detalle', () {
      expect(notifier().episodeThumbnail('7', eps()), 'https://cdn/ep7.jpg');
    });

    test('acepta labels tipo "E7" / "EP 6" (no solo numéricos puros)', () {
      expect(notifier().episodeThumbnail('E7', eps()), 'https://cdn/ep7.jpg');
      expect(notifier().episodeThumbnail('EP 6', eps()), 'https://cdn/ep6.jpg');
    });

    test('lista vacía o ausente → null (el caller cae al hero de la ruta)', () {
      expect(notifier().episodeThumbnail('7', const []), isNull);
      expect(notifier().episodeThumbnail('7'), isNull);
    });

    test('sin thumbnail, fuera de lista o sin número → null', () {
      // Ep 8 existe pero no trae thumbnail.
      expect(notifier().episodeThumbnail('8', eps()), isNull);
      // Episodio que no está en la lista cargada.
      expect(notifier().episodeThumbnail('99', eps()), isNull);
      // Películas/temas: label sin número parseable ("Película").
      expect(notifier().episodeThumbnail('Película', eps()), isNull);
    });
  });

  group('resolveEpisodeBanner: prefiere el episodio sobre el hero', () {
    test('con la lista sincronizada devuelve el thumb del episodio', () async {
      await openSession(episode: '7');
      notifier().updateSession(episodes: eps());

      expect(notifier().resolveEpisodeBanner(), 'https://cdn/ep7.jpg');
    });

    test('sin lista cargada cae al banner del item (hero del detalle)', () async {
      await openSession(episode: '7');

      expect(notifier().resolveEpisodeBanner(), detailHero);
    });
  });
}
