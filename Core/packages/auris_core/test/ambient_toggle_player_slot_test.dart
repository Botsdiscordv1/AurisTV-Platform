import 'dart:convert';
import 'dart:typed_data';

import 'package:auris_core/presentation/watch/adaptive_watch_layout.dart';
import 'package:auris_core/presentation/watch/ambient_video_provider.dart';
import 'package:auris_core/presentation/watch/widgets/ambient_glow.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reproductor de mentira: aquí solo importa su `State`. Si el modo ambiente
/// lo desmonta y lo vuelve a montar, se recrea el motor (ExoPlayer + platform
/// view) y la reproducción se corta al tocar el interruptor.
class _ProbePlayer extends StatefulWidget {
  const _ProbePlayer();

  @override
  State<_ProbePlayer> createState() => _ProbePlayerState();
}

class _ProbePlayerState extends State<_ProbePlayer> {
  @override
  Widget build(BuildContext context) {
    return const ColoredBox(
      color: Colors.black,
      child: Center(child: Text('probe')),
    );
  }
}

Widget _layout({required String? art, bool isFullscreen = false}) {
  return ProviderScope(
    child: MaterialApp(
      home: Scaffold(
        body: AdaptiveWatchLayout(
          ambientArtUrl: art,
          isFullscreen: isFullscreen,
          playerWidget: const _ProbePlayer(),
          metadataWidget: const SizedBox(),
          actionBarWidget: const SizedBox(),
          synopsisWidget: const SizedBox(),
          nextEpisodeWidget: const SizedBox(),
          previousEpisodeWidget: const SizedBox(),
        ),
      ),
    ),
  );
}

/// PNG de 1×1 transparente: alimenta el halo sin red, para que la prueba no
/// dependa de `CachedNetworkImage`.
final Uint8List _png1px = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  testWidgets(
    'alternar el modo ambiente no remonta el reproductor en la rama compacta',
    (tester) async {
      // Móvil en retrato (< 768 px): la rama que usa `_buildCompactPlayerStage`.
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_layout(art: null));
      await tester.pump();

      final State<_ProbePlayer> mounted =
          tester.state<_ProbePlayerState>(find.byType(_ProbePlayer));
      expect(find.byType(AmbientGlow), findsNothing);

      // Encender el ajuste: el halo entra en su slot. Se usa el frame del
      // vídeo para no disparar la descarga del arte en la prueba.
      await _useVideoFrame(tester);

      await tester.pumpWidget(_layout(art: 'https://example.com/art.jpg'));
      await tester.pumpAndSettle();

      expect(find.byType(AmbientGlow), findsOneWidget);
      expect(
        tester.state<_ProbePlayerState>(find.byType(_ProbePlayer)),
        same(mounted),
      );

      // Apagar el ajuste: el hueco queda vacío, pero el reproductor sigue
      // montado en el mismo slot (antes devolvía un `AspectRatio` suelto y el
      // `State` se recreaba, cortando el stream).
      await tester.pumpWidget(_layout(art: null));
      await tester.pumpAndSettle();

      expect(find.byType(AmbientGlow), findsNothing);
      expect(
        tester.state<_ProbePlayerState>(find.byType(_ProbePlayer)),
        same(mounted),
      );
    },
  );

  testWidgets(
    'alternar el modo ambiente no remonta el reproductor en escritorio',
    (tester) async {
      // Escritorio (≥ 1024 px): la raíz usa el halo de página.
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_layout(art: null));
      await tester.pump();

      final State<_ProbePlayer> mounted =
          tester.state<_ProbePlayerState>(find.byType(_ProbePlayer));
      expect(find.byType(AmbientGlow), findsNothing);

      await _useVideoFrame(tester);

      await tester.pumpWidget(_layout(art: 'https://example.com/art.jpg'));
      await tester.pumpAndSettle();

      expect(find.byType(AmbientGlow), findsOneWidget);
      expect(
        tester.state<_ProbePlayerState>(find.byType(_ProbePlayer)),
        same(mounted),
      );

      // La raíz deja de ser `body` y pasa a ser el `Stack` de ambiente: si el
      // wrapper no está siempre montado, el reproductor se desmonta aquí.
      await tester.pumpWidget(_layout(art: null));
      await tester.pumpAndSettle();

      expect(find.byType(AmbientGlow), findsNothing);
      expect(
        tester.state<_ProbePlayerState>(find.byType(_ProbePlayer)),
        same(mounted),
      );
    },
  );

  testWidgets(
    'entrar en pantalla completa no remonta el reproductor en escritorio',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // Arranque en escritorio normal: fija la rama de escritorio.
      await tester.pumpWidget(_layout(art: null));
      await tester.pump();
      await _useVideoFrame(tester);

      await tester.pumpWidget(_layout(art: 'https://example.com/art.jpg'));
      await tester.pumpAndSettle();

      final State<_ProbePlayer> mounted =
          tester.state<_ProbePlayerState>(find.byType(_ProbePlayer));
      expect(find.byType(AmbientGlow), findsOneWidget);

      // En fullscreen deja de pintarse el halo de página, pero el wrapper
      // sigue montado: antes la raíz volvía a ser `body` y el reproductor se
      // desmontaba al entrar (y al salir).
      await tester.pumpWidget(
        _layout(art: 'https://example.com/art.jpg', isFullscreen: true),
      );
      await tester.pumpAndSettle();

      // En fullscreen el halo de página deja de pintarse, pero la capa
      // interior queda montada con opacidad 0 (su slot no se toca): antes la
      // raíz volvía a ser `body` y el reproductor se desmontaba al entrar.
      final AnimatedOpacity haloFade = tester.widget<AnimatedOpacity>(
        find.ancestor(
          of: find.byType(AmbientGlow),
          matching: find.byType(AnimatedOpacity),
        ),
      );
      expect(haloFade.opacity, 0);
      expect(
        tester.state<_ProbePlayerState>(find.byType(_ProbePlayer)),
        same(mounted),
      );
      expect(
        tester.getSize(find.byType(_ProbePlayer)).height,
        closeTo(800, 1.0),
      );
    },
  );
}

/// Alimenta el halo con un frame del vídeo para no disparar la descarga del
/// arte (`CachedNetworkImage`) dentro de la prueba.
Future<void> _useVideoFrame(WidgetTester tester) async {
  final BuildContext layoutContext =
      tester.element(find.byType(AdaptiveWatchLayout));
  ProviderScope.containerOf(layoutContext, listen: false)
      .read(ambientVideoProvider.notifier)
      .state = AmbientFrame(bytes: _png1px, sequence: 1);
}
