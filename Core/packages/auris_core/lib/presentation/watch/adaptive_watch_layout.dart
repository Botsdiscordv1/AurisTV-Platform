import 'package:flutter/material.dart';
import 'widgets/ambient_glow.dart';
import '../../core/config/brand_colors.dart';

/// Layout Adaptativo Responsivo para la WatchScreen (Estilo Web Desktop y Móvil).
///
/// Evalúa el tamaño disponible de pantalla y dispone los componentes en:
/// - **Móvil Retrato (< 768px):** Columna única vertical (Player 16:9 arriba, Metadatos abajo).
/// - **Tablet / Móvil Horizontal (768px - 1024px):** Layout dividido en dos columnas.
/// - **Web / Desktop (> 1024px):** TopBar superior con Breadcrumbs, Columna principal izquierda
///   (Player + Metadatos) y Cola Lateral derecha, con soporte fluido para Modo Teatro.
class AdaptiveWatchLayout extends StatefulWidget {
  const AdaptiveWatchLayout({
    super.key,
    required this.playerWidget,
    required this.metadataWidget,
    required this.actionBarWidget,
    required this.synopsisWidget,
    required this.nextEpisodeWidget,
    required this.previousEpisodeWidget,
    this.topBarWidget,
    this.playlistSidebarWidget,
    this.rightColumnWidget,
    this.mobileEpisodesWidget,
    this.ambientArtUrl,
    this.isTheaterMode = false,
    this.isFullscreen = false,
  });

  final Widget playerWidget;
  final Widget metadataWidget;
  final Widget actionBarWidget;
  final Widget synopsisWidget;
  final Widget nextEpisodeWidget;
  final Widget previousEpisodeWidget;
  final Widget? topBarWidget;
  final Widget? playlistSidebarWidget;
  final Widget? rightColumnWidget;
  final Widget? mobileEpisodesWidget;
  final bool isTheaterMode;

  /// Pantalla completa: el mismo reproductor que ya está montado se expande a
  /// todo el viewport y se oculta el resto del layout. No se reubica en otro
  /// árbol para no recrear el player (recrearlo reinserta el `<video>` en el DOM
  /// y el navegador lo pausa).
  final bool isFullscreen;

  /// Arte del contenido que alimenta el halo ambiental del watch.
  final String? ambientArtUrl;

  @override
  State<AdaptiveWatchLayout> createState() => _AdaptiveWatchLayoutState();
}

class _AdaptiveWatchLayoutState extends State<AdaptiveWatchLayout> {
  /// Controlador del scroll de escritorio: la capa de ambiente se desplaza con
  /// el contenido leyendo su offset.
  final ScrollController _scrollController = ScrollController();

  /// Offset actual del scroll, para mover el ambiente junto con el contenido.
  final ValueNotifier<double> _scrollOffset = ValueNotifier<double>(0);

