import 'package:auris_core/data/models/server/search_result.dart';
import 'package:auris_core/data/providers/content_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regresión: el hero de películas no trae `url` de página, así que
/// `HomeItem.fromJson` cae a `detailUrl`, que es una ruta relativa de API
/// (`/api/detail/movie?title=…`). Esa ruta llegaba a la ficha como fuente
/// seleccionada y el extract la rechazaba con
/// `[SECURITY] URL con esquema no permitido`.
void main() {
  const detailApiUrl =
      '/api/detail/movie?title=Quasimodo%2C%20el%20alma%20de%20Par%C3%ADs';
  const realPageUrl = 'https://onlypelis.com/pelicula/quasimodo-el-alma-de-paris/';

  ProviderContainer buildContainer() {
    final container = ProviderContainer(overrides: [
      contentSearchProvider.overrideWith((ref, params) async => SearchResponse(
            query: params.query,
            category: params.category,
            count: 0,
            results: const [],
          )),
    ]);
    addTearDown(container.dispose);
    return container;
  }

  test('una fuente cuya URL no es http nunca entra en la lista', () {
    final container = buildContainer();

    final sources = container.read(discoveredSourcesProvider(
      DiscoveredSourcesParams(
        title: 'Quasimodo, el alma de París',
        category: 'movie',
        source: 'OnlyPelis',
        url: detailApiUrl,
        initialSources: [
          const SearchResult(
            title: 'Quasimodo, el alma de París',
            url: detailApiUrl,
            source: 'OnlyPelis',
            quality: 'Película',
            thumbnail: '',
          ),
        ],
      ),
    ));

    expect(sources, isEmpty,
        reason: 'sin URL http la fuente no es reproducible y no debe ofrecerse');
  });

  test('con la URL real anidada en sources, esa es la que se ofrece', () {
    final container = buildContainer();

    final sources = container.read(discoveredSourcesProvider(
      DiscoveredSourcesParams(
        title: 'Quasimodo, el alma de París',
        category: 'movie',
        source: 'OnlyPelis',
        url: detailApiUrl,
        initialSources: [
          const SearchResult(
            title: 'Quasimodo, el alma de París',
            url: detailApiUrl,
            source: 'OnlyPelis',
            quality: 'Película',
            thumbnail: '',
            sources: [
              SourceItem(
                source: 'OnlyPelis',
                url: realPageUrl,
                quality: 'Película',
              ),
            ],
          ),
        ],
      ),
    ));

    expect(sources.map((s) => s.url), contains(realPageUrl));
    expect(sources.map((s) => s.url), isNot(contains(detailApiUrl)));
    expect(sources.every((s) => s.url.startsWith('http')), isTrue);
  });
}
