/*
 * AurisTV — PiP de escritorio SIN recarga (PiP nativa de vídeo de Chromium).
 *
 * WebView2 trae habilitada la Picture-in-Picture API de `<video>`: al abrir,
 * el navegador dibuja su propia ventana flotante (siempre encima, arrastrable
 * y redimensionable) y MANTIENE LA RELACIÓN DE ASPECTO DEL VÍDEO cuando el
 * usuario estira, así que no quedan bandas negras.
 *
 * El <video> NO se mueve del DOM ni se vuelve a pedir el manifiesto: solo
 * cambia dónde lo pinta Chromium. Por eso no hay recarga, no se corta el
 * audio y la posición se conserva.
 *
 * La ventana flotante la dibuja Chromium (con sus propios controles), así que
 * aquí no hay UI: lo que se controla es cuándo abrir/cerrar, el placeholder de
 * la ventana principal (Flutter) y el foco al salir.
 *
 * API (la consume `auris_desktop.js` → DesktopBridge):
 *   AurisPip.enter(payloadJson) -> Promise<bool>  ({title, subtitle})
 *   AurisPip.exit(mode)         -> void           ('expand' | 'close')
 *   AurisPip.isOpen()           -> bool
 *   AurisPip.status()           -> {open, expanded, position, duration, playing}
 */
