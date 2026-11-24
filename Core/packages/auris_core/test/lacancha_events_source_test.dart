import 'dart:typed_data';

import 'package:auris_core/data/models/content_sports.dart';
import 'package:auris_core/data/sources/lacancha_events_source.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

/// Adaptador Dio que devuelve siempre el mismo cuerpo, para probar el estado
/// del catálogo (ok / vacío / HTML cambiado) sin red.
class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this.body);

  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      ResponseBody.fromString(
        body,
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.textPlainContentType],
        },
      );

  @override
  void close({bool force = false}) {}
}


/// Fragmento que replica la estructura real del HTML del home de eventos en
/// vivo de lacancha.tv (`/es/en-vivo`), tal como se observó en la extracción:
/// tarjetas `hub-card` que enlazan a `/es/ver/<id>` con metadata renderizada.
const String _sampleHtml = '''
<div class="events-grid">
<a class="hub-card" href="/es/ver/31300"><div class="hub-card-media" style="background-image:url(&quot;https://static.ppvservices.st/assets/thumb/46d2ce9890062a6a8db4cc892f071d5c-thumbnail.jpg&quot;), linear-gradient(135deg, #003e7e, #000d33)"><span class="hub-card-grad"></span><div class="hub-card-top"><span class="hub-live"><span class="dot"></span>EN VIVO</span></div></div><div class="hub-card-body"><span class="hub-meta"><span class="hub-sport"><svg viewBox="0 0 256 256"></svg>Fútbol</span><span class="hub-league">Liga MX</span></span><span class="hub-name">América vs. Tijuana</span><span class="hub-servers">5 servidores</span></div></a>
<a class="hub-card" href="/es/ver/31284"><div class="hub-card-media" style="background-image:url(&quot;https://static.ppvservices.st/assets/thumb/2c0db52c807e3e12fa4ea02c95180f43-thumbnail.jpg&quot;), linear-gradient(135deg, #552583, #12173f)"><div class="hub-card-top"><span class="hub-live"><span class="dot"></span>EN VIVO</span></div></div><div class="hub-card-body"><span class="hub-meta"><span class="hub-sport"><svg viewBox="0 0 256 256"></svg>Basket</span><span class="hub-league">NBA</span></span><span class="hub-name">Los Angeles Lakers vs. LA Clippers</span><span class="hub-servers">1 servidor</span></div></a>
</div>
''';

/// Home real (`/es`) tal como se observó en el móvil: secciones
/// `hub-sub-title` ("En vivo ahora", "Próximos", "Canales 24/7"), canales 24/7
/// que enlazan igual que los eventos y el payload RSC de Next.js repitiendo
/// los mismos textos.
const String _sectionedHtml = '''
<script>self.__next_f.push([1,"<h3 class=\\"hub-sub-title\\">Próximos</h3>"])</script>
<h2>Todo</h2>
<h3 class="hub-sub-title" style="margin:0">En vivo ahora<span class="hub-sub-count">1</span></h3>
<div class="hub-grid lv3"><a class="hub-card" href="/es/ver/32391"><div class="hub-card-media" style="background-image:url(&quot;https://static.ppvservices.st/a.jpg&quot;), linear-gradient(135deg, #1f6feb, #0b0d11)"><span class="hub-card-grad"></span><div class="hub-card-top"><span class="hub-live"><span class="dot"></span>EN VIVO</span></div></div><div class="hub-card-body"><span class="hub-meta"><span class="hub-sport">Fútbol</span><span class="hub-league">Eredivisie</span></span><span class="hub-name">FC Twente vs. Willem II</span><span class="hub-servers">2 servidores</span></div></a></div>
<h3 class="hub-sub-title" style="margin:0">Próximos<span class="hub-sub-count">2</span></h3>
<div class="hub-grid lv3"><a class="hub-card" href="/es/ver/32259"><div class="hub-card-media" style="background-image:url(&quot;https://static.ppvservices.st/b.jpg&quot;), linear-gradient(135deg, #552583, #12173f)"><span class="hub-card-grad"></span><div class="hub-card-top"><span class="hub-when">En 2 h</span></div></div><div class="hub-card-body"><span class="hub-meta"><span class="hub-sport">Fútbol</span><span class="hub-league">Premier League</span></span><span class="hub-name">Arsenal vs. Chelsea</span><span class="hub-servers">1 servidor</span></div></a></div>
<h3 class="hub-sub-title" style="margin:0">Canales 24/7<span class="hub-sub-count">2</span></h3>
<div class="hub-strip"><a class="hub-card" href="/es/ver/16623"><div class="hub-card-media" style="background-image:url(&quot;https://static.ppvservices.st/c.jpg&quot;), linear-gradient(135deg, #111111, #000000)"></div><div class="hub-card-body"><span class="hub-meta"><span class="hub-league">24/7 channel</span></span><span class="hub-name">24/7 The Simpsons</span><span class="hub-servers">1 servidor</span></div></a><a class="hub-card" href="/es/canal/espn-directo"><div class="hub-card-body"><span class="hub-league">24/7</span><span class="hub-name">ESPN</span></div></a></div>
''';

