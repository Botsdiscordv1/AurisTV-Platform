import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;
import 'package:ui_web/ui_web.dart' as ui_web;

/// Componente que renderiza una barra de título personalizada al estilo Aeri
/// cuando la app corre en Tauri Desktop (`window.__AURIS_DESKTOP__`).
class DesktopTitleBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;

  const DesktopTitleBar({
    super.key,
    this.title = 'AurisTV',
  });

  @override
  Size get preferredSize => const Size.fromHeight(32.0);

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
      color: const Color(0xFF0F0F11),
      child: Row(
        children: [
          // Área arrastrable (Drag region de Tauri)
          const Expanded(
            child: HtmlElementView(viewType: viewType),
          ),
          // Botones de control (Minimizar, Maximizar/Restaurar, Cerrar)
          _TitleButton(
            icon: Icons.remove_rounded,
            hoverColor: Colors.white10,
            iconColor: Colors.white70,
            onPressed: () => _invokeDesktopMethod('minimize'),
          ),
          _TitleButton(
            icon: Icons.crop_square_rounded,
            iconSize: 14,
            hoverColor: Colors.white10,
            iconColor: Colors.white70,
            onPressed: () => _invokeDesktopMethod('toggleMaximize'),
          ),
          _TitleButton(
            icon: Icons.close_rounded,
            hoverColor: const Color(0xFFE81123),
            iconColor: Colors.white70,
            onPressed: () => _invokeDesktopMethod('close'),
          ),
        ],
      ),
    );
  }
}

class _TitleButton extends StatefulWidget {
  final IconData icon;
  final double iconSize;
  final Color hoverColor;
  final Color iconColor;
  final VoidCallback onPressed;

  const _TitleButton({
    required this.icon,
    this.iconSize = 16,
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
            child: Icon(
              widget.icon,
              size: widget.iconSize,
              color: _isHovered ? Colors.white : widget.iconColor,
            ),
          ),
        ),
      ),
    );
  }
}
