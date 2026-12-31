import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

/// Puente minimo para la capa nativa de Tauri (Fase 4).
///
/// Solo tiene efecto cuando la app corre dentro de Tauri
/// (`window.__AURIS_DESKTOP__` presente). En navegador normal es no-op.
class DesktopBridge {
  DesktopBridge._();

  /// Indica si la app corre dentro de Tauri Desktop.
  static bool get isDesktop {
    if (!kIsWeb) return false;
    try {
      return _aurisDesktop != null;
    } catch (_) {
      return false;
    }
  }

  static bool get _isDesktop => isDesktop;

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

  // ---------- Actualizador automático ----------

  static Future<String?> _invokeString(String method) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return null;
    try {
      final fn = desktop[method];
      if (fn is! JSFunction) return null;
      final JSAny? result =
          await (fn.callAsFunction() as JSPromise<JSAny?>).toDart;
      if (result != null) {
        try {
          return (result as JSString).toDart;
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[DesktopBridge] $method error: $e');
    }
    return null;
  }

  static Future<bool> _invokeVoid(String method) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return false;
    try {
      final fn = desktop[method];
      if (fn is! JSFunction) return false;
      await (fn.callAsFunction() as JSPromise<JSAny?>).toDart;
      return true;
    } catch (e) {
      debugPrint('[DesktopBridge] $method error: $e');
      return false;
    }
  }

  /// Consulta GitHub Releases. Devuelve `null` si no hay versión nueva o si
  /// la comprobación falla (sin red, sin release, fuera de Tauri).
  static Future<Map<String, dynamic>?> checkUpdate() async {
    final raw = await _invokeString('checkUpdate');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  /// Inicia la descarga del `.exe` de la actualización en segundo plano.
  static Future<bool> downloadUpdate() => _invokeVoid('downloadUpdate');

  /// Avance de la descarga: `{state, received, total, error}`.
  static Future<Map<String, dynamic>?> getUpdateProgress() async {
    final raw = await _invokeString('getUpdateProgress');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  /// Reemplaza el `.exe` y reinicia la app. No vuelve si tiene éxito.
  static Future<bool> applyUpdate() => _invokeVoid('applyUpdate');
}