  /// Rama de layout de la última construcción SIN fullscreen. Al expandir se
  /// fija esa rama: forzar landscape cambia el ancho y, si cruzara el umbral
  /// de tablet/desktop, el reproductor cambiaría de rama y su `State` (motor
  /// incluido) se recrearía — volvería la recarga y el segundo player.
  bool _lastDesktopLayout = false;
  bool _lastTabletLayout = false;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_handleScroll);
  }

  void _handleScroll() {
    if (!_scrollController.hasClients) return;
    final double value = _scrollController.offset;
    // Umbral para no notificar en cada subpíxel.
    if ((value - _scrollOffset.value).abs() < 0.5) return;
    _scrollOffset.value = value;
  }

  @override
  void dispose() {
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    _scrollOffset.dispose();
    super.dispose();
  }

  /// Escenario del reproductor en tablet/móvil: el vídeo ocupa todo el ancho,
  /// así que el halo ambiental se derrama por debajo en vez de a los lados (no
  /// hay sitio). Es la misma capa `AmbientGlow` + fundido que el escritorio,
  /// para que el modo ambiente sea un único efecto en todas las plataformas.
  Widget _buildCompactPlayerStage(double width, {double viewportHeight = 0}) {
    final String? art = widget.ambientArtUrl;
    final bool full = widget.isFullscreen;
    // En pantalla completa el escenario ocupa el viewport entero; el
    // reproductor sigue siendo el MISMO widget en el MISMO slot (solo cambia
    // la proporción), así su `State`, su motor y su platform view no se
    // recrean y el cambio es instantáneo.
    final double stageHeight =
        full && viewportHeight > 0 ? viewportHeight : width * 9 / 16;
    final Widget player = AspectRatio(
      aspectRatio: stageHeight > 0 ? width / stageHeight : 16 / 9,
      child: widget.playerWidget,
    );

    // Un SOLO tipo de contenedor para los dos modos del ajuste: el halo va
    // siempre en la lista, aunque su slot esté vacío. Si al apagar el modo
    // ambiente se devolviera el `AspectRatio` suelto, el reproductor cambiaría
    // de tipo en el árbol, su `State` (motor + platform view) se recrearía y
    // `dispose()` pararía el stream: el vídeo se cortaría al tocar el
    // interruptor. Mismo truco que la rama de escritorio.
    final double playerHeight = stageHeight;
    final double spill = AmbientGlow.bleed;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          left: -AmbientGlow.bleed,
          right: -AmbientGlow.bleed,
          top: 0,
          height: playerHeight + spill,
          // El slot del halo se conserva vacío en fullscreen y sin arte para
          // no mover al reproductor de índice dentro del `Stack`.
          child: (art == null || full)
              ? const SizedBox.shrink()
              : IgnorePointer(
            // Mismo tratamiento que la capa de escritorio: el color se disuelve
            // con una máscara de alfa en vez de quedar tapado por una capa
            // opaca, y `RepaintBoundary` compone antes de enmascarar.
            child: ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (Rect bounds) {
                final double h = bounds.height;
                final double fadeStart =
                    h <= spill ? 0.0 : (h - spill) / h;
                return LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: const [
                    Color(0xFFFFFFFF),
                    Color(0xFFFFFFFF),
                    Color(0x00FFFFFF),
                  ],
                  stops: [0.0, fadeStart, 1.0],
                ).createShader(bounds);
              },
              child: RepaintBoundary(
                child: ClipRect(
                  child: AmbientGlow(imageUrl: art),
                ),
              ),
            ),
          ),
        ),
        player,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final Widget? activeRightWidget =
        widget.rightColumnWidget ?? widget.playlistSidebarWidget;

    return LayoutBuilder(
      builder: (context, constraints) {
        final double width = constraints.maxWidth;
        final double height = constraints.maxHeight;
        final bool isDesktopWeb =
            widget.isFullscreen ? _lastDesktopLayout : width >= 1024;
        final bool isTabletWidth = widget.isFullscreen
            ? _lastTabletLayout
            : (width >= 768 && width < 1024);
        if (!widget.isFullscreen) {
          _lastDesktopLayout = width >= 1024;
          _lastTabletLayout = width >= 768 && width < 1024;
        }
        final bool isMobile = !isDesktopWeb && !isTabletWidth;

        // En escritorio (normal, sin teatro ni pantalla completa) el ambiente se
        // pinta a nivel de página, detrás del topbar: así su color tiñe la barra
        // superior y llega hasta unos px por debajo del reproductor, en vez de
        // quedar recortado por el `ScrollView`.
        final bool usePageAmbient =
            isDesktopWeb && !widget.isTheaterMode && !widget.isFullscreen;
        assert(() {
          debugPrint('[AMBIENT] layout ${width.toStringAsFixed(1)}x${height.toStringAsFixed(1)} '
              'desktop=$isDesktopWeb theater=${widget.isTheaterMode} full=${widget.isFullscreen} '
              'pageAmbient=$usePageAmbient art=${widget.ambientArtUrl ?? "NULL"}');
          return true;
        }());

        final Widget body = Column(
          children: [
            // TopBar Superior (Breadcrumbs & Acciones): Oculto en móvil (<768px), visible en Tablet y Desktop (>=768px).
            // En pantalla completa se oculta con `Offstage` (no se quita de la
            // lista) para no desplazar el índice del reproductor.
            if (widget.topBarWidget != null && !isMobile)
              Offstage(
                offstage: widget.isFullscreen,
                child: widget.topBarWidget!,
              ),

            Expanded(
              child: Builder(
                builder: (context) {
                  // Pantalla completa usa el layout de escritorio aunque la
                  // ventana sea angosta: el player debe ocupar todo el viewport.
                  if (isDesktopWeb) {
                    final double stageHeight =
                        (height * 0.78).clamp(480.0, 850.0);

                    return SingleChildScrollView(
                      controller: _scrollController,
                      child: AnimatedPadding(
                        duration: const Duration(milliseconds: 300),
                        curve: Curves.easeInOutCubic,
                        padding: EdgeInsets.symmetric(
                          horizontal: widget.isTheaterMode || widget.isFullscreen ? 0 : 24,
                          // Separación mínima bajo el topbar: la tarjeta del
                          // reproductor queda pegada a la barra.
                          vertical: widget.isTheaterMode || widget.isFullscreen ? 0 : 4,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Fila 1: Reproductor (Ancho 100% en Modo Teatro, 70% en Modo Normal)
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  flex: widget.isTheaterMode ? 10 : 7,
                                  child: LayoutBuilder(
                                    builder: (context, playerConstraints) {
                                      final double playerWidth =
                                          playerConstraints.maxWidth;
                                      // Normal: tarjeta 16:9. Teatro: escenario a
                                      // todo el ancho (controles de extremo a
                                      // extremo) con el vídeo centrado dentro a su
                                      // propio formato.
                                      final double playerHeight = widget.isFullscreen
                                          ? height
                                          : (widget.isTheaterMode
                                              ? stageHeight
                                              : playerWidth * 9 / 16);
                                      assert(() {
                                        debugPrint('[AMBIENT] player real '
                                            '${playerWidth.toStringAsFixed(1)}x${playerHeight.toStringAsFixed(1)}');
                                        return true;
                                      }());
                                      return Stack(
                                        clipBehavior: Clip.none,
                                        children: [
                                          // La sombra y el halo van SIEMPRE en la
                                          // lista (solo se atenúan): si se quitan al
                                          // entrar en teatro, el reproductor cambia de
                                          // slot en el Stack y su `State` se recrea.
                                          // Recrearlo vuelve a insertar el `<video>`
                                          // en el DOM y el navegador lo pausa.
                                          Positioned.fill(
                                            child: IgnorePointer(
                                              child: AnimatedOpacity(
                                                duration: const Duration(milliseconds: 300),
                                                opacity: widget.isTheaterMode || widget.isFullscreen ? 0 : 1,
                                                child: DecoratedBox(
                                                  decoration: BoxDecoration(
                                                    borderRadius: BorderRadius.circular(12),
                                                    boxShadow: [
                                                      BoxShadow(
                                                        color: Colors.black.withValues(alpha: 0.80),
                                                        blurRadius: 16,
                                                        offset: const Offset(0, 8),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            left: -AmbientGlow.bleed,
                                            right: -AmbientGlow.bleed,
                                            top: -AmbientGlow.bleed,
                                            bottom: -AmbientGlow.bleed,
                                            child: IgnorePointer(
                                              child: AnimatedOpacity(
                                                duration: const Duration(milliseconds: 300),
                                                opacity: widget.isTheaterMode || widget.isFullscreen ? 0 : 1,
                                                // El halo de página ya cubre este
                                                // caso: aquí se deja el slot
                                                // vacío para no duplicar capas
                                                // (el hueco se conserva para que
                                                // el reproductor no cambie de
                                                // índice en el `Stack`).
                                                child: (widget.ambientArtUrl != null &&
                                                        !usePageAmbient)
                                                    ? AmbientGlow(imageUrl: widget.ambientArtUrl!)
                                                    : const SizedBox.shrink(),
                                              ),
                                            ),
                                          ),
                                          // Un solo tipo de contenedor para los dos
                                          // modos: mismo árbol de widgets, mismo
                                          // `State` del reproductor, sin re-montaje
                                          // del platform view (cambio instantáneo).
                                          AnimatedContainer(
                                            duration: const Duration(milliseconds: 300),
                                            curve: Curves.easeInOutCubic,
                                            width: double.infinity,
                                            height: playerHeight,
                                            clipBehavior: Clip.antiAlias,
                                            decoration: BoxDecoration(
                                              color: widget.isTheaterMode || widget.isFullscreen ? Colors.black : null,
                                              borderRadius: BorderRadius.circular(widget.isTheaterMode || widget.isFullscreen ? 0 : 12),
                                              boxShadow: widget.isTheaterMode || widget.isFullscreen
                                                  ? const <BoxShadow>[]
                                                  : [
                                                      BoxShadow(
                                                        color: AurisPalette.brand.withValues(alpha: 0.10),
                                                        blurRadius: 24,
                                                        spreadRadius: 2,
                                                      ),
                                                    ],
                                            ),
                                            child: widget.playerWidget,
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                ),
                                if (!widget.isTheaterMode && !widget.isFullscreen && activeRightWidget != null) ...[
                                  const SizedBox(width: 24),
                                  Expanded(
                                    flex: 3,
                                    child: LayoutBuilder(
                                      builder: (context, colConstraints) {
                                        // Si la altura no está acotada (dentro de SingleChildScrollView),
                                        // calculamos una altura armónica igual a la del reproductor 16:9
                                        final double playerEstimatedHeight =
                                            (width - (widget.isTheaterMode ? 0 : 48) - 24) * 0.7 * (9 / 16);
                                        final double calculatedHeight =
                                            playerEstimatedHeight > 200 ? playerEstimatedHeight : 450.0;
                                        return SizedBox(
                                          height: calculatedHeight,
                                          child: activeRightWidget,
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ],
                            ),

                            // En pantalla completa esta fila se omite: va después del
                            // reproductor, así que no altera su posición en el árbol.
                            if (!widget.isFullscreen) ...[
                              const SizedBox(height: 20),

                              // Fila 2: Detalles (flex 7) y Lista de Episodios (flex 3 solo en Modo Teatro)
                              AnimatedPadding(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeInOutCubic,
                              padding: EdgeInsets.symmetric(
                                horizontal: widget.isTheaterMode ? 32 : 0,
                                vertical: widget.isTheaterMode ? 12 : 0,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    flex: 7,
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        widget.metadataWidget,
                                        widget.actionBarWidget,
                                        const Divider(color: Colors.white10, height: 24),
                                        widget.synopsisWidget,
                                        if (widget.rightColumnWidget == null) ...[
                                          const SizedBox(height: 24),
                                          widget.nextEpisodeWidget,
                                          widget.previousEpisodeWidget,
                                        ],
                                      ],
                                    ),
                                  ),
                                  if (widget.isTheaterMode && activeRightWidget != null) ...[
                                    const SizedBox(width: 32),
                                    Expanded(
                                      flex: 3,
                                      child: SizedBox(
                                        height: 600,
                                        child: activeRightWidget,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            ],
                          ],
                        ),
                      ),
                    );
                  } else if (isTabletWidth) {
                    // Layout Tablet (768px - 1024px): Reproductor ancho completo arriba, metadatos y navegación limpia estilo móvil
                    return SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _buildCompactPlayerStage(
                            width,
                            viewportHeight: height,
                          ),
                          // En fullscreen se omite el resto del layout: el
                          // reproductor sigue en el índice 0 del `Column`, así
                          // no se recrea su `State` ni el motor.
                          if (!widget.isFullscreen)
                          Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                widget.metadataWidget,
                                widget.actionBarWidget,
                                const Divider(color: Colors.white10, height: 24),
                                widget.synopsisWidget,
                                const SizedBox(height: 24),
                                if (widget.mobileEpisodesWidget == null) ...[
                                  widget.nextEpisodeWidget,
                                  widget.previousEpisodeWidget,
                                ],
                                if (widget.mobileEpisodesWidget != null)
                                  widget.mobileEpisodesWidget!,
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  } else {
                    // Layout Móvil Retrato (< 768px)
                    return SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Reproductor 16:9 arriba con el halo ambiental
                          // derramándose por debajo (en fullscreen ocupa el
                          // viewport y conserva su slot).
                          _buildCompactPlayerStage(
                            width,
                            viewportHeight: height,
                          ),
                          if (!widget.isFullscreen)
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                widget.metadataWidget,
                                widget.actionBarWidget,
                                const Divider(color: Colors.white10, height: 20),
                                widget.synopsisWidget,
                                const SizedBox(height: 16),
                                if (widget.mobileEpisodesWidget == null) ...[
                                  widget.nextEpisodeWidget,
                                  widget.previousEpisodeWidget,
                                ],
                                if (widget.mobileEpisodesWidget != null)
                                  widget.mobileEpisodesWidget!,
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  }
                },
              ),
            ),
          ],
        );

        // En escritorio el wrapper de ambiente es SIEMPRE la raíz, aunque el
        // ajuste esté apagado o estemos en teatro/pantalla completa: el hueco
        // del halo queda vacío pero su slot se conserva. Si se alternara entre
        // `body` y este `Stack`, el reproductor cambiaría de slot, su `State`
        // se recrearía y el navegador volvería a insertar el `<video>` en el
        // DOM (el vídeo se pausa) al tocar el interruptor.
        if (!isDesktopWeb) return body;
        // Arte que alimenta el halo de página: `null` cuando no toca pintar.
        final String? pageArt = usePageAmbient ? widget.ambientArtUrl : null;

        // Geometría del reproductor en escritorio (misma cuenta que
        // `playerEstimatedHeight`): padding horizontal de 24 px, vertical de 4
        // px bajo el topbar, la tarjeta ocupa 7/10 del ancho útil y el resto es
        // la columna de episodios.
        const double hPadding = 24;
        const double vPadding = 4;
        const double rowGap = 24;
        final double rowWidth = width - hPadding * 2;
        final double playerWidth = activeRightWidget != null
            ? (rowWidth - rowGap) * 0.7
            : rowWidth;
        final double playerHeight = playerWidth * 9 / 16;
        final double topBarHeight =
            (widget.topBarWidget != null && !isMobile) ? 52.0 : 0.0;
        // Unos px por debajo de la tarjeta, no los 120 px del bleed lateral.
        const double bottomSpill = 20;
        // Largo del fundido: el ambiente se disuelve a lo largo de este tramo y
        // termina justo en el corte (`bottomSpill` px bajo la tarjeta).
        const double ambientFade = 80;
        // Alto medido desde el borde superior de la página hasta `bottomSpill`
        // px por debajo del reproductor.
        final double ambientHeight =
            topBarHeight + vPadding + playerHeight + bottomSpill;
        assert(() {
          if (pageArt == null) return true;
          debugPrint('[AMBIENT] rect h=${ambientHeight.toStringAsFixed(1)} '
              '(topBar=${topBarHeight.toStringAsFixed(0)} padV=$vPadding '
              'playerH=${playerHeight.toStringAsFixed(1)} spill=$bottomSpill) '
              'left=${(-AmbientGlow.bleed).toStringAsFixed(0)} '
              'width=${(width + AmbientGlow.bleed * 2).toStringAsFixed(1)} '
              'playerBottom=${(topBarHeight + vPadding + playerHeight).toStringAsFixed(1)}');
          return true;
        }());

        // La capa del ambiente se desplaza junto con el contenido: su `top` es
        // `-offset` del scroll, así no se queda anclada al viewport cubriendo
        // metadatos cuando el reproductor ya subió.
        return ValueListenableBuilder<double>(
          valueListenable: _scrollOffset,
          // `body` va como `child` para no reconstruir el contenido (ni el
          // reproductor) en cada tick del scroll.
          child: body,
          builder: (context, offset, child) {
            final double top = -offset;
            return Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: -AmbientGlow.bleed,
                  right: -AmbientGlow.bleed,
                  top: top,
                  height: ambientHeight,
                  // El slot del halo va siempre en la lista (vacío cuando no
                  // toca pintar) para no mover al reproductor de índice.
                  child: pageArt != null
                      ? IgnorePointer(
                          // El ambiente se disuelve hacia el fondo con una máscara de
                          // alfa (`dstIn`): no hay ninguna capa de color encima, así
                          // que el color se apaga en vez de quedar tapado (eso era lo
                          // que producía la banda/hueco bajo el reproductor).
                          //
                          // `RepaintBoundary` fuerza una capa propia y la máscara se
                          // aplica a esa textura ya compuesta, no al `ImageFiltered`
                          // interno del arte: es lo que evita el fallo de CanvasKit al
                          // combinar `ShaderMask` + `ImageFiltered`.
                          child: ShaderMask(
                            blendMode: BlendMode.dstIn,
                            shaderCallback: (Rect bounds) {
                              final double h = bounds.height;
                              final double fadeStart = h <= ambientFade
                                  ? 0.0
                                  : (h - ambientFade) / h;
                              return LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: const [
                                  Color(0xFFFFFFFF),
                                  Color(0xFFFFFFFF),
                                  Color(0x00FFFFFF),
                                ],
                                stops: [0.0, fadeStart, 1.0],
                              ).createShader(bounds);
                            },
                            child: RepaintBoundary(
                              // `AmbientGlow` escala el arte 1.12× y lo desenfoca
                              // (sigma 48), así que pinta fuera de su caja: el
                              // recorte mantiene el ambiente dentro del rectángulo
                              // calculado.
                              child: ClipRect(
                                child: AmbientGlow(imageUrl: pageArt),
                              ),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                Positioned.fill(child: child!),
              ],
            );
          },
        );
      },
    );
  }
}
