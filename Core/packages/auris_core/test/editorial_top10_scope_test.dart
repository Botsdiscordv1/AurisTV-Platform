import 'package:auris_core/auris_core.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

/// El endpoint `/api/home/top10/personalized` ("Top 10 Animes del Día") vive
/// en el servidor ANIME. Antes se consultaba en TODAS las llamadas a
/// `getEditorial` y pisaba la primera sección con cara de "Top 10" de
/// cualquier categoría, así que el TOP10 de animes se colaba en Películas,
/// Series y KDrama.
///
/// Estas pruebas fijan el alcance correcto: solo se pide (y solo sustituye
/// secciones) cuando el editorial incluye la fuente anime.
class _FakeApiClient extends ApiClient {
  final List<({String path, String? baseUrl})> requests = [];
  final Map<String, Map<String, dynamic>> editorialByBaseUrl = {};
  Map<String, dynamic>? personalizedTop10;

  bool get requestedPersonalizedTop10 =>
      requests.any((r) => r.path == '/api/home/top10/personalized');

  @override
  Future<Response<T>> get<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    String? baseUrl,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    requests.add((path: path, baseUrl: baseUrl));

    if (path == ApiEndpoints.homeEditorial) {
      final body = editorialByBaseUrl[baseUrl];
      if (body == null) {
        throw DioException(requestOptions: RequestOptions(path: path));
      }
      return Response<T>(requestOptions: RequestOptions(path: path), data: body as T);
    }

    if (path == '/api/home/top10/personalized') {
      final body = personalizedTop10;
      if (body == null) {
        throw DioException(requestOptions: RequestOptions(path: path));
      }
      return Response<T>(requestOptions: RequestOptions(path: path), data: body as T);
    }

    throw DioException(requestOptions: RequestOptions(path: path));
  }
}

Map<String, dynamic> _editorialJson(List<Map<String, dynamic>> sections) => {
      'generatedAt': '2026-03-30T12:00:00Z',
      'locale': 'es-MX',
      'sections': sections,
    };

Map<String, dynamic> _sectionJson(String id, String title, String itemId, String itemTitle) => {
      'id': id,
      'title': title,
      'badge': '',
      'format': 'top10',
      'items': [
        {'id': itemId, 'title': itemTitle, 'poster': 'poster.jpg'},
      ],
    };

/// Respuesta del endpoint exclusivo del servidor anime.
const Map<String, dynamic> _personalizedTop10Json = {
  'data': {
    'section': {
      'id': 'top10Airing',
      'title': 'Top 10 Animes del Día',
      'badge': '',
      'format': 'top10',
      'items': [
        {'id': 'ANIME1', 'title': 'Anime del día', 'poster': 'anime.jpg'},
      ],
    },
  },
};

void main() {
  late _FakeApiClient client;
  late AurisRepositoryImpl repo;

  setUp(() {
    client = _FakeApiClient();
    repo = AurisRepositoryImpl(client);
  });

  group('getEditorial: el TOP10 personalizado es exclusivo del servidor anime', () {
    test('Películas NO consulta el endpoint de TOP10 de animes', () async {
      client.editorialByBaseUrl[ApiEndpoints.moviesSeriesBaseUrl] = _editorialJson([
        _sectionJson('top10Movies', 'Top 10 Películas', 'M1', 'Película 1'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(category: 'películas', userId: 'u1');

      expect(client.requestedPersonalizedTop10, isFalse,
          reason: 'el TOP10 de animes no debe consultarse para Películas');
      expect(res.sections, hasLength(1));
      expect(res.sections.first.title, 'Top 10 Películas');
      expect(res.sections.first.items.single.title, 'Película 1',
          reason: 'el contenido de la sección no debe ser pisado por animes');
    });

    test('Series NO consulta el endpoint de TOP10 de animes', () async {
      client.editorialByBaseUrl[ApiEndpoints.moviesSeriesBaseUrl] = _editorialJson([
        _sectionJson('top10Series', 'Top 10 Series', 'S1', 'Serie 1'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(category: 'series', userId: 'u1');

      expect(client.requestedPersonalizedTop10, isFalse);
      expect(res.sections.first.title, 'Top 10 Series');
      expect(res.sections.first.items.single.title, 'Serie 1');
    });

    test('KDrama NO consulta el endpoint de TOP10 de animes', () async {
      client.editorialByBaseUrl[ApiEndpoints.kdramasBaseUrl] = _editorialJson([
        _sectionJson('top10Kdrama', 'Top 10 KDramas', 'K1', 'Dorama 1'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(category: 'kdrama', userId: 'u1');

      expect(client.requestedPersonalizedTop10, isFalse);
      expect(res.sections.first.title, 'Top 10 KDramas');
      expect(res.sections.first.items.single.title, 'Dorama 1');
    });

    test('Animes SÍ consulta el endpoint y su sección Top 10 se actualiza', () async {
      client.editorialByBaseUrl[ApiEndpoints.animeBaseUrl] = _editorialJson([
        _sectionJson('top10Airing', 'Top 10 Animes del Dia', 'A0', 'Anime base'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(category: 'animes', userId: 'u1');

      expect(client.requestedPersonalizedTop10, isTrue,
          reason: 'Animes es la categoría dueña del endpoint');
      expect(res.sections, hasLength(1));
      expect(res.sections.first.title, 'Top 10 Animes del Día');
      expect(res.sections.first.items.single.id, 'ANIME1');
    });

    test('sin categoría (merge) solo sustituye la sección de origen anime', () async {
      // El editorial de Películas llega PRIMERO en el merge y también trae un
      // Top 10: no debe ser pisado por el TOP10 de animes.
      client.editorialByBaseUrl[ApiEndpoints.animeBaseUrl] = _editorialJson([
        _sectionJson('top10Airing', 'Top 10 Animes del Dia', 'A0', 'Anime base'),
      ]);
      client.editorialByBaseUrl[ApiEndpoints.moviesSeriesBaseUrl] = _editorialJson([
        _sectionJson('top10Movies', 'Top 10 Películas', 'M1', 'Película 1'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(userId: 'u1');

      expect(client.requestedPersonalizedTop10, isTrue);

      final anime = res.sections.firstWhere((s) => s.id == 'top10Airing');
      expect(anime.items.single.id, 'ANIME1', reason: 'la sección anime sí se actualiza');

      final movies = res.sections.firstWhere((s) => s.id == 'top10Movies');
      expect(movies.items.single.id, 'M1',
          reason: 'la sección de Películas no debe tocarse');
    });

    test('sin categoría: si el editorial anime no trae Top 10, no se pisa el de Películas', () async {
      client.editorialByBaseUrl[ApiEndpoints.animeBaseUrl] = _editorialJson([
        _sectionJson('explore', 'Explora animes', 'A0', 'Anime base'),
      ]);
      client.editorialByBaseUrl[ApiEndpoints.moviesSeriesBaseUrl] = _editorialJson([
        _sectionJson('top10Movies', 'Top 10 Películas', 'M1', 'Película 1'),
      ]);
      client.personalizedTop10 = _personalizedTop10Json;

      final res = await repo.getEditorial(userId: 'u1');

      final movies = res.sections.firstWhere((s) => s.id == 'top10Movies');
      expect(movies.items.single.id, 'M1',
          reason: 'sin sección anime homóloga, el Top 10 de Películas se conserva');
    });
  });
}