void main() {
  group('LacanchaEventsSource.parseLiveEventsHtml', () {
    test('extrae los eventos del HTML con su metadata', () {
      final events = LacanchaEventsSource.parseLiveEventsHtml(_sampleHtml);

      expect(events, hasLength(2));

      // Evento 1: América vs. Tijuana (Liga MX, 5 servidores)
      final e1 = events[0];
      expect(e1.id, '31300');
      expect(e1.title, 'América vs. Tijuana');
      expect(e1.league, 'Liga MX');
      expect(e1.sportLabel, 'Fútbol');
      expect(e1.sport, 'futbol');
      expect(e1.isLive, isTrue);
      expect(e1.status, 'EN VIVO');
      expect(e1.channels, hasLength(5));
      expect(e1.posterUrl, contains('46d2ce9890062a6a8db4cc892f071d5c'));
      expect(e1.colors, ['#003e7e', '#000d33']);
      expect(e1.teams, ['América', 'Tijuana']);

      // Evento 2: Lakers vs. Clippers (NBA, 1 servidor)
      final e2 = events[1];
      expect(e2.id, '31284');
      expect(e2.title, 'Los Angeles Lakers vs. LA Clippers');
      expect(e2.league, 'NBA');
      expect(e2.sport, 'basket');
      expect(e2.channels, hasLength(1));
      expect(e2.teams, ['Los Angeles Lakers', 'LA Clippers']);
    });

    test('devuelve lista vacía con HTML sin tarjetas', () {
      expect(LacanchaEventsSource.parseLiveEventsHtml('<html></html>'), isEmpty);
    });

    test('secciones: toma En vivo y Próximos y descarta canales 24/7', () {
      final events = LacanchaEventsSource.parseLiveEventsHtml(_sectionedHtml);

      // El script del inicio repite "Próximos" escapado: no debe mover secciones.
      expect(events.map((e) => e.id), ['32391', '32259']);

      expect(events[0].title, 'FC Twente vs. Willem II');
      expect(events[0].isLive, isTrue);
      expect(events[0].status, 'EN VIVO');
      expect(events[0].channels, hasLength(2));

      expect(events[1].title, 'Arsenal vs. Chelsea');
      expect(events[1].league, 'Premier League');
      expect(events[1].isLive, isFalse);
      expect(events[1].status, 'PRÓXIMO');

      // Los canales 24/7 (incluido el que usa /es/ver/<id>) quedan fuera.
      expect(events.map((e) => e.title), isNot(contains('24/7 The Simpsons')));
      expect(events.map((e) => e.title), isNot(contains('ESPN')));
    });

    test('ContentSports.fromJson parsea el shape de lacancha', () {
      // Shape observado en /es/ver/<id> (options -> channels).
      final json = {
        'id': '31284',
        'name': 'Los Angeles Lakers vs. LA Clippers',
        'ppvCategory': 'Basketball',
        'league': 'NBA',
        'posterUrl': 'https://static.ppvservices.st/assets/thumb/x.jpg',
        'colors': ['#552583', '#12173f'],
        'startsAtMs': 1793241000000,
        'endsAtMs': 1793251800000,
        'isLive': true,
        'alwaysLive': false,
        'viewers': 729,
        'source': 'ppv',
      };
      final e = ContentSports.fromJson(json);
      expect(e.id, '31284');
      expect(e.title, 'Los Angeles Lakers vs. LA Clippers');
      expect(e.sportLabel, 'Basketball');
      expect(e.league, 'NBA');
      expect(e.viewers, 729);
      expect(e.isLive, isTrue);
      expect(e.startsAtMs, 1793241000000);
    });

    test('parseEventDetailHtml extrae streams[] reales e ignora more[]', () {
      // Payload RSC de la página de detalle, replicando la estructura real:
      // el objeto del partido (`{"match":…}`) con sus `streams[]`, más eventos
      // relacionados en `more[]` (con `options[]`) que NO deben contar como
      // canales de este evento.
      final decoded =
          '5:["\$","div",null,{"className":"doble-root ver-root","children":['
          '["\$","\$L1c",null,{}],'
          '["\$","\$L1d",null,{"match":{"id":"hub-31300","home_team":"América",'
          '"away_team":"Tijuana","kickoff_at":"2026-10-29T02:00:00.000Z",'
          '"status":"live"},'
          '"streams":[{"id":"hub:31300","embed_name":"Liga MX",'
          '"embed_url":"https://taifood-blog.asia/embed/liga-mx/2026-10-28/ame-tij",'
          '"channel":{"name":"Liga MX","slug":"hub-31300"},"direct":true}],'
          '"locale":"es","title":"América vs. Tijuana","league":"Liga MX",'
          '"more":[{"id":"31284","name":"Otro","options":[{"embed_name":"X",'
          '"embed_url":"https://taifood-blog.asia/embed/nba/2026-10-28/otro"}]}]'
          '}]]}]';
      final escaped = decoded
          .replaceAll(r'\', r'\\')
          .replaceAll('"', r'\"');
      final html = '<script>self.__next_f.push([1,"$escaped"])</script>';

      final e = LacanchaEventsSource.parseEventDetailHtml(html, '31300');
      expect(e, isNotNull);
      expect(e!.title, 'América vs. Tijuana');
      expect(e.league, 'Liga MX');
      expect(e.isLive, isTrue);
      expect(e.teams, ['América', 'Tijuana']);
      // Solo el stream del evento principal (no el de more[]).
      expect(e.channels, hasLength(1));
      expect(e.channels.first['name'], 'Liga MX');
      expect(e.channels.first['url'],
          'https://taifood-blog.asia/embed/liga-mx/2026-10-28/ame-tij');
      expect(e.channels.first['referer'], 'https://taifood-blog.asia');
    });

    test('parseEventDetailHtml devuelve null sin el objeto del partido', () {
      expect(
        LacanchaEventsSource.parseEventDetailHtml('<html></html>', '1'),
        isNull,
      );
    });
  });

  group('LacanchaEventsSource.fetchLiveCatalog', () {
    LacanchaEventsSource sourceWith(String body) {
      final dio = Dio();
      dio.httpClientAdapter = _StubAdapter(body);
      return LacanchaEventsSource(dio);
    }

    test('HTML con tarjetas -> status ok', () async {
      final catalog = await sourceWith(_sampleHtml).fetchLiveCatalog();
      expect(catalog.status, LacanchaCatalogStatus.ok);
      expect(catalog.events, hasLength(2));
      expect(catalog.notice, isNull);
      expect(catalog.isProblem, isFalse);
    });

    test('HTML sin hub-card -> htmlChanged (aviso visible)', () async {
      final catalog = await sourceWith('<html><body>otra cosa</body></html>')
          .fetchLiveCatalog();
      expect(catalog.status, LacanchaCatalogStatus.htmlChanged);
      expect(catalog.events, isEmpty);
      expect(catalog.isProblem, isTrue);
      expect(catalog.notice, contains('cambió de formato'));
    });

    test('hub-empty -> empty (aviso informativo, sin reintento)', () async {
      const html = '<div class="hub-events"><p class="hub-empty">No hay '
          'eventos en vivo en este momento — pon un canal 24/7 abajo.</p>'
          '<div class="hub-strip"><a class="hub-card" '
          'href="/es/canal/espn-directo"><span class="hub-name">ESPN</span>'
          '</a></div></div>';

      final catalog = await sourceWith(html).fetchLiveCatalog();
      expect(catalog.status, LacanchaCatalogStatus.empty);
      expect(catalog.events, isEmpty);
      expect(catalog.isProblem, isFalse);
      expect(catalog.notice, contains('No hay eventos'));
    });

    test('página vacía -> network', () async {
      final catalog = await sourceWith('').fetchLiveCatalog();
      expect(catalog.status, LacanchaCatalogStatus.network);
      expect(catalog.isProblem, isTrue);
    });

    test('catálogo vacío declara su estado en el aviso', () {
      const catalog = LacanchaLiveCatalog.empty();
      expect(catalog.isProblem, isFalse);
      expect(catalog.notice, contains('No hay eventos'));
    });
  });
}
