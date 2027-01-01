/*
 * AurisTV Desktop — capa inyectada por Rust antes de los scripts de la página.
 * Ver docs/PLAN_TAURI_DESKTOP.md (sección 8).
 *
 * - Reescritura de red: XHR y fetch de los hosts del backend y de los hosts de
 *   medios registrados van al proxy local (127.0.0.1:<puerto>) con token.
 * - Registro de pistas: envuelve `AurisShaka.load` para registrar el host del
 *   stream y sus cabeceras en el proxy antes de cargar.
 * - Estado de reproducción: eventos play/pause/ended del <video>.
 * - Acciones de barra de tareas / bandeja: evento `taskbar-media-action`.
 * - Login social: parchea `window.open` para abrir la ventana OAuth de Tauri y
 *   convierte el callback `oauth-callback-url` en un MessageEvent.
 * - Intercambio de token de AniList: `api.allorigins.win/get` -> `/allorigins`.
 */
(function () {
  'use strict';

  // Bloquea el menú contextual nativo de WebView2: la app dibuja el suyo.
  document.addEventListener('contextmenu', function (e) { e.preventDefault(); }, true);
  window.addEventListener('contextmenu', function (e) { e.preventDefault(); }, true);

  // Reenvía `console.*` a la consola del proceso (comando `debug_log`): en un
  // `.exe` de debug el subsistema es `console`, así que los fallos de JS (p. ej.
  // los del PiP) se ven en la terminal donde se lanza la app.
  (function () {
    var levels = ['log', 'info', 'warn', 'error'];
    levels.forEach(function (level) {
      var orig = console[level];
      if (typeof orig !== 'function') return;
      console[level] = function () {
        try {
          var parts = [];
          for (var j = 0; j < arguments.length; j++) {
            var a = arguments[j];
            if (typeof a === 'string') parts.push(a);
            else if (a && a.stack) parts.push(String(a.stack));
            else {
              try { parts.push(JSON.stringify(a)); } catch (e) { parts.push(String(a)); }
            }
          }
          var p = window.__TAURI_INTERNALS__.invoke('debug_log', {
            level: level,
            message: parts.join(' ').slice(0, 4000),
          });
          if (p && p.catch) p.catch(function () {});
        } catch (e) {}
        try { orig.apply(console, arguments); } catch (e) {}
      };
    });
  })();

  var D = window.__AURIS_DESKTOP__;
  if (!D || !D.port || !D.token) return;
  if (window.__AURIS_DESKTOP_READY__) return;
  window.__AURIS_DESKTOP_READY__ = true;
  if (!D.title) D.title = 'AurisTV';
  if (D.coverUrl === undefined) D.coverUrl = '';
  if (D.subtitle === undefined) D.subtitle = '';

  var PROXY_ORIGIN = 'http://127.0.0.1:' + D.port;
  var PROXY_PORT = String(D.port);
  var TOKEN = String(D.token);
  var APP_HOST = location.hostname;
  var BACKEND_HOSTS = [
    'anime.auristv.dpdns.org',
    'movies-series.auristv.dpdns.org',
    'kdramas.auristv.dpdns.org'
  ];
  var ALLORIGINS_HOST = 'api.allorigins.win';
  var OAUTH_REDIRECT_URI = 'https://auristv.dpdns.org/auth.html';
  var mediaHosts = {};

  function has(obj, key) {
    return Object.prototype.hasOwnProperty.call(obj, key);
  }

  function tauriInvoke(cmd, args) {
    var t = window.__TAURI__;
    if (t && t.core && typeof t.core.invoke === 'function') {
      return t.core.invoke(cmd, args || {});
    }
    return Promise.reject(new Error('tauri-no-disponible'));
  }

  function whenTauri(fn) {
    var tries = 0;
    (function attempt() {
      if (window.__TAURI__ && window.__TAURI__.event) {
        try {
          fn(window.__TAURI__);
        } catch (e) {}
        return;
      }
      if (++tries > 1200) return; // ~60 s
      setTimeout(attempt, 50);
    })();
  }

  function stripTokenQuery(search) {
    if (!search || search === '?') return '';
    var kept = search.slice(1).split('&').filter(function (seg) {
      return seg && seg.split('=')[0] !== '_t';
    });
    return kept.length ? '?' + kept.join('&') : '';
  }

  function addTokenIfMissing(u) {
    if (/(^|[?&])_t=/.test(u.search)) return u.toString();
    return u.toString() + (u.search ? '&' : '?') + '_t=' + TOKEN;
  }

  /** URL reescrita al proxy local, o null si no hay que tocarla. */
  function rewrite(raw) {
    var u;
    try {
      u = new URL(String(raw), location.href);
    } catch (e) {
      return null;
    }
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    var host = u.hostname.toLowerCase();

    // Ya es una URL del proxy (p. ej. resuelta por hls.js desde el manifiesto):
    // solo asegurar el token.
    if (host === '127.0.0.1' && u.port === PROXY_PORT && u.pathname.indexOf('/p/') === 0) {
      return addTokenIfMissing(u);
    }

    // AllOrigins (intercambio de token de AniList) -> endpoint local.
    if (host === ALLORIGINS_HOST && u.pathname.indexOf('/get') === 0) {
      var target = u.searchParams.get('url');
      if (!target) return null;
      return PROXY_ORIGIN + '/allorigins?url=' + encodeURIComponent(target) + '&_t=' + TOKEN;
    }

    if (BACKEND_HOSTS.indexOf(host) !== -1 || has(mediaHosts, host)) {
      var scheme = u.protocol === 'https:' ? 'https' : 'http';
      var path = u.pathname || '/';
      var query = stripTokenQuery(u.search);
      return (
        PROXY_ORIGIN +
        '/p/' +
        scheme +
        '/' +
        host +
        (u.port ? ':' + u.port : '') +
        path +
        query +
        (query ? '&' : '?') +
        '_t=' +
        TOKEN
      );
    }
    return null;
  }

  // ---------- Reescritura de red ----------

  if (window.XMLHttpRequest && window.XMLHttpRequest.prototype) {
    var xhrProto = window.XMLHttpRequest.prototype;
    var origOpen = xhrProto.open;
    if (typeof origOpen === 'function') {
      xhrProto.open = function (method, url) {
        var rewritten = null;
        try {
          rewritten = rewrite(url);
        } catch (e) {}
        if (rewritten) {
          var args = Array.prototype.slice.call(arguments);
          args[1] = rewritten;
          return origOpen.apply(this, args);
        }
        return origOpen.apply(this, arguments);
      };
    }
  }

  if (typeof window.fetch === 'function') {
    var origFetch = window.fetch;
    window.fetch = function (input, init) {
      try {
        if (typeof input === 'string' || (typeof URL !== 'undefined' && input instanceof URL)) {
          var rw = rewrite(input);
          if (rw) input = rw;
        } else if (typeof Request !== 'undefined' && input instanceof Request) {
          var rw2 = rewrite(input.url);
          if (rw2) input = new Request(rw2, input);
        }
      } catch (e) {}
      return origFetch.call(this, input, init);
    };
  }

  // Shaka reproduce MP4 progresivo con `video.src = url` (sin XHR/fetch):
  // también se reescribe para que salga por el proxy con sus cabeceras. Las
  // URLs `blob:` de MSE (hls.js/Shaka) no las toca `rewrite`.
  try {
    var mediaProto = window.HTMLMediaElement && window.HTMLMediaElement.prototype;
    if (mediaProto) {
      var srcDesc = Object.getOwnPropertyDescriptor(mediaProto, 'src');
      if (srcDesc && typeof srcDesc.set === 'function' && typeof srcDesc.get === 'function') {
        Object.defineProperty(mediaProto, 'src', {
          configurable: true,
          enumerable: srcDesc.enumerable,
          get: srcDesc.get,
          set: function (value) {
            var rw = null;
            try {
              rw = rewrite(value);
            } catch (e) {}
            return srcDesc.set.call(this, rw || value);
          }
        });
      }
      if (window.Element && window.Element.prototype) {
        var origSetAttribute = window.Element.prototype.setAttribute;
        if (typeof origSetAttribute === 'function') {
          mediaProto.setAttribute = function (name, value) {
            if (String(name).toLowerCase() === 'src') {
              try {
                var rw2 = rewrite(value);
                if (rw2) value = rw2;
              } catch (e) {}
            }
            return origSetAttribute.call(this, name, value);
          };
        }
      }
    }
  } catch (e) {}

  // Flutter web decodifica las imágenes creando un `<img crossOrigin="anonymous">`
  // (HtmlImageElementCodec). Esa petición no pasa por XHR/fetch: se reescribe
  // también para que llegue al proxy local con CORS válido para tauri.localhost.
  // Antes iba directa al backend, cuyo ACAO solo admite auristv.dpdns.org.
  try {
    var imgProto = window.HTMLImageElement && window.HTMLImageElement.prototype;
    if (imgProto) {
      var imgSrcDesc = Object.getOwnPropertyDescriptor(imgProto, 'src');
      if (imgSrcDesc && typeof imgSrcDesc.set === 'function' && typeof imgSrcDesc.get === 'function') {
        Object.defineProperty(imgProto, 'src', {
          configurable: true,
          enumerable: imgSrcDesc.enumerable,
          get: imgSrcDesc.get,
          set: function (value) {
            var rw = null;
            try {
              rw = rewrite(value);
            } catch (e) {}
            return imgSrcDesc.set.call(this, rw || value);
          }
        });
      }
      var origImgSetAttribute = window.Element && window.Element.prototype ? window.Element.prototype.setAttribute : null;
      if (typeof origImgSetAttribute === 'function') {
        imgProto.setAttribute = function (name, value) {
          if (String(name).toLowerCase() === 'src') {
            try {
              var rw3 = rewrite(value);
              if (rw3) value = rw3;
            } catch (e) {}
          }
          return origImgSetAttribute.call(this, name, value);
        };
      }
    }
  } catch (e) {}

  // ---------- Registro de pistas (AurisShaka.load) ----------

  function registerTrack(url, headersJson) {
    var headers = {};
    try {
      headers = JSON.parse(headersJson || '{}') || {};
    } catch (e) {}
    var clean = {};
    for (var key in headers) {
      if (has(headers, key) && typeof headers[key] === 'string') {
        clean[key] = headers[key];
      }
    }
    var abs = null;
    try {
      var u = new URL(String(url), location.href);
      if (u.protocol === 'http:' || u.protocol === 'https:') {
        var host = u.hostname.toLowerCase();
        if (host !== APP_HOST && host !== '127.0.0.1' && host !== 'localhost') {
          mediaHosts[host] = true;
          abs = u.toString();
        }
      }
    } catch (e) {}
    if (!abs) return Promise.resolve();
    return tauriInvoke('register_media_host', { url: abs, headers: clean }).catch(function () {});
  }

  function wrapAurisShaka(orig) {
    if (!orig || typeof orig.load !== 'function') return orig;
    if (orig.__aurisWrapped) return orig;
    var wrappedLoad = function (url, headersJson, mimeType) {
      return registerTrack(url, headersJson).then(function () {
        return orig.load(url, headersJson, mimeType);
      });
    };
    if (typeof Proxy === 'function') {
      return new Proxy(orig, {
        get: function (target, prop) {
          if (prop === 'load') return wrappedLoad;
          if (prop === '__aurisWrapped') return true;
          var value = target[prop];
          return typeof value === 'function' ? value.bind(target) : value;
        }
      });
    }
    var copy = { __aurisWrapped: true, load: wrappedLoad };
    for (var key in orig) {
      if (has(orig, key) && key !== 'load') copy[key] = orig[key];
    }
    return copy;
  }

  var shakaBridge = null;
  try {
    Object.defineProperty(window, 'AurisShaka', {
      configurable: true,
      enumerable: true,
      get: function () {
        return shakaBridge;
      },
      set: function (value) {
        shakaBridge = wrapAurisShaka(value);
      }
    });
  } catch (e) {}

  // ---------- Estado de reproducción ----------

  var lastPlayback = { isPlaying: null, title: null, subtitle: null, coverUrl: null, pos: null, dur: null };

  // SMTC solo acepta miniaturas http(s). Resolvemos las rutas relativas que
  // llegan desde Dart contra la URL de la página para que Rust reciba siempre
  // una URL absoluta (evita que la carátula se ignore en el volante de medios).
  function toAbsoluteUrl(raw) {
    var value = String(raw || '').trim();
    if (!value) return '';
    if (/^(https?:|data:)/i.test(value)) return value;
    try {
      return new URL(value, location.href).href;
    } catch (e) {
      return '';
    }
  }

  function syncPlayback(force) {
    var isPlaying = false;
    var position = 0;
    var duration = 0;
    try {
      var video = document.getElementById('auris-shaka-video') || document.querySelector('video');
      if (video) {
        isPlaying = !!(!video.paused && !video.ended);
        position = video.currentTime || 0;
        duration = isFinite(video.duration) ? video.duration : 0;
      }
    } catch (e) {}
    var title = String(D.title || 'AurisTV');
    var subtitle = String(D.subtitle || '');
    var coverUrl = toAbsoluteUrl(D.coverUrl);
    if (!force && isPlaying === lastPlayback.isPlaying && title === lastPlayback.title && subtitle === lastPlayback.subtitle && coverUrl === lastPlayback.coverUrl && Math.abs(position - (lastPlayback.pos || 0)) < 1.0) {
      return;
    }
    lastPlayback.isPlaying = isPlaying;
    lastPlayback.title = title;
    lastPlayback.subtitle = subtitle;
    lastPlayback.coverUrl = coverUrl;
    lastPlayback.pos = position;
    lastPlayback.dur = duration;
    tauriInvoke('update_playback_state', {
      isPlaying: isPlaying,
      title: title,
      subtitle: subtitle,
      coverUrl: coverUrl,
      position: position,
      duration: duration
    }).catch(function () {});
  }

  ['play', 'pause', 'ended', 'emptied'].forEach(function (evt) {
    document.addEventListener(
      evt,
      function () {
        syncPlayback(false);
      },
      true
    );
  });

  // Posición/duración para la barra de progreso del volante de medios.
  // Se envía ~1 vez por segundo con un comando ligero (no toca metadatos).
  function syncTimeline() {
    try {
      var video = document.getElementById('auris-shaka-video') || document.querySelector('video');
      if (!video) return;
      var dur = isFinite(video.duration) ? video.duration : 0;
      if (!(dur > 0)) return;
      var pos = isFinite(video.currentTime) ? video.currentTime : 0;
      tauriInvoke('update_playback_timeline', { position: pos, duration: dur }).catch(function () {});
    } catch (e) {}
  }
  setInterval(syncTimeline, 1000);

  // La Fase 4 (puente Dart) puede actualizar `__AURIS_DESKTOP__.title` y pedir
  // el reenvío del estado sin esperar a un evento del <video>.
  D.refreshPlaybackState = function () {
    syncPlayback(true);
  };

  // ---------- Actualizador automático ----------

  D.checkUpdate = function () {
    return tauriInvoke('check_update').then(function (info) {
      return info ? JSON.stringify(info) : '';
    });
  };

  D.downloadUpdate = function () {
    return tauriInvoke('download_update');
  };

  D.getUpdateProgress = function () {
    return tauriInvoke('get_update_progress').then(function (progress) {
      return JSON.stringify(progress);
    });
  };

  D.applyUpdate = function () {
    return tauriInvoke('apply_update');
  };

  // ---------- PiP nativo (Document Picture-in-Picture, sin recarga) ----------
  // La ventana la abre el navegador con `documentPictureInPicture` y el módulo
  // `auris_pip.js` mueve el MISMO <video> de la ventana principal: no se vuelve
  // a cargar el stream. Aquí solo se traduce la API a promesas para Dart.

  /**
   * Abre el PiP con el payload JSON que arma Flutter ({title, subtitle}).
   * Resuelve con `''` si abrió, o con el motivo del fallo para que Flutter lo
   * muestre al usuario (nada de errores silenciosos).
   */
  D.enterNativePip = function (payloadJson) {
    if (!window.AurisPip || typeof window.AurisPip.enter !== 'function') {
      return Promise.resolve('no se cargó auris_pip.js');
    }
    return Promise.resolve(window.AurisPip.enter(String(payloadJson || '{}')))
      .then(function (ok) {
        if (ok) return '';
        var reason =
          window.AurisPip.error && typeof window.AurisPip.error === 'function'
            ? window.AurisPip.error()
            : '';
        return reason || 'no se pudo abrir la ventana PiP';
      })
      .catch(function (err) {
        console.error('[auris-desktop] AurisPip.enter:', err);
        return String((err && err.message) || err);
      });
  };

  /** Cierra el PiP: 'expand' vuelve al reproductor completo, 'close' no. */
  D.exitNativePip = function (mode) {
    if (window.AurisPip && typeof window.AurisPip.exit === 'function') {
      try {
        window.AurisPip.exit(String(mode || 'expand'));
      } catch (e) {
        console.error('[auris-desktop] AurisPip.exit:', e);
      }
    }
    return Promise.resolve(true);
  };

  /** ¿Está abierta la ventana PiP? */
  D.isNativePipActive = function () {
    return Promise.resolve(!!(window.AurisPip && window.AurisPip.isOpen()));
  };

  /** Estado del PiP: `{open, expanded, position, duration, playing}`. */
  D.getNativePipResult = function () {
    var s =
      window.AurisPip && typeof window.AurisPip.status === 'function'
        ? window.AurisPip.status()
        : {};
    return Promise.resolve(JSON.stringify(s || {}));
  };

  // ---------- Login social ----------

  function isOauthAuthorize(u) {
    var host = u.hostname.toLowerCase();
    if (host === 'anilist.co' && u.pathname === '/api/v2/oauth/authorize') return true;
    if ((host === 'simkl.com' || host === 'www.simkl.com') && u.pathname === '/oauth/authorize') {
      return true;
    }
    return false;
  }

  function fakePopup() {
    return {
      closed: false,
      close: function () {
        this.closed = true;
      },
      focus: function () {},
      blur: function () {},
      postMessage: function () {}
    };
  }

  if (typeof window.open === 'function') {
    var origWindowOpen = window.open;
    window.open = function (url, target, features) {
      try {
        var u = new URL(String(url), location.href);
        if (isOauthAuthorize(u)) {
          u.searchParams.set('redirect_uri', OAUTH_REDIRECT_URI);
          tauriInvoke('open_oauth_popup', { url: u.toString() }).catch(function (err) {
            console.error('[auris-desktop] open_oauth_popup:', err);
          });
          return fakePopup();
        }
      } catch (e) {}
      return origWindowOpen.apply(window, arguments);
    };
  }

  // ---------- Eventos de Tauri (barra de tareas / bandeja / OAuth) ----------

  whenTauri(function (T) {
    if (!T.event || typeof T.event.listen !== 'function') return;

    T.event.listen('taskbar-media-action', function (event) {
      var action = event && event.payload;
      if (action === 'toggle_play') {
        var playing = false;
        try {
          if (window.AurisShaka && typeof window.AurisShaka.state === 'function') {
            playing = !!JSON.parse(window.AurisShaka.state()).playing;
          }
        } catch (e) {}
        try {
          if (window.AurisShaka) {
            if (playing) window.AurisShaka.pause();
            else window.AurisShaka.play();
          }
        } catch (e) {}
        syncPlayback(false);
      } else if (action === 'next' || action === 'prev') {
        var isNext = action === 'next';
        try {
          window.dispatchEvent(
            new KeyboardEvent('keydown', {
              key: isNext ? 'n' : 'p',
              code: isNext ? 'KeyN' : 'KeyP',
              bubbles: true,
              cancelable: true
            })
          );
        } catch (e) {}
      }
    });

    T.event.listen('oauth-callback-url', function (event) {
      var url = event && event.payload;
      if (!url) return;
      var detail = { type: 'authorization_response', response: String(url) };
      try {
        window.dispatchEvent(
          new MessageEvent('message', {
            data: detail,
            origin: location.origin,
            source: window
          })
        );
      } catch (e) {
        try {
          var ev = document.createEvent('MessageEvent');
          ev.initMessageEvent('message', false, false, detail, location.origin, '', window);
          window.dispatchEvent(ev);
        } catch (e2) {}
      }
    });
  });
})();
