import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:auris_core/auris_core.dart';

import 'auris_exo_player.dart' as mobile_exo;

/// Superficie de vídeo del motor nativo (Media3 / ExoPlayer).
///
/// Misma forma de uso que `FittedMobileVideoSurface` (mpv): el widget se
/// ajusta al aspect ratio real del vídeo y deja el resto transparente, así el
/// player grande, el mini player y PiP comparten el mismo layout.
class ExoVideoSurface extends StatefulWidget {
  const ExoVideoSurface({super.key, required this.player});

  final mobile_exo.AurisExoPlayer player;

  @override
  State<ExoVideoSurface> createState() => _ExoVideoSurfaceState();
}

class _ExoVideoSurfaceState extends State<ExoVideoSurface> {
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // Hybrid Composition (HCPP) dibuja un borde fantasma de 1 px en los
        // cantos de la PlatformView: solo en ese caso se hincha 2 px y se
        // recorta con `ClipRect`. Hinchar sin recortar hacía que la superficie
        // sobresaliera fuera del Stack de controles y el degradado del tap
        // dejara 1 px sin oscurecer arriba y abajo; recortada, el artefacto
        // cae fuera del clip y la caja sigue midiendo exactamente el vídeo.
        final bool hybrid = VideoSurfaceConfig.useHybridAndroidView;
        final double bleed = hybrid ? 2.0 : 0.0;
        final double width = constraints.maxWidth + bleed;
        // La caja del player cae normalmente en coordenadas fraccionarias
        // (`AspectRatio` sobre un ancho de pantalla fraccionario): el borde
        // superior queda en un píxel entero, pero el inferior parte una fila
        // de píxeles por la mitad. Esa fila se compone mezclando vídeo y
        // degradado, y el oscurecido de los controles no la cubre entera: era
        // la fuga de 1 px que quedaba abajo. Ajustando la superficie al píxel
        // entero y pegándola arriba, la fracción sobrante queda sobre el fondo
        // negro del letterbox y deja de verse.
        final double rawHeight = constraints.maxHeight + bleed;
        final double height = rawHeight.isFinite && rawHeight > 1
            ? rawHeight.floorToDouble()
            : rawHeight;
        return ClipRect(
          child: OverflowBox(
            minWidth: width,
            maxWidth: width,
            minHeight: height,
            maxHeight: height,
            // Con HCPP el sangrado extra debe repartirse a los dos lados para
            // tapar el borde fantasma; sin él se pega arriba para matar la
            // fila fraccionaria del degradado inferior.
            alignment: hybrid ? Alignment.center : Alignment.topCenter,
            child: _buildPlatformView(),
          ),
        );
      },
    );
  }

  Widget _buildPlatformView() {
    return PlatformViewLink(
      viewType: 'auris/exo-video-surface',
      surfaceFactory: (BuildContext context, PlatformViewController controller) {
        return AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers:
              const <Factory<OneSequenceGestureRecognizer>>{},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        );
      },
      onCreatePlatformView: (PlatformViewCreationParams params) {
        // El motor Kotlin resuelve la `Surface` por referencia; la vista puede
        // nacer antes o después que él (registro con superficies pendientes).
        final AndroidViewController controller =
            VideoSurfaceConfig.useHybridAndroidView
                ? PlatformViewsService.initHybridAndroidView(
                    id: params.id,
                    viewType: params.viewType,
                    layoutDirection: TextDirection.ltr,
                    creationParams: <String, Object?>{'playerId': widget.player.id},
                    creationParamsCodec: const StandardMessageCodec(),
                    onFocus: () => params.onFocusChanged(true),
                  )
                : PlatformViewsService.initSurfaceAndroidView(
                    id: params.id,
                    viewType: params.viewType,
                    layoutDirection: TextDirection.ltr,
                    creationParams: <String, Object?>{'playerId': widget.player.id},
                    creationParamsCodec: const StandardMessageCodec(),
                    onFocus: () => params.onFocusChanged(true),
                  );
        controller
          ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
          ..create();
        return controller;
      },
    );
  }
}

/// Superficie ajustada al aspect ratio del vídeo, alimentada por los streams
/// de tamaño del motor nativo.
class FittedExoVideoSurface extends StatefulWidget {
  const FittedExoVideoSurface({
    super.key,
    required this.player,
    this.fit = BoxFit.contain,
  });

  final mobile_exo.AurisExoPlayer player;
  final BoxFit fit;

  @override
  State<FittedExoVideoSurface> createState() => _FittedExoVideoSurfaceState();
}

class _FittedExoVideoSurfaceState extends State<FittedExoVideoSurface> {
  late int _width = widget.player.state.width;
  late int _height = widget.player.state.height;
  StreamSubscription<int>? _widthSub;
  StreamSubscription<int>? _heightSub;

  @override
  void initState() {
    super.initState();
    _widthSub = widget.player.streams.width.stream.listen((int value) {
      if (mounted && value != _width) setState(() => _width = value);
    });
    _heightSub = widget.player.streams.height.stream.listen((int value) {
      if (mounted && value != _height) setState(() => _height = value);
    });
  }

  @override
  void dispose() {
    _widthSub?.cancel();
    _heightSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final double aspect = (_width > 0 && _height > 0) ? _width / _height : 16 / 9;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double cw = constraints.maxWidth;
        final double ch = constraints.maxHeight;
        final Widget surface = ExoVideoSurface(player: widget.player);
        if (!cw.isFinite || !ch.isFinite || cw <= 0 || ch <= 0) return surface;

        double sw;
        double sh;
        if (widget.fit == BoxFit.fill) {
          sw = cw;
          sh = ch;
        } else if (widget.fit == BoxFit.cover) {
          if (cw / ch > aspect) {
            sw = cw;
            sh = cw / aspect;
          } else {
            sh = ch;
            sw = ch * aspect;
          }
        } else {
          if (cw / ch > aspect) {
            sh = ch;
            sw = ch * aspect;
          } else {
            sw = cw;
            sh = cw / aspect;
          }
        }

        return OverflowBox(
          alignment: Alignment.center,
          minWidth: sw,
          maxWidth: sw,
          minHeight: sh,
          maxHeight: sh,
          child: surface,
        );
      },
    );
  }
}
