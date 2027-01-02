import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;
import 'dart:ui_web' as ui_web;

/// Componente que renderiza una barra de título personalizada al estilo Aeri
/// cuando la app corre en Tauri Desktop (`window.__AURIS_DESKTOP__`).
class DesktopTitleBar extends StatefulWidget implements PreferredSizeWidget {
  final String title;

  const DesktopTitleBar({
    super.key,
    this.title = 'AurisTV',
  });

  @override
  Size get preferredSize => const Size.fromHeight(32.0);

  @override
  State<DesktopTitleBar> createState() => _DesktopTitleBarState();
}

class _DesktopTitleBarState extends State<DesktopTitleBar> {
  bool _isMaximized = false;
  JSFunction? _resizeListener;

  @override
  void initState() {
    super.initState();
    if (isDesktopReady) {
      _syncMaximizedState();
      _resizeListener = ((web.Event _) {
        _syncMaximizedState();
      }).toJS;
      web.window.addEventListener('resize', _resizeListener);
    }
  }

  @override
  void dispose() {
    if (_resizeListener != null) {
      web.window.removeEventListener('resize', _resizeListener);
    }
    super.dispose();
  }

  Future<void> _syncMaximizedState() async {
    try {
      final ctx = globalContext;
      final ti = ctx['__TAURI_INTERNALS__'] as JSObject?;
      final invokeFn = ti?['invoke'] as JSFunction?;
      if (invokeFn == null) return;
      final promise =
          invokeFn.callAsFunction(null, 'plugin:window|is_maximized'.toJS)
              as JSPromise?;
      if (promise == null) return;
      final res = (await promise.toDart).dartify();
      if (mounted && res is bool && res != _isMaximized) {
        setState(() => _isMaximized = res);
      }
    } catch (_) {}
  }

  static bool get isDesktopReady {
    if (!kIsWeb) return false;
    try {
      final ctx = globalContext;
      final w = ctx['window'] as JSObject?;
      if (w == null) return false;
      return w['__AURIS_DESKTOP__'] != null;
    } catch (_) {
      return false;
    }
  }

  static bool _factoryRegistered = false;
  static const String viewType = 'auris-titlebar-drag-region';

  static void ensureViewFactory() {
    if (_factoryRegistered) return;
    _factoryRegistered = true;
    ui_web.platformViewRegistry.registerViewFactory(viewType, (int viewId) {
      final web.HTMLDivElement div =
          web.document.createElement('div') as web.HTMLDivElement;
      div.style
        ..width = '100%'
        ..height = '100%'
        ..setProperty('-webkit-app-region', 'drag');
      div.setAttribute('data-tauri-drag-region', '');
      return div;
    });
  }

  static void _invokeDesktopMethod(String method) {
    try {
      final ctx = globalContext;
      final w = ctx['window'] as JSObject?;
      if (w == null) return;
      final desktop = w['__AURIS_DESKTOP__'] as JSObject?;
      if (desktop == null) return;
      final fn = desktop[method];
      if (fn is JSFunction) {
        fn.callAsFunction();
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktopReady) return const SizedBox.shrink();

    ensureViewFactory();

    return Container(
      height: 32.0,
      color: Colors.transparent,
      child: Row(
        children: [
          // Dejar libre la esquina superior izquierda (ej. botón volver '<')
          const SizedBox(width: 64),
          // Área arrastrable (Drag region de Tauri)
          const Expanded(
            child: HtmlElementView(viewType: viewType),
          ),
          // Botones de control (Minimizar, Maximizar/Restaurar, Cerrar)
          _TitleButton(
            type: _WinIconType.minimize,
            hoverColor: Colors.white10,
            iconColor: Colors.white70,
            onPressed: () => _invokeDesktopMethod('minimize'),
          ),
          _TitleButton(
            type: _isMaximized ? _WinIconType.restore : _WinIconType.maximize,
            hoverColor: Colors.white10,
            iconColor: Colors.white70,
            onPressed: () {
              _invokeDesktopMethod('toggleMaximize');
              Future.delayed(
                const Duration(milliseconds: 80),
                _syncMaximizedState,
              );
            },
          ),
          _TitleButton(
            type: _WinIconType.close,
            hoverColor: const Color(0xFFE81123),
            iconColor: Colors.white70,
            onPressed: () => _invokeDesktopMethod('close'),
          ),
        ],
      ),
    );
  }
}

enum _WinIconType { minimize, maximize, restore, close }

class _TitleButton extends StatefulWidget {
  final _WinIconType type;
  final Color hoverColor;
  final Color iconColor;
  final VoidCallback onPressed;

  const _TitleButton({
    required this.type,
    required this.hoverColor,
    required this.iconColor,
    required this.onPressed,
  });

  @override
  State<_TitleButton> createState() => _TitleButtonState();
}

class _TitleButtonState extends State<_TitleButton> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: GestureDetector(
        onTap: widget.onPressed,
        child: Container(
          width: 46,
          height: 32,
          color: _isHovered ? widget.hoverColor : Colors.transparent,
          child: Center(
            child: CustomPaint(
              size: const Size.square(10),
              painter: _WinButtonPainter(
                type: widget.type,
                color: _isHovered ? Colors.white : widget.iconColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WinButtonPainter extends CustomPainter {
  final _WinIconType type;
  final Color color;

  const _WinButtonPainter({required this.type, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.05
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    switch (type) {
      case _WinIconType.minimize:
        final y = size.height * 0.5;
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      case _WinIconType.maximize:
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0.5, 0.5, size.width - 1, size.height - 1),
            const Radius.circular(1.2),
          ),
          paint,
        );
      case _WinIconType.restore:
        final offset = size.width * 0.22;
        final frontSize = size.width - offset;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(0.5, offset, frontSize - 0.5, frontSize - 0.5),
            const Radius.circular(1.2),
          ),
          paint,
        );
        final backPath = Path()
          ..moveTo(offset, offset * 0.5)
          ..lineTo(offset, 0.5)
          ..lineTo(size.width - 0.5, 0.5)
          ..lineTo(size.width - 0.5, frontSize)
          ..lineTo(frontSize + offset * 0.5, frontSize);
        canvas.drawPath(backPath, paint);
      case _WinIconType.close:
        canvas.drawLine(
          const Offset(0.5, 0.5),
          Offset(size.width - 0.5, size.height - 0.5),
          paint,
        );
        canvas.drawLine(
          Offset(size.width - 0.5, 0.5),
          Offset(0.5, size.height - 0.5),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _WinButtonPainter oldDelegate) =>
      oldDelegate.type != type || oldDelegate.color != color;
}
