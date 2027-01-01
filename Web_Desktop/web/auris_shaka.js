/*
 * AurisTV — puente entre Flutter Web y Shaka Player.
 *
 * Shaka gestiona un único <video> (el motor es uno por sesión). Flutter
 * registra un `HtmlElementView` que devuelve un host; aquí se crea/reengancha
 * el <video> dentro de ese host. Cuando el widget se desmonta (mini player,
 * cambio de ruta), el elemento sale del DOM pero el reproductor sigue vivo:
 * al volver a montar, `attach()` lo reengancha sin recrear el motor ni perder
 * la posición.
 *
 * Toda la API es síncrona salvo `load()` (Promise) y `state()` devuelve un
 * JSON que Dart sondea a 4 Hz para alimentar los streams del player.
 *
 * HLS va con hls.js (monta los init fMP4/AV1 que Shaka rechaza con 3014);
 * DASH y progresivo van con Shaka. Si hls.js no está o falla, se reintenta el
 * mismo stream con Shaka, así el motor nunca deja el reproductor en negro.
 */
(function () {
  'use strict';

  var player = null;
  var video = null;
  var lastError = '';
  var desiredRate = 1;
  // Ajustes que deben sobrevivir a la recreación del <video>.
  var desiredVolume = 1;
  var desiredMuted = false;
  var hostId = '';
  var attachTimer = null;
  // `true` mientras el <video> vive en la ventana PiP (Document PiP): el
  // elemento está en OTRO documento y no debe reengancharse al host de Flutter.
  var pipMode = false;
  // Respaldo HLS: hls.js cuando Shaka no puede con el contenido.
  var hls = null;
  var hlsMode = false;
  // El usuario eligió pista de subtítulos o los apagó: hls.js no debe volver
  // a activarlos por su cuenta al llegar las pistas del manifiesto.
  var textUserSelected = false;
  // Shaka llegó a cargar medio en el elemento actual (obliga a estrenar uno
  // limpio antes de montar hls.js).
  var shakaLoaded = false;
  var lastLoad = null;

  function ensureVideo() {
    if (video) return video;
    video = document.createElement('video');
    video.id = 'auris-shaka-video';
    video.setAttribute('playsinline', '');
    video.setAttribute('crossorigin', 'anonymous');
    video.preload = 'auto';
    // `pointer-events:none`: el <video> es DOM por encima del lienzo de
    // Flutter y, si se queda los punteros, el clic nunca llega al
    // GestureDetector del embed (play/pause al pulsar el vídeo). El elemento
    // no tiene controles nativos ni handlers propios, así que no pierde nada.
    video.style.cssText =
      'width:100%;height:100%;object-fit:contain;background:#000;display:block;pointer-events:none;';
    video.volume = desiredVolume;
    video.muted = desiredMuted;
    // Shaka recrea el pipeline al cambiar de pista/calidad y el navegador
    // devuelve playbackRate a 1: se reaplica la velocidad elegida.
    video.addEventListener('playing', function () {
      if (desiredRate && video.playbackRate !== desiredRate) {
        video.playbackRate = desiredRate;
      }
    });
    video.addEventListener('error', function () {
      if (video && video.error) {
        lastError = 'video-error-' + video.error.code;
      }
    });
    // hls.js marca sus pistas de subtítulos como `showing` al crearlas, aunque
    // `subtitleDisplay` esté en false. Apagarlas al `addtrack` es determinista
    // y evita perseguirlas con temporizadores después del manifiesto.
    video.textTracks.addEventListener('addtrack', function (event) {
      if (textUserSelected) return;
      try {
        if (hls && hls.subtitleTrack >= 0) hls.subtitleTrack = -1;
      } catch (e) {}
      if (event && event.track && event.track.mode !== 'disabled') {
        event.track.mode = 'hidden';
      }
      hideNativeTextTracks();
    });
    return video;
  }

  function tracksJson() {
    if (!player) return [];
    var out = [];
    try {
      var audio = player.getAudioTracks() || [];
      for (var i = 0; i < audio.length; i++) {
        var a = audio[i];
        out.push({
          type: 'audio',
          index: i,
          id: a.id == null ? String(i) : String(a.id),
          label: a.label || '',
          language: a.language || '',
          selected: !!a.active
        });
      }
      var text = player.getTextTracks() || [];
      for (var j = 0; j < text.length; j++) {
        var t = text[j];
        out.push({
          type: 'subtitle',
          index: j,
          id: t.id == null ? String(j) : String(t.id),
          label: t.label || '',
          language: t.language || '',
          selected: !!t.active
        });
      }
    } catch (e) {}
    return out;
  }

  function bufferedEnd() {
    try {
      if (!video || !video.buffered || video.buffered.length === 0) return 0;
      return video.buffered.end(video.buffered.length - 1);
    } catch (e) {
      return 0;
    }
  }

  /**
   * Busca el host de Flutter atravesando shadow roots.
   *
   * Las plataformas views de Flutter viven dentro del shadow DOM de
   * `<flt-glass-pane>`, así que `document.getElementById` no las encuentra.
   */
  function findHost(id) {
    if (!id) return null;
    var found = null;
    function search(root) {
      if (found || !root || !root.querySelector) return;
      var direct = root.getElementById ? root.getElementById(id) : null;
      if (!direct) direct = root.querySelector('[id="' + id + '"]');
      if (direct) {
        found = direct;
        return;
      }
      var all = root.querySelectorAll('*');
      for (var i = 0; i < all.length; i++) {
        if (all[i].shadowRoot) search(all[i].shadowRoot);
        if (found) return;
      }
    }
    search(document);
    return found;
  }

  /** Mueve el <video> al host actual de Flutter (si ya existe). */
  function attachVideoToHost() {
    // En PiP el <video> está en la ventana flotante: moverlo a medias rompería
    // la reproducción que continúa allí sin recarga.
    if (pipMode) return false;
    var host = findHost(hostId);
    if (!host) return false;
    var v = ensureVideo();
    if (v.parentNode !== host) host.appendChild(v);
    return true;
  }

  /**
   * Reintenta enganchar el vídeo hasta que Flutter inserte el host.
   *
   * El primer `attach()` llega durante el arranque del watch, antes de que el
   * motor de Flutter inserte `<flt-platform-view>` en el DOM; sin este sondeo
   * el <video> se quedaba suelto y el reproductor en negro.
   */
  function watchAttach() {
    if (pipMode) return;
    if (attachTimer) return;
    var tries = 0;
    attachTimer = setInterval(function () {
      tries++;
      if (attachVideoToHost() || tries >= 100) {
        clearInterval(attachTimer);
        attachTimer = null;
      }
    }, 100);
  }

  /** Crea el reproductor de Shaka sobre el <video> (idempotente). */
  function ensurePlayer() {
    ensureVideo();
    if (!attachVideoToHost()) watchAttach();
    if (player) return true;
    if (!window.shaka || !window.shaka.Player) return false;
    try {
      player = new window.shaka.Player(video);
      player.addEventListener('error', function (event) {
        var detail = event && event.detail ? event.detail : event;
        lastError = String((detail && detail.message) || detail || 'shaka-error');
      });
      return true;
    } catch (e) {
      lastError = 'player-init: ' + e;
      return false;
    }
  }

  /** ¿La fuente es una playlist HLS? (mirando también el `url=` de los proxies). */
  function isHlsSource(url, mimeType) {
    if (!url) return false;
    if (mimeType && /mpegurl/i.test(mimeType)) return true;
    var target = url;
    try {
      var nested = new URL(url, location.href).searchParams.get('url');
      if (nested) target = nested;
    } catch (e) {}
    return /\.m3u8(\?|$)/i.test(target) || /\.m3u8/i.test(url);
  }

  function hasHeaders(headers) {
    if (!headers) return false;
    for (var key in headers) {
      if (Object.prototype.hasOwnProperty.call(headers, key)) return true;
    }
    return false;
  }

  function applyHeaders(xhr, headers) {
    for (var key in headers) {
      if (!Object.prototype.hasOwnProperty.call(headers, key)) continue;
      try {
        xhr.setRequestHeader(key, headers[key]);
      } catch (e) {}
    }
  }

  function destroyHls() {
    if (hls) {
      try {
        hls.destroy();
      } catch (e) {}
      hls = null;
    }
  }

  /** Carga un HLS con hls.js (respaldo cuando Shaka no puede con el stream). */
  function loadWithHls(url, headers) {
    if (!window.Hls || !window.Hls.isSupported()) {
      return Promise.reject(new Error('hls-not-supported'));
    }
    // La posición se captura ANTES de tocar nada: destruir el motor anterior
    // (o `video.load()`) deja el elemento a 0 y el cambio de pista perdía el
    // punto donde estaba el usuario.
    var startPosition = video && isFinite(video.currentTime) ? video.currentTime : 0;
    // Shaka y hls.js no pueden compartir el mismo <video>: se libera Shaka y,
    // si alguna vez se creó un Player sobre el elemento, se estrena uno limpio.
    // Basta con haberlo instanciado (aunque no cargara medio) para que el
    // elemento quede ligado a un MediaSource cerrado: hls.js se engancha y no
    // recibe ni un byte. Comprobado con el mismo stream y la misma
    // configuración: en un elemento nuevo reproduce, en ese no.
    var hadMedia = !!player || shakaLoaded;
    try {
      if (player) player.destroy();
    } catch (e) {}
    player = null;
    shakaLoaded = false;
    destroyHls();
    if (hadMedia && video) {
      var host = findHost(hostId);
      if (video.parentNode) video.parentNode.removeChild(video);
      video = null;
      var fresh = ensureVideo();
      if (host) host.appendChild(fresh);
      // El host puede estar remontándose (mini ↔ watch): sin reintento el
      // <video> nuevo se quedaba suelto y el player en negro.
      else watchAttach();
    }
    hlsMode = true;
    lastError = '';
    // Restos de un MediaSource cerrado impedirían montar el de hls.js.
    try {
      if (video) {
        video.removeAttribute('src');
        video.load();
      }
    } catch (e) {}
    textUserSelected = false;
    hls = new window.Hls({
      enableWorker: true,
      // Como con Shaka: los subtítulos del stream no se pintan hasta que el
      // usuario los elige (hls.js los deja activos por defecto).
      subtitleDisplay: false,
      // Un `currentTime = X` antes de que exista ese rango bufferizado no se
      // respeta (el elemento lo limita a 0 y el cambio de pista volvía al
      // principio): el punto de arranque se le da a hls.js al cargar.
      startPosition: startPosition > 0.5 ? startPosition : -1,
      xhrSetup: hasHeaders(headers)
        ? function (xhr) {
            applyHeaders(xhr, headers);
          }
        : undefined
    });
    return new Promise(function (resolve, reject) {
      var settled = false;
      hls.on(window.Hls.Events.ERROR, function (event, data) {
        if (!data || !data.fatal) return;
        lastError = 'hls: ' + data.type + '/' + data.details;
        if (!settled) {
          settled = true;
          reject(new Error(lastError));
        }
      });
      hls.on(window.Hls.Events.MANIFEST_PARSED, function () {
        // Ningún subtítulo se enciende hasta que el usuario elija uno.
        disableHlsText();
        if (video) video.play().catch(function () {});
        if (!settled) {
          settled = true;
          resolve(null);
        }
      });
      hls.on(window.Hls.Events.SUBTITLE_TRACKS_UPDATED, disableHlsText);
      try {
        if (video) hls.attachMedia(video);
      } catch (e) {}
      hls.loadSource(url);
    });
  }

  /** Carga un stream con Shaka (DASH, progresivo y HLS sin hls.js). */
  function loadWithShaka(url, headers, mimeType) {
    hlsMode = false;
    destroyHls();
    if (!ensurePlayer()) return Promise.reject(new Error('shaka-not-ready'));
    try {
      var net = player.getNetworkingEngine();
      if (net) {
        net.clearAllRequestFilters();
        if (hasHeaders(headers)) {
          net.registerRequestFilter(function (type, request) {
            for (var key in headers) {
              if (Object.prototype.hasOwnProperty.call(headers, key)) {
                request.headers[key] = headers[key];
              }
            }
          });
        }
      }
    } catch (e) {}
    try {
      if (video) {
        video.removeAttribute('src');
        video.load();
      }
    } catch (e) {}
    return player
      .load(url, null, mimeType || null)
      .then(function () {
        shakaLoaded = true;
        // Autoplay: si el navegador lo bloquea se queda pausado y el usuario
        // reanuda con el botón de la UI.
        return video ? video.play().catch(function () {}) : null;
      })
      .catch(function (error) {
        lastError = String((error && error.message) || error || 'load-error');
        throw error;
      });
  }

  /** Pistas de audio/subtítulo que expone hls.js (mismo formato que Shaka). */
  /** Oculta las pistas de texto nativas del <video> (hls.js las deja en
   *  `showing` al llegar el manifiesto, ignorando `subtitleDisplay: false`). */
  function hideNativeTextTracks() {
    try {
      if (!video || !video.textTracks) return;
      var tracks = video.textTracks;
      for (var i = 0; i < tracks.length; i++) {
        if (tracks[i].mode === 'showing') tracks[i].mode = 'hidden';
      }
    } catch (e) {}
  }

  /** Apaga los subtítulos del HLS mientras el usuario no elija una pista. */
  function disableHlsText() {
    try {
      if (!textUserSelected && hls && hls.subtitleTrack !== -1) {
        hls.subtitleTrack = -1;
      }
    } catch (e) {}
    hideNativeTextTracks();
  }

  function hlsTracksJson() {
    var out = [];
    if (!hls) return out;
    try {
      var audio = hls.audioTracks || [];
      for (var i = 0; i < audio.length; i++) {
        var a = audio[i];
        out.push({
          type: 'audio',
          index: i,
          id: String(a.id == null ? i : a.id),
          label: a.name || '',
          language: a.lang || '',
          selected: hls.audioTrack === i
        });
      }
      var subs = hls.subtitleTracks || [];
      for (var j = 0; j < subs.length; j++) {
        var s = subs[j];
        out.push({
          type: 'subtitle',
          index: j,
          id: String(s.id == null ? j : s.id),
          label: s.name || '',
          language: s.lang || '',
          selected: textUserSelected && hls.subtitleTrack === j
        });
      }
    } catch (e) {}
    return out;
  }

  function isBuffering() {
    try {
      if (player && typeof player.isBuffering === 'function') {
        return !!player.isBuffering();
      }
    } catch (e) {}
    if (!video) return true;
    return video.readyState < 3 && !video.paused;
  }

  window.AurisShaka = {
    /** ¿Soporta el navegador MSE/EME para Shaka? */
    isSupported: function () {
      try {
        if (
          window.shaka &&
          window.shaka.Player &&
          window.shaka.Player.isBrowserSupported()
        ) {
          return true;
        }
      } catch (e) {}
      try {
        return !!(window.Hls && window.Hls.isSupported());
      } catch (e) {
        return false;
      }
    },

    /** Reengancha (o crea) el <video> dentro del host de Flutter. */
    attach: function (id) {
      hostId = id || '';
      ensureVideo();
      var attached = attachVideoToHost();
      // No se crea el Player de Shaka aquí: instanciarlo sobre el <video> lo
      // deja inutilizable para hls.js (habría que recrear el elemento en cada
      // primer HLS). El motor se crea al cargar, con el tipo ya conocido.
      if (!attached) watchAttach();
      return attached;
    },

    /** Referencia viva al <video> (la usa AurisPip para el PiP sin recarga). */
    getVideo: function () {
      return video;
    },

    /**
     * Marca que el <video> vive en la ventana PiP: mientras esté activo,
     * `attach()`/`watchAttach()` no lo arrastran de vuelta al host.
     */
    setPipMode: function (on) {
      pipMode = !!on;
    },

    /**
     * Reengancha el <video> al host de Flutter sin recargar nada. Devuelve
     * `true` si el host existía y el elemento ya está allí. Lo usa AurisPip
     * al cerrar el PiP (el binder de Flutter también lo llama al montar).
     */
    reattach: function () {
      return attachVideoToHost();
    },

    /** Carga un stream (HLS/DASH/progresivo). `headersJson` es un objeto JSON. */
    load: function (url, headersJson, mimeType) {
      // Puede pedirse el stream antes de que el widget de vídeo monte su host:
      // el <video> se crea suelto y se reengancha al host cuando aparezca.
      attachVideoToHost();
      var headers = {};
      try {
        headers = JSON.parse(headersJson || '{}') || {};
      } catch (e) {}
      lastLoad = { url: url, headers: headers, mimeType: mimeType || '' };
      lastError = '';
      // HLS en Web va directo a hls.js: es el motor que monta los init fMP4/
      // AV1 que Shaka rechaza (3014), sin pagar primero esa descarga fallida.
      var canHls = false;
      try {
        canHls = !!(window.Hls && window.Hls.isSupported());
      } catch (e) {}
      if (canHls && isHlsSource(url, mimeType)) {
        return loadWithHls(url, headers).catch(function () {
          // hls.js no pudo con este stream: se reintenta con Shaka.
          lastError = '';
          return loadWithShaka(url, headers, mimeType);
        });
      }
      return loadWithShaka(url, headers, mimeType);
    },

    play: function () {
      if (video) video.play().catch(function () {});
    },

    pause: function () {
      if (video) video.pause();
    },

    seek: function (seconds) {
      var target = Number(seconds) || 0;
      // Con hls.js (respaldo de HLS) `player` es null y el seek va directo al
      // elemento; si no, J/L y ±10 s se descartaban en silencio.
      if (hlsMode || !player) {
        if (!video) return;
        try {
          video.currentTime = target;
        } catch (e) {}
        return;
      }
      try {
        var result = player.seek(target, true);
        if (result && result.catch) result.catch(function () {});
      } catch (e) {
        if (video) video.currentTime = target;
      }
    },

    /** Volumen del medio en 0..1. */
    setVolume: function (value) {
      desiredVolume = Math.max(0, Math.min(1, Number(value) || 0));
      desiredMuted = desiredVolume === 0;
      if (!video) return;
      video.volume = desiredVolume;
      video.muted = desiredMuted;
    },

    setRate: function (rate) {
      desiredRate = Number(rate) || 1;
      if (video) video.playbackRate = desiredRate;
    },

    selectAudioTrack: function (index) {
      if (hlsMode) {
        try {
          hls.audioTrack = index;
        } catch (e) {}
        return;
      }
      try {
        var audio = player.getAudioTracks();
        if (audio && audio[index]) player.selectAudioTrack(audio[index]);
      } catch (e) {}
    },

    selectTextTrack: function (index) {
      if (hlsMode) {
        try {
          textUserSelected = true;
          hls.subtitleDisplay = true;
          hls.subtitleTrack = index;
        } catch (e) {}
        return;
      }
      try {
        var text = player.getTextTracks();
        if (text && text[index]) {
          player.selectTextTrack(text[index]);
          player.setTextTrackVisibility(true);
        }
      } catch (e) {}
    },

    disableTextTracks: function () {
      if (hlsMode) {
        try {
          textUserSelected = true;
          hls.subtitleTrack = -1;
        } catch (e) {}
        hideNativeTextTracks();
        return;
      }
      try {
        player.setTextTrackVisibility(false);
      } catch (e) {}
    },

    /** Instantánea del estado para el sondeo de Dart. */
    state: function () {
      var duration = 0;
      var position = 0;
      var width = 0;
      var height = 0;
      if (video) {
        duration = isFinite(video.duration) ? video.duration : 0;
        position = video.currentTime || 0;
        width = video.videoWidth || 0;
        height = video.videoHeight || 0;
      }
      var live = false;
      if (hlsMode && hls) {
        try {
          let details = hls.levels && hls.levels[hls.currentLevel >= 0 ? hls.currentLevel : 0];
          live = !!(details && details.details && details.details.live);
        } catch (e) {}
      } else {
        try {
          live = player ? !!player.isLive() : false;
        } catch (e) {}
      }
      return JSON.stringify({
        pos: position,
        dur: duration,
        buf: bufferedEnd(),
        playing: !!(video && !video.paused && !video.ended),
        buffering: isBuffering(),
        completed: duration > 0 && position >= duration - 0.5,
        w: width,
        h: height,
        rate: video ? video.playbackRate : 1,
        volume: video ? video.volume * 100 : 100,
        live: live,
        error: lastError,
        tracks: hlsMode ? hlsTracksJson() : tracksJson()
      });
    },

    dispose: function () {
      try {
        if (player) player.destroy();
      } catch (e) {}
      player = null;
      destroyHls();
      hlsMode = false;
      shakaLoaded = false;
      lastLoad = null;
      lastError = '';
      hostId = '';
      if (attachTimer) {
        clearInterval(attachTimer);
        attachTimer = null;
      }
      if (video && video.parentNode) video.parentNode.removeChild(video);
      video = null;
    }
  };
})();
