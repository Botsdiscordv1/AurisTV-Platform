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

  /// `true` mientras la ventana PiP nativa del escritorio está activa.
  static final ValueNotifier<bool> nativePipActive = ValueNotifier<bool>(false);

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

  // ---------- PiP nativo del escritorio ----------

  static Future<bool> _invokeBool(String method) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return false;
    try {
      final fn = desktop[method];
      if (fn is! JSFunction) return false;
      final JSAny? result =
          await (fn.callAsFunction() as JSPromise<JSAny?>).toDart;
      if (result != null) {
        try {
          return (result as JSBoolean).toDart;
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[DesktopBridge] $method error: $e');
    }
    return false;
  }

  /// Abre la ventana PiP nativa con el payload JSON del stream.
  ///
  /// Devuelve `null` si se abrió, o el motivo del fallo para mostrarlo al
  /// usuario (p. ej. que WebView2 rechace `requestWindow`).
  static Future<String?> enterNativePip(String payloadJson) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return 'la app no corre en el escritorio';
    try {
      final JSAny? result = desktop.callMethod(
        'enterNativePip'.toJS,
        payloadJson.toJS,
      );
      final JSAny? value = await (result as JSPromise<JSAny?>).toDart;
      if (value == null) return 'sin respuesta del navegador';
      try {
        final String msg = (value as JSString).toDart;
        return msg.isEmpty ? null : msg;
      } catch (_) {
        // Respuesta booleana (versión vieja del puente): `true` = abierto.
        if ((value as JSBoolean).toDart) return null;
        return 'no se pudo abrir la ventana PiP';
      }
    } catch (e) {
      debugPrint('[DesktopBridge] enterNativePip error: $e');
      return e.toString();
    }
  }

  /// Cierra la ventana PiP: `'expand'` vuelve al reproductor completo y
  /// `'close'` simplemente la descarta (el motor sigue donde estaba).
  static Future<void> exitNativePip(String mode) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return;
    try {
      final JSAny? result = desktop.callMethod(
        'exitNativePip'.toJS,
        mode.toJS,
      );
      await (result as JSPromise<JSAny?>).toDart;
    } catch (e) {
      debugPrint('[DesktopBridge] exitNativePip error: $e');
    }
  }

  /// `true` mientras la ventana PiP nativa está abierta.
  static Future<bool> isNativePipActive() => _invokeBool('isNativePipActive');

  /// Último progreso del PiP: `{open, position, duration, playing}`.
  static Future<Map<String, dynamic>?> getNativePipResult() async {
    final raw = await _invokeString('getNativePipResult');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  /// Invoca un comando de Tauri genérico.
  static Future<void> invokeTauri(String cmd) async {
    final desktop = _aurisDesktop;
    if (desktop == null) return;
    try {
      final ctx = globalContext;
      final ti = ctx['__TAURI_INTERNALS__'] as JSObject?;
      if (ti != null) {
        final invokeFn = ti['invoke'] as JSFunction?;
        if (invokeFn != null) {
          invokeFn.callAsFunction(null, cmd.toJS);
          return;
        }
      }
    } catch (e) {
      debugPrint('[DesktopBridge] invokeTauri $cmd error: $e');
    }
  }

  static bool get isTauri => _aurisDesktop != null;

  static final Map<String, Map<String, dynamic>> _embedCache = {};

  /// Resuelve un embed en segundo plano usando una WebView oculta de Tauri.
  /// Devuelve `{streamUrl, proxiedUrl, headers}` o `null` si falla o no es Tauri.
  static Future<Map<String, dynamic>?> resolveEmbed(
    String url, {
    int timeoutMs = 15000,
  }) async {
    if (_aurisDesktop == null) return null;
    final cached = _embedCache[url];
    if (cached != null) return cached;
    try {
      final ctx = globalContext;
      final ti = ctx['__TAURI_INTERNALS__'] as JSObject?;
      final invokeFn = ti?['invoke'] as JSFunction?;
      if (invokeFn == null) return null;

      final args = {'url': url, 'timeoutMs': timeoutMs}.jsify();
      final promise = invokeFn.callAsFunction(null, 'resolve_embed'.toJS, args) as JSPromise?;
      if (promise == null) return null;
      final res = await promise.toDart;
      final dartRes = res.dartify();
      if (dartRes is Map) {
        final map = Map<String, dynamic>.from(dartRes);
        _embedCache[url] = map;
        return map;
      }
    } catch (e) {
      debugPrint('[DesktopBridge] resolveEmbed error: $e');
    }
    return null;
  }
}