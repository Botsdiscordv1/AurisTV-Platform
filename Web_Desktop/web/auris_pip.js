/*
 * AurisTV — PiP de escritorio SIN recarga (Document Picture-in-Picture API).
 *
 * La ventana la abre el propio navegador (`documentPictureInPicture.
 * requestWindow`): es flotante, always-on-top y no sobrevive a la ventana
 * principal. Aquí se MUEVE el mismo `<video>` que ya está reproduciendo (con
 * hls.js/Shaka vivos y su MediaSource intacto): no se vuelve a pedir el
 * manifiesto, no se pierde el buffer ni la posición, y el audio sigue sin
 * cortarse. Al cerrar, el vídeo vuelve al host de Flutter con
 * `AurisShaka.reattach()` (el mismo flujo que al volver de otra ruta).
 *
 * API (la consume `auris_desktop.js` → DesktopBridge):
 *   AurisPip.enter(payloadJson) -> Promise<bool>  ({title, subtitle})
 *   AurisPip.exit(mode)         -> void           ('expand' | 'close')
 *   AurisPip.isOpen()           -> bool
 *   AurisPip.status()           -> {open, expanded, position, duration, playing}
 */
(function () {
  'use strict';

  var pipWin = null; // Window de la ventana PiP
  var pipLabel = ''; // Etiqueta Tauri de esa ventana (pip-0, pip-1, …)
  var ui = null; // Referencias a la UI (vive en el documento del PiP)
  var video = null; // El MISMO <video> de la ventana principal
  var expanded = false; // Último modo de cierre (lo lee Dart al restaurar)
  var videoEvents = []; // Suscripciones sobre <video> (se retiran al cerrar)
  var uiEvents = []; // Suscripciones sobre la UI del PiP
  var watchdog = null; // Sincroniza el <video> si el motor lo recrea
  var park = null; // Contenedor oculto de aparcamiento en la principal

  var ICON_PLAY =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M8 5v14l11-7z"/></svg>';
  var ICON_PAUSE =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M6 5h4v14H6zm8 0h4v14h-4z"/></svg>';
  var ICON_BACK =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M12 5V1L7 6l5 5V7c3.31 0 6 2.69 6 6s-2.69 6-6 6-6-2.69-6-6H4c0 4.42 3.58 8 8 8s8-3.58 8-8-3.58-8-8-8zm-1.1 11H10v-4.5H8.5V11H7v6h3.9v-.9zm3.6-3.5c-.28 0-.5.22-.5.5v3c0 .28.22.5.5.5h3c.28 0 .5-.22.5-.5v-3c0-.28-.22-.5-.5-.5h-3z"/></svg>';
  var ICON_FWD =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M18 13c0 3.31-2.69 6-6 6s-6-2.69-6-6 2.69-6 6-6v4l5-5-5-5v4c-4.42 0-8 3.58-8 8s3.58 8 8 8 8-3.58 8-8h-2zm-8.6 3.3h1.1v-4.5h-1.5V13H8v.9h1.4v3.4zm4.6-4.5h-2.9v3.9h2.9v-3.9zm-.9 2.9h-1v-2h1v2z"/></svg>';
  var ICON_VOL =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M3 9v6h4l5 5V4L7 9H3zm13.5 3A4.5 4.5 0 0 0 14 7.97v8.05c1.48-.73 2.5-2.25 2.5-4.02z"/></svg>';
  var ICON_MUTE =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M16.5 12A4.5 4.5 0 0 0 14 7.97v2.21l2.45 2.45c.03-.2.05-.41.05-.63zm2.5 0c0 .94-.2 1.82-.54 2.64l1.51 1.51A8.8 8.8 0 0 0 21 12a9 9 0 0 0-7-8.77v2.06c2.89.86 5 3.54 5 6.71zM4.27 3 3 4.27 7.73 9H3v6h4l5 5v-6.73l4.25 4.25c-.67.52-1.42.93-2.25 1.18v2.06a9 9 0 0 0 3.69-1.81L19.73 21 21 19.73l-9-9L4.27 3zM12 4 9.91 6.09 12 8.18V4z"/></svg>';
  var ICON_EXPAND =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 14H5v5h5v-2H7v-3zm-2-4h2V7h3V5H5v5zm12 7h-3v2h5v-5h-2v3zM14 5v2h3v3h2V5h-5z"/></svg>';
  var ICON_CLOSE =
    '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M19 6.41 17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z"/></svg>';

  // Mismo estilo del antiguo `pip.html`, sin el botón de fijar: la ventana
  // Document PiP ya es always-on-top por especificación.
  var PIP_CSS =
    'html,body{margin:0;height:100%;background:#000;overflow:hidden;color:#fff;' +
    'font-family:system-ui,"Segoe UI",sans-serif;user-select:none}' +
    '#card{position:fixed;inset:0;background:#000;overflow:hidden;cursor:pointer}' +
    '#stage{position:absolute;inset:0;background:#000;overflow:hidden}' +
    '#stage video{width:100%;height:100%;object-fit:contain;background:#000;display:block}' +
    '#status{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;' +
    'color:#ccc;font-size:13px;text-align:center;padding:16px;pointer-events:none;z-index:4;' +
    'text-shadow:0 1px 3px #000}' +
    '#status.hidden{display:none}' +
    '#top{position:absolute;left:0;right:0;top:0;z-index:3;display:flex;align-items:center;' +
    'gap:8px;padding:8px 8px 18px 12px;cursor:move;' +
    'background:linear-gradient(to bottom,rgba(0,0,0,.62),rgba(0,0,0,0));opacity:0;' +
    'transition:opacity .15s ease}' +
    'body:hover #top,body.show-ui #top{opacity:1}' +
    '#title{flex:1;min-width:0;font-size:12px;font-weight:600;white-space:nowrap;' +
    'overflow:hidden;text-overflow:ellipsis;text-shadow:0 1px 3px #000;pointer-events:none}' +
    '#tools{display:flex;align-items:center;gap:2px}' +
    '#tools button{background:transparent;border:0;color:#fff;cursor:pointer;width:28px;' +
    'height:28px;padding:0;border-radius:8px;display:inline-flex;align-items:center;' +
    'justify-content:center;transition:background .12s ease}' +
    '#tools button:hover{background:rgba(255,255,255,.18)}' +
    '#tools svg{width:17px;height:17px;display:block}' +
    '#center{position:absolute;inset:0;z-index:2;pointer-events:none;display:flex;' +
    'align-items:center;justify-content:center;gap:18px;opacity:0;transition:opacity .15s ease}' +
    'body:hover #center,body.paused #center,body.show-ui #center{opacity:1}' +
    '#center button{pointer-events:auto;background:rgba(0,0,0,.42);border:0;color:#fff;' +
    'cursor:pointer;border-radius:50%;width:40px;height:40px;padding:0;display:inline-flex;' +
    'align-items:center;justify-content:center;transition:background .12s ease,transform .08s ease}' +
    '#center button:hover{background:rgba(0,0,0,.66)}' +
    '#center button:active{transform:scale(.94)}' +
    '#center button svg{width:22px;height:22px;display:block}' +
    '#center #play{width:58px;height:58px;background:rgba(255,255,255,.94);color:#111;' +
    'box-shadow:0 4px 16px rgba(0,0,0,.45)}' +
    '#center #play:hover{background:#fff}' +
    '#center #play svg{width:30px;height:30px}' +
    '#bottom{position:absolute;left:0;right:0;bottom:0;z-index:3;padding:18px 12px 8px;' +
    'background:linear-gradient(to top,rgba(0,0,0,.72),rgba(0,0,0,0));opacity:0;' +
    'transition:opacity .15s ease}' +
    'body:hover #bottom,body.show-ui #bottom,#bottom:focus-within{opacity:1}' +
    '#seek{-webkit-appearance:none;appearance:none;width:100%;height:4px;margin:0 0 8px;' +
    'border-radius:2px;background:rgba(255,255,255,.28);outline:none;cursor:pointer}' +
    '#seek::-webkit-slider-thumb{-webkit-appearance:none;appearance:none;width:12px;height:12px;' +
    'border-radius:50%;background:#EF7A1E;border:0;cursor:pointer}' +
    '#row{display:flex;align-items:center;gap:8px}' +
    '#time{font-size:11px;font-variant-numeric:tabular-nums;opacity:.92;white-space:nowrap}' +
    '#sp{flex:1}' +
    '#mute{background:transparent;border:0;color:#fff;cursor:pointer;width:28px;height:28px;' +
    'padding:0;border-radius:8px;display:inline-flex;align-items:center;justify-content:center}' +
    '#mute:hover{background:rgba(255,255,255,.18)}' +
    '#mute svg{width:18px;height:18px;display:block}';

  var PIP_HTML =
    '<div id="card">' +
    '<div id="stage"></div>' +
    '<div id="status" class="hidden"></div>' +
    '<div id="top">' +
    '<div id="title"></div>' +
    '<div id="tools">' +
    '<button id="expand" title="Expandir reproductor" aria-label="Expandir reproductor"></button>' +
    '<button id="close" title="Cerrar" aria-label="Cerrar"></button>' +
    "</div></div>" +
    '<div id="center">' +
    '<button id="back10" title="Retroceder 10 s" aria-label="Retroceder 10 segundos"></button>' +
    '<button id="play" title="Reproducir / Pausar" aria-label="Reproducir o pausar"></button>' +
    '<button id="fwd10" title="Avanzar 10 s" aria-label="Avanzar 10 segundos"></button>' +
    "</div>" +
    '<div id="bottom">' +
    '<input id="seek" type="range" min="0" max="1000" step="1" value="0" aria-label="Progreso">' +
    '<div id="row">' +
    '<div id="time">0:00 / 0:00</div><div id="sp"></div>' +
    '<button id="mute" title="Silenciar" aria-label="Silenciar"></button>' +
    "</div></div></div>";

  // ---------- utilidades ----------

  function addEvent(list, target, type, fn) {
    if (!target || !target.addEventListener) return;
    target.addEventListener(type, fn);
    list.push({ target: target, type: type, fn: fn });
  }

  function clearEvents(list) {
    for (var i = 0; i < list.length; i++) {
      try {
        list[i].target.removeEventListener(list[i].type, list[i].fn);
      } catch (e) {}
    }
    list.length = 0;
  }

  function engineVideo() {
    try {
      if (window.AurisShaka && typeof window.AurisShaka.getVideo === 'function') {
        return window.AurisShaka.getVideo();
      }
    } catch (e) {}
    return undefined; // undefined = sin puente; null = motor liberado
  }

  function setPipMode(on) {
    try {
      if (window.AurisShaka && typeof window.AurisShaka.setPipMode === 'function') {
        window.AurisShaka.setPipMode(on);
      }
    } catch (e) {}
  }

  function reattach() {
    try {
      if (window.AurisShaka && typeof window.AurisShaka.reattach === 'function') {
        return !!window.AurisShaka.reattach();
      }
    } catch (e) {}
    return false;
  }

  function fmtTime(s) {
    if (!isFinite(s)) s = 0;
    s = Math.max(0, Math.floor(Number(s) || 0));
    var h = Math.floor(s / 3600);
    var m = Math.floor((s % 3600) / 60);
    var sec = s % 60;
    var pad = function (n) {
      return (n < 10 ? '0' : '') + n;
    };
    if (h > 0) return h + ':' + pad(m) + ':' + pad(sec);
    return m + ':' + pad(sec);
  }

  // ---------- UI ----------

  function setStatus(text) {
    if (!ui) return;
    if (!text) {
      ui.status.classList.add('hidden');
      return;
    }
    ui.status.classList.remove('hidden');
    ui.status.textContent = text;
  }

  function isPlaying() {
    return !!video && !video.paused && !video.ended;
  }

  function renderPlay() {
    if (!ui) return;
    ui.play.innerHTML = isPlaying() ? ICON_PAUSE : ICON_PLAY;
    // Los controles centrales se quedan visibles mientras esté en pausa.
    try {
      if (pipWin && pipWin.document && pipWin.document.body) {
        pipWin.document.body.classList.toggle('paused', !isPlaying());
      }
    } catch (e) {}
  }

  function renderMute() {
    if (!ui || !video) return;
    ui.mute.innerHTML = video.muted || video.volume === 0 ? ICON_MUTE : ICON_VOL;
  }

  function renderTime() {
    if (!ui || !video) return;
    var d = isFinite(video.duration) ? video.duration : 0;
    ui.time.textContent = fmtTime(video.currentTime) + ' / ' + fmtTime(d);
    if (!dragging && d > 0) {
      ui.seek.value = String(Math.round((video.currentTime / d) * 1000));
    }
  }

  var dragging = false;

  function togglePlay() {
    if (!video) return;
    if (isPlaying()) {
      video.pause();
      return;
    }
    var p = video.play();
    if (p && p.catch) p.catch(function () {});
  }

  function skip(delta) {
    if (!video) return;
    var d = isFinite(video.duration) ? video.duration : 0;
    var t = (video.currentTime || 0) + delta;
    if (d > 0) t = Math.min(t, d - 0.2);
    try {
      video.currentTime = Math.max(0, t);
    } catch (e) {}
  }

  function exit(mode) {
    expanded = mode === 'expand';
    if (!pipWin) return;
    try {
      pipWin.close();
    } catch (e) {
      cleanup();
    }
  }

  function wireUi(win) {
    var doc = win.document;
    ui = {
      card: doc.getElementById('card'),
      stage: doc.getElementById('stage'),
      status: doc.getElementById('status'),
      top: doc.getElementById('top'),
      title: doc.getElementById('title'),
      play: doc.getElementById('play'),
      back10: doc.getElementById('back10'),
      fwd10: doc.getElementById('fwd10'),
      seek: doc.getElementById('seek'),
      time: doc.getElementById('time'),
      mute: doc.getElementById('mute'),
      expand: doc.getElementById('expand'),
      close: doc.getElementById('close'),
    };

    ui.expand.innerHTML = ICON_EXPAND;
    ui.close.innerHTML = ICON_CLOSE;
    ui.back10.innerHTML = ICON_BACK;
    ui.fwd10.innerHTML = ICON_FWD;
    ui.play.innerHTML = ICON_PLAY;
    ui.mute.innerHTML = ICON_VOL;

    var stop = function (e) {
      e.stopPropagation();
    };
    addEvent(uiEvents, ui.play, 'click', function (e) {
      stop(e);
      togglePlay();
    });
    addEvent(uiEvents, ui.back10, 'click', function (e) {
      stop(e);
      skip(-10);
    });
    addEvent(uiEvents, ui.fwd10, 'click', function (e) {
      stop(e);
      skip(10);
    });
    addEvent(uiEvents, ui.mute, 'click', function (e) {
      stop(e);
      if (!video) return;
      video.muted = !video.muted;
      renderMute();
    });
    addEvent(uiEvents, ui.expand, 'click', function (e) {
      stop(e);
      exit('expand');
    });
    addEvent(uiEvents, ui.close, 'click', function (e) {
      stop(e);
      exit('close');
    });
    addEvent(uiEvents, ui.seek, 'input', function () {
      dragging = true;
      var d = video && isFinite(video.duration) ? video.duration : 0;
      var t = (Number(ui.seek.value) / 1000) * d;
      ui.time.textContent = fmtTime(t) + ' / ' + fmtTime(d);
    });
    addEvent(uiEvents, ui.seek, 'change', function () {
      var d = video && isFinite(video.duration) ? video.duration : 0;
      try {
        video.currentTime = (Number(ui.seek.value) / 1000) * d;
      } catch (e) {}
      dragging = false;
    });
    addEvent(uiEvents, ui.card, 'click', togglePlay);
    addEvent(uiEvents, ui.card, 'dblclick', function (e) {
      stop(e);
      exit('expand');
    });

    // La ventana no tiene barra de título: se arrastra desde la cabecera.
    // El comando corre en la ventana principal (aquí no hay
    // `__TAURI_INTERNALS__`), por eso se le pasa la etiqueta `pip-N`.
    addEvent(uiEvents, ui.top, 'pointerdown', function (e) {
      if (e.button !== 0 || !pipLabel) return;
      try {
        e.preventDefault();
        var p = window.__TAURI_INTERNALS__.invoke('plugin:window|start_dragging', {
          label: pipLabel,
        });
        if (p && p.catch) p.catch(function () {});
      } catch (err) {}
    });
    // Arrastrar no debe alternar la reproducción (el click burbujea a #card).
    addEvent(uiEvents, ui.top, 'click', stop);

    addEvent(uiEvents, win, 'keydown', function (e) {
      if (e.key === ' ' || e.key === 'k') {
        e.preventDefault();
        togglePlay();
      } else if (e.key === 'ArrowLeft') {
        e.preventDefault();
        skip(-10);
      } else if (e.key === 'ArrowRight') {
        e.preventDefault();
        skip(10);
      } else if (e.key === 'm' || e.key === 'M') {
        if (!video) return;
        video.muted = !video.muted;
        renderMute();
      } else if (e.key === 'Escape') {
        e.preventDefault();
        exit('expand');
      }
    });
  }

  function wireVideo() {
    addEvent(videoEvents, video, 'play', renderPlay);
    addEvent(videoEvents, video, 'pause', renderPlay);
    addEvent(videoEvents, video, 'playing', function () {
      setStatus('');
      renderPlay();
    });
    addEvent(videoEvents, video, 'timeupdate', renderTime);
    addEvent(videoEvents, video, 'durationchange', renderTime);
    addEvent(videoEvents, video, 'loadedmetadata', renderTime);
    addEvent(videoEvents, video, 'volumechange', renderMute);
    addEvent(videoEvents, video, 'error', function () {
      if (video && video.error && video.error.code === 4) return;
      setStatus('No se pudo reproducir el vídeo');
    });
  }

  // ---------- sincronización con el motor ----------

  /** Mueve el <video> al escenario del PiP y le engancha sus eventos. */
  function moveVideo() {
    if (!video || !ui) return;
    if (video.parentNode !== ui.stage) ui.stage.appendChild(video);
    clearEvents(videoEvents);
    wireVideo();
    renderPlay();
    renderTime();
    renderMute();
  }

  /**
   * El motor puede recrear el <video> (cambio a hls.js, cambio de pista):
   * hay que adoptar el elemento nuevo o la ventana PiP se quedaría vacía.
   */
  function syncVideo() {
    if (!pipWin || !ui) return;
    var cur = engineVideo();
    if (cur === null) {
      // El motor se liberó con el PiP abierto (sesión terminada): no hay nada
      // que seguir mostrando, se cierra y Dart restaura el reproductor.
      exit('close');
      return;
    }
    if (cur && cur !== video) {
      video = cur;
      moveVideo();
      return;
    }
    if (video && video.parentNode !== ui.stage) {
      ui.stage.appendChild(video);
    }
  }

  /**
   * Tras cerrar el PiP, el <video> vuelve al host de Flutter. Si el host aún
   * no existe (Flutter tarda en remontar el platform view, o el watch ya no
   * está montado), se aparca oculto en la página principal para que el audio
   * no quede huérfano: en el próximo `AurisShaka.attach()` regresa solo.
   */
  function parkOrReattach(v) {
    var tries = 0;
    var t = setInterval(function () {
      tries++;
      var cur = engineVideo();
      if (cur === null) {
        // Motor liberado (sesión terminada): cortar el audio huérfano.
        try {
          v.pause();
        } catch (e) {}
        clearInterval(t);
        return;
      }
      if (cur && cur !== v) {
        clearInterval(t); // Otro elemento manda: este ya no interesa.
        return;
      }
      if (reattach()) {
        clearInterval(t);
        return;
      }
      if (tries === 1) parkVideo(v);
      if (tries >= 40) clearInterval(t); // ~6 s: el binder lo reengancha al montar
    }, 150);
  }

  function parkVideo(v) {
    try {
      if (!park) {
        park = document.createElement('div');
        park.style.cssText =
          'position:fixed;left:-10000px;top:0;width:1px;height:1px;' +
          'overflow:hidden;pointer-events:none;';
        document.body.appendChild(park);
      }
      if (v.parentNode !== park) park.appendChild(v);
    } catch (e) {}
  }

  // ---------- ciclo de vida ----------

  function cleanup() {
    if (watchdog) {
      clearInterval(watchdog);
      watchdog = null;
    }
    clearEvents(videoEvents);
    clearEvents(uiEvents);
    if (pipWin) {
      try {
        pipWin.removeEventListener('pagehide', onClose);
      } catch (e) {}
    }
    setPipMode(false);
    var v = video;
    pipWin = null;
    pipLabel = '';
    ui = null;
    if (v) parkOrReattach(v);
  }

  function onClose() {
    // Cerrado por nuestro botón, por la X del sistema o porque la ventana
    // principal murió: en todos los casos se restaura el reproductor.
    cleanup();
  }

  function buildUi(win, data) {
    var doc = win.document;
    try {
      doc.title = 'AurisTV';
    } catch (e) {}
    var style = doc.createElement('style');
    style.textContent = PIP_CSS;
    doc.head.appendChild(style);
    doc.body.innerHTML = PIP_HTML;
    wireUi(win);
    if (data && data.title) {
      ui.title.textContent = data.title + (data.subtitle ? ' · ' + data.subtitle : '');
    }
  }

  /** Motivo del último fallo de `enter()` (lo muestra Flutter en el SnackBar). */
  var lastError = '';

  function enter(payloadJson) {
    lastError = '';
    if (pipWin) return Promise.resolve(true);
    var data = {};
    try {
      data = JSON.parse(payloadJson || '{}') || {};
    } catch (e) {}
    var dpip = window.documentPictureInPicture;
    if (!dpip || typeof dpip.requestWindow !== 'function') {
      lastError = 'este navegador no soporta Document Picture-in-Picture';
      console.warn('[AurisPiP] ' + lastError);
      return Promise.resolve(false);
    }
    var v = engineVideo();
    if (!v) {
      lastError = 'no hay ningún vídeo en reproducción';
      console.warn('[AurisPiP] ' + lastError);
      return Promise.resolve(false);
    }
    expanded = false;
    return dpip
      .requestWindow({
        width: 420,
        height: 260,
        // Nuestros botones sustituyen al "volver a la pestaña" del navegador.
        disallowReturnToOpener: true,
      })
      .then(function (win) {
        pipWin = win;
        video = v;
        buildUi(win, data);
        setPipMode(true);
        moveVideo();
        addEvent(uiEvents, win, 'pagehide', onClose);
        // Etiqueta Tauri de la ventana recién creada (la fijó `on_new_window`):
        // sirve para arrastrarla desde la cabecera.
        try {
          var lp = window.__TAURI_INTERNALS__.invoke('pip_window_label');
          if (lp && lp.then) {
            lp
              .then(function (label) {
                if (pipWin === win) pipLabel = String(label || '');
              })
              .catch(function () {});
          }
        } catch (e) {}
        // Red de seguridad: si el motor recrea el <video>, adoptar el nuevo.
        watchdog = setInterval(syncVideo, 800);
        return true;
      })
      .catch(function (err) {
        lastError = String((err && err.message) || err || 'error desconocido');
        console.error('[AurisPiP] requestWindow:', err);
        pipWin = null;
        ui = null;
        video = null;
        return false;
      });
  }

  function isOpen() {
    return !!pipWin;
  }

  function status() {
    var v = engineVideo();
    if (v === undefined) v = video;
    var pos = 0;
    var dur = 0;
    var playing = false;
    if (v) {
      pos = v.currentTime || 0;
      dur = isFinite(v.duration) ? v.duration : 0;
      playing = !v.paused && !v.ended;
    }
    return {
      open: !!pipWin,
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