(function () {
  'use strict';

  var pipElement = null; // <video> que está en la PiP nativa
  var expanded = false; // Último modo de cierre (lo lee Dart al restaurar)
  var byUs = false; // La salida la lanzamos nosotros (no Chromium)
  var leaveElement = null; // Elemento al que está enganchado `leavepictureinpicture`
  var leaveHandler = null;
  var watchdog = null; // Adopta/cierra si el motor recrea el <video>
  var lastError = ''; // Motivo del último fallo de `enter()` (SnackBar de Dart)

  function engineVideo() {
    try {
      if (window.AurisShaka && typeof window.AurisShaka.getVideo === 'function') {
        return window.AurisShaka.getVideo();
      }
    } catch (e) {}
    return undefined; // undefined = sin puente; null = motor liberado
  }

  function reattach() {
    try {
      if (window.AurisShaka && typeof window.AurisShaka.reattach === 'function') {
        return !!window.AurisShaka.reattach();
      }
    } catch (e) {}
    return false;
  }

  function log() {
    try {
      console.log.apply(console, ['[AurisPiP]'].concat([].slice.call(arguments)));
    } catch (e) {}
  }

  // ---------- ciclo de vida de la PiP ----------

  function detachLeave() {
    if (leaveElement && leaveHandler) {
      try {
        leaveElement.removeEventListener('leavepictureinpicture', leaveHandler);
      } catch (e) {}
    }
    leaveElement = null;
    leaveHandler = null;
  }

  function stopWatchdog() {
    if (watchdog) {
      clearInterval(watchdog);
      watchdog = null;
    }
  }

  /**
   * Pide a Rust que ponga la ventana principal en primer plano con foco.
   * `delay` en ms (0 = ya mismo). Solo para registro: el fallo se ve en
   * `pip_debug.log` como `[pip] focus_main …`.
   */
  function focusMain(delay) {
    setTimeout(function () {
      try {
        var fp = window.__TAURI_INTERNALS__.invoke('focus_main_window', {});
        if (fp && fp.catch) {
          fp.catch(function (err) {
            console.warn('[AurisPiP] focus_main_window:', err);
          });
        }
      } catch (e) {
        console.warn('[AurisPiP] focus_main_window:', e);
      }
    }, delay || 0);
  }

  /**
   * Cierre de la PiP (por nosotros o por los botones de Chromium): se marca
   * como "expandir" salvo que lo hayamos pedido nosotros con otro modo, se
   * reengancha el <video> al host y se avisa a Dart cerrando el ciclo.
   */
  function onLeave() {
    if (!byUs) expanded = true; // Botón "volver a la pestaña" / ✕ de Chromium
    byUs = false;
    var wasElement = leaveElement;
    detachLeave();
    pipElement = null;
    stopWatchdog();
    // El elemento sigue en su host (el reproductor no se desmonta mientras
    // hay PiP); esto es solo una red de seguridad por si acaso.
    if (wasElement) reattach();
    // La ventana flotante se cerró: si el cierre es un "expandir" (nuestro
    // botón o los controles de Chromium), devolver el foco y el primer plano
    // a la principal. Windows solo acepta `SetForegroundWindow` de quien
    // recibió la última entrada (fue el navegador), así que el comando lo hace
    // en Rust con `AttachThreadInput`. Se reintenta: al expandir, Dart reabre
    // la ruta del player justo después y esa reconstrucción puede quitar el
    // foco. Si el cierre fue un "cerrar" nuestro, no se roba el foco.
    if (expanded) {
      focusMain(0);
      focusMain(250);
      focusMain(700);
    }
    log('cerrada; expanded=' + expanded);
  }

  function startWatchdog() {
    stopWatchdog();
    watchdog = setInterval(function () {
      if (!pipElement) return;
      var cur = engineVideo();
      // El motor se liberó (sesión terminada) o recreó el <video> (cambio de
      // pista): la PiP mostraría el elemento viejo. Se cierra y Dart restaura.
      if (cur === null || (cur && cur !== pipElement)) {
        log('el motor cambió de <video>: se cierra la PiP');
        exit('expand');
      }
    }, 800);
  }

  function enter(payloadJson) {
    lastError = '';
    if (document.pictureInPictureElement) return Promise.resolve(true);

    var v = engineVideo();
    if (!v) {
      lastError = 'no hay ningún vídeo en reproducción';
      console.warn('[AurisPiP] ' + lastError);
      return Promise.resolve(false);
    }
    if (!document.pictureInPictureEnabled || v.disablePictureInPicture) {
      lastError = 'este navegador no soporta la PiP de vídeo';
      console.warn('[AurisPiP] ' + lastError);
      return Promise.resolve(false);
    }

    expanded = false;

    var p;
    try {
      // Requiere gesto del usuario: el clic del botón de Flutter sigue
      // vigente mientras la promesa se resuelve.
      p = v.requestPictureInPicture();
    } catch (err) {
      lastError = String((err && err.message) || err || 'error desconocido');
      console.error('[AurisPiP] requestPictureInPicture:', err);
      return Promise.resolve(false);
    }

    return Promise.resolve(p)
      .then(function (win) {
        pipElement = v;
        leaveElement = v;
        leaveHandler = onLeave;
        v.addEventListener('leavepictureinpicture', leaveHandler);
        startWatchdog();
        log('abierta ' + (win ? win.width + 'x' + win.height : ''));
        return true;
      })
      .catch(function (err) {
        lastError = String((err && err.message) || err || 'error desconocido');
        console.error('[AurisPiP] requestPictureInPicture:', err);
        return false;
      });
  }

  function exit(mode) {
    expanded = mode === 'expand';
    var el = document.pictureInPictureElement || pipElement;
    if (!el) return;
    byUs = true;
    try {
      var p = document.exitPictureInPicture();
      if (p && p.catch) {
        p.catch(function (err) {
          byUs = false;
          console.error('[AurisPiP] exitPictureInPicture:', err);
        });
      }
    } catch (err) {
      byUs = false;
      console.error('[AurisPiP] exitPictureInPicture:', err);
    }
  }

  function isOpen() {
    return !!document.pictureInPictureElement;
  }

  function status() {
    var v = engineVideo();
    if (v === undefined) v = pipElement;
    var pos = 0;
    var dur = 0;
    var playing = false;
    if (v) {
      pos = v.currentTime || 0;
      dur = isFinite(v.duration) ? v.duration : 0;
      playing = !v.paused && !v.ended;
    }
    return {
      open: isOpen(),
      expanded: expanded,
      position: pos,
      duration: dur,
      playing: playing,
    };
  }

  window.AurisPip = {
    enter: enter,
    exit: exit,
    isOpen: isOpen,
    status: status,
    error: function () {
      return lastError;
    },
  };
})();
