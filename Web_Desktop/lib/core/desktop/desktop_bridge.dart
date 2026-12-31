import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

/// Puente minimo para la capa nativa de Tauri (Fase 4).
///
/// Solo tiene efecto cuando la app corre dentro de Tauri
/// (`window.__AURIS_DESKTOP__` presente). En navegador normal es no-op.
class DesktopBridge {
  DesktopBridge._();

  static bool get _isDesktop {
    if (!kIsWeb) return false;
    try {
      return _aurisDesktop != null;
    } catch (_) {
      return false;
    }
  }

  static JSObject? get _window {
    final ctx = globalContext;
    final w = ctx['window'];
    return w as JSObject?;
  }

  static JSObject? get _aurisDesktop {
    final w = _window;
    if (w == null) return null;
    final v = w['__AURIS_DESKTOP__'];
    return v as JSObject?;
  }

  /// Actualiza el titulo que `auris_desktop.js` envia a la barra de tareas.
  static void setTitle(String title) {
    final desktop = _aurisDesktop;
    if (desktop == null) return;
    desktop['title'] = title.toJS;
    // Refresca el estado de reproduccion con el nuevo titulo.
    final refresh = desktop['refreshPlaybackState'];
    if (refresh is JSFunction) {
      refresh.callAsFunction();
    }
  }

  /// Actualiza el subtítulo (info de episodio) para el SMTC de Windows.
  static void setSubtitle(String? subtitle) {
    final desktop = _aurisDesktop;
    if (desktop == null) return;
    desktop['subtitle'] = (subtitle ?? '').toJS;
    final refresh = desktop['refreshPlaybackState'];
    if (refresh is JSFunction) {
      refresh.callAsFunction();
    }
  }

  /// Actualiza la URL de la miniatura (cover art) para el SMTC de Windows.
  static void setCoverUrl(String? url) {
    final desktop = _aurisDesktop;
    if (desktop == null) return;
    desktop['coverUrl'] = (url ?? '').toJS;
    final refresh = desktop['refreshPlaybackState'];
    if (refresh is JSFunction) {
      refresh.callAsFunction();
    }
  }

  /// Inicializacion (no-op fuera de Tauri). Llamar una vez en main().
  static void init() {
    if (!_isDesktop) return;
    // Reservado para futuros atajos next/prev si los eventos sinteticos fallan.
  }
}