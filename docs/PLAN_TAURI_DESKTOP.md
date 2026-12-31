# Plan de implementación: AurisTV Desktop (Windows) con Tauri v2 + Rust

Estado: Fases 0, 1, 1b, 2, 3 y 4 con commit. Fase 5 en progreso: CI de release actualizado a build web + Tauri y documentación actualizada (30 dic 2026).

## 1. Decisiones cerradas

| Tema | Decisión |
|------|----------|
| Ejecutable | Tauri v2 reemplaza al `.exe` actual de Flutter Windows. Se retira el wrapper `WindowsWebWrapper`. |
| Asset de release | Se mantiene `auristv-windows-x64.zip` (7 assets, sin cambiar nombres). |
| Proxy local | `127.0.0.1:0` (puerto libre), token aleatorio por ejecución, origen permitido restringido al de la app, allowlist de hosts, sin reenviar cookies del WebView, bloqueo de loopback/IP privadas salvo excepción explícita. |
| Tráfico por el proxy | API de los 3 dominios del backend (`anime`, `movies-series`, `kdramas`), SSE, manifiestos/segmentos/medios de pistas registradas y el intercambio de token de AniList (`/allorigins`, porque AllOrigins está caído y el endpoint no da CORS). Supabase, AniList GraphQL, Simkl, TMDB, weserv y los demás van directos. |
| Manifiestos | Se cargan con su URL original; la reescritura de peticiones se hace en la capa JS (XHR/fetch + envoltura de `AurisShaka.load`). En Rust no se reescriben cuerpos `.m3u8`/`.mpd`. |
| Frontend | Bundle local `Web_Desktop/build/web` con base `/` y sin service worker (`--pwa-strategy=none`). |
| Ventana | Cerrar = salir. Minimizar a bandeja es opcional desde el menú de bandeja. |
| Bandeja / barra de tareas | Crate `windows` directo (`ITaskbarList3`), 3 botones: Anterior, Play/Pausa y Siguiente. Tray con Mostrar/Ocultar, Play/Pausa y Salir. |
| DRM | Fuera de alcance: el proyecto no usa DRM (no hay Widevine/PlayReady ni licencias). |

### Principio de diseño: escritorio = WEB empaquetado + capa nativa

- La app WEB (Flutter Web + Shaka + hls.js) es la única fuente de la lógica, la UI, el reproductor y las correcciones. Todo el código de la app se edita en WEB.
- Tauri no es un fork: empaqueta `build/web` tal cual. Toda mejora o corrección que entre en WEB llega al escritorio al recompilar; no se copia ni se duplica código de la app.
- `src-tauri` solo aporta lo que el navegador no da en Windows: proxy local (red/CORS/SSE), ventana nativa, barra de tareas y bandeja.
- La capa de escritorio se inyecta en tiempo de ejecución (`auris_desktop.js` desde Rust). No se agrega lógica de Windows al código WEB.
- Cambios en código Dart de `Web_Desktop` solo si son imprescindibles (título de ventana y, si hace falta, atajos). Deben ser mínimos y genéricos: sin lógica de Windows ni del reproductor.
- Un arreglo de un bug de reproducción o de UI se hace en WEB, nunca en la capa de escritorio.

## 2. Punto de partida verificado

- El `.exe` actual es un runner Flutter Windows (`Web_Desktop/windows/`) que muestra `WindowsWebWrapper` (`lib/features/windows/presentation/windows_web_wrapper.dart`) cargando la URL remota `https://web-qqo.pages.dev/` en `webview_win_floating`.
- El runner C++ atiende `auristv/volume` (`WM_APPCOMMAND` de volumen) y registra el plugin `webview_win_floating`.
- El build web actual se compila con `--base-href /Web/` (Cloudflare). Para Tauri hay que recompilar con base `/`.
- Los 3 servidores del backend responden `Access-Control-Allow-Origin: https://auristv.dpdns.org` sin importar el `Origin` pedido (también en el preflight del SSE). Un origen local de Tauri queda bloqueado para **toda** la API, no solo para streams y SSE.
- Motor web: hls.js para HLS, Shaka para DASH/progresivo (`web/auris_shaka.js`, `lib/core/player/shaka_player_web.dart`). El SSE se consume con Dio (`getStream`, `Accept: text/event-stream`) a `/api/extract/stream`.
- No hay `document.title` dinámico ni `navigator.mediaSession` en el código actual.
- Atajos del reproductor (`clean_embedded_player.dart`): `K` play/pausa, `N` siguiente, `P` anterior, `I` mini player, `J/L` ±10 s.
- Máquina local: Flutter 3.44.8, Node 24, WebView2 159.0.4402.78, MSVC (VS Build Tools 2026 + Windows SDK 10.0.26100), Rust 1.101.0 `stable-x86_64-pc-windows-msvc` y Tauri CLI 2.13.1 (tauri 2.13.1).

## 2.1 Resultados verificados de Fase 0 (30 dic 2026)

- **Origen local:** con `useHttpsScheme: true` el origen real es `https://tauri.localhost` (medido en ejecución). Con el valor por defecto (`false`) sería `http://tauri.localhost`. Decisión: usar `https://tauri.localhost`.
- **API de Tauri 2.13.1 confirmada:** `WebviewWindowBuilder::use_https_scheme(true)` y `.initialization_script(impl Into<String>)` (el script corre al inicio del documento y ve `location.origin`). `app.withGlobalTauri: true` expone `window.__TAURI__` (`object`).
- **Ventanas desde Rust:** las ventanas declaradas en `app.windows` se crean antes del hook `setup` (no admiten script de inicio). Por eso la ventana principal y la de OAuth se crean en Rust con `WebviewWindowBuilder`.
- **Popups:** `window.open` está bloqueado por defecto (devuelve `null`). Con `onNewWindow: allowTauriWindow` el popup abre, pero en `http://tauri.localhost` (no hereda `useHttpsScheme`), es decir otro origen. Una ventana creada desde Rust con `use_https_scheme(true)` + `initialization_script` sí queda en `https://tauri.localhost` y tiene `window.__TAURI__`.
- **Sonda de hosts** (con `Origin: https://tauri.localhost`):

| Host | Respuesta | CORS / nota | Ruta |
|------|-----------|-------------|------|
| `anime` / `movies-series` / `kdramas.auristv.dpdns.org` | 200 | ACAO solo `https://auristv.dpdns.org` → bloqueado desde origen local | Proxy |
| `vrxuzquddfegpxjcffvf.supabase.co` | 000 | DNS no resuelve en esta red (fallo de red local, no de Tauri) | Directo cuando resuelva |
| `graphql.anilist.co` | 404 en raíz | ACAO `*` | Directo |
| `anilist.co/api/v2/oauth/authorize` | 302 a login | Acepta el `redirect_uri` en la entrada; validación real solo al iniciar sesión | Popup Tauri |
| `anilist.co/api/v2/oauth/token` | 401 `invalid_client` (código dummy) | Sin CORS (preflight 404) | Proxy |
| `simkl.com/oauth/authorize` | 403 (reto Cloudflare a curl) | Requiere navegador real | Popup Tauri |
| `api.simkl.com` (token y settings) | 302 / preflight 204 | ACAO `*` | Directo |
| `api.themoviedb.org` | 401 | ACAO `*` | Directo |
| `images.weserv.nl` | 200 | ACAO `*` | Directo |
| `api.github.com` | 200 | ACAO `*` | Directo |
| `api.allorigins.win` | 520 / timeout | Caído en la sonda | No usar; ver OAuth en sección 8 |

- **Login social, decisión:**
  - `redirect_uri` actual con origen local sería `https://tauri.localhost/auth.html`, que no es el dominio registrado en AniList/Simkl (el registrado es producción `https://auristv.dpdns.org/auth.html`). No se puede verificar el login real sin credenciales; se evita el riesgo.
  - En `auris_desktop.js` se parchea `window.open`: si la URL es de autorización OAuth, se cambia `redirect_uri` al dominio de producción registrado y se llama al comando `open_oauth_popup(url)`; se devuelve un objeto ventana simulado para que Dart registre su listener de `message`.
  - Rust abre la ventana `oauth` (Tauri, `use_https_scheme(true)`, script inyectado). Al navegar a `https://auristv.dpdns.org/auth.html?...` toma la URL, cierra el popup y emite `oauth-callback-url` a la ventana principal.
  - `auris_desktop.js` despacha en `window` un `MessageEvent` sintético `{ type: 'authorization_response', response: url }`; el listener actual de `auth_web_helper_web.dart` lo procesa igual que en web. Sin cambios en Dart.
  - Intercambio AniList: la web usa `api.allorigins.win` (hoy 520) porque el endpoint de token no da CORS. En escritorio, `auris_desktop.js` redirige esa llamada a un endpoint del proxy local que hace la petición directa y envuelve la respuesta como `{ contents: "<json>" }`. Simkl sigue directo.
  - Queda **pendiente una prueba de login real con cuentas de usuario** en la Fase 3/5 (AniList y Simkl).

## 3. Arquitectura objetivo

```text
┌──────────────────────────── Tauri v2 (AurisTV.exe) ───────────────────────────┐
│                                                                               │
│  WebView2 (origen https://tauri.localhost)                                    │
│   ├─ Flutter Web (build/web, base /)                                          │
│   ├─ Shaka + hls.js (sin cambios)                                             │
│   └─ auris_desktop.js (inyectado por Rust, sin editar index.html)             │
│        • reescribe XHR/fetch al proxy local                                   │
│        • registra hosts/cabeceras de cada pista                               │
│        • puentea eventos de usuario a comandos Tauri                          │
│                         │  HTTP/SO 127.0.0.1:<puerto> (token)                 │
│  Rust                                                                         │
│   ├─ Proxy axum (API backend, SSE, streams con Range)                         │
│   ├─ ITaskbarList3 (Anterior / Play-Pausa / Siguiente) + subtítulo de ventana │
│   ├─ System Tray (Mostrar/Ocultar, Play/Pausa, Salir)                         │
│   └─ Comandos: get_proxy_info, register_media_host, update_playback_state     │
└─────────────────────────────────┬─────────────────────────────────────────────┘
                                  │ cabeceras por host (Referer/UA registrados)
                                  ▼
             anime / movies-series / kdramas .auristv.dpdns.org
             + CDNs de video devueltos por los extractores
```

## 4. Qué se retira del `.exe` actual

Se hace después de que Tauri arranque (Fase 1b), para no quedarse sin escritorio si algo falla.

| Archivo / zona | Acción |
|----------------|--------|
| `Web_Desktop/windows/` (runner C++, CMake, runner, recursos, plugin registrant) | Borrar la carpeta completa. |
| `Web_Desktop/lib/features/windows/presentation/windows_web_wrapper.dart` | Borrar (junto con la carpeta `features/windows/`). |
| `Web_Desktop/lib/main.dart` | Quitar el import y la rama `!kIsWeb && defaultTargetPlatform == TargetPlatform.windows`; `MaterialApp.router` para todos. |
| `Web_Desktop/pubspec.yaml` | Quitar `webview_win_floating`. Mantener `media_kit`, `audio_service`, `flutter_appauth`, etc. (los usan rutas compartidas u otras plataformas). |
| `Web_Desktop/pubspec.lock` / `.flutter-plugins-dependencies` | Regenerar con `flutter pub get`. |
| `README.md`, `Core/README.md`, `guia.md` | Actualizar la línea de Windows: "Flutter web + Tauri". |
| `.github/workflows/release_all.yml` (`build-windows`) | Reemplazar por build web + Tauri (Fase 5). |

El canal `auristv/volume` del runner viejo desaparece. El volumen sigue en el `<video>` y en las teclas multimedia del sistema (ver Fase 4, opcional).

## 5. Estructura nueva

```text
Web_Desktop/
  src-tauri/
    Cargo.toml                 # dependencias y metadata
    build.rs                   # icono embebido del .exe
    tauri.conf.json
    capabilities/default.json  # permisos: core, event, window, tray
    icons/                     # iconos de la app + prev.ico, play.ico, pause.ico, next.ico
    src/
      main.rs                  # arranque: proxy -> estado -> ventana -> tray
      proxy.rs                 # servidor axum + reglas
      commands.rs              # get_proxy_info, register_media_host, update_playback_state
      taskbar.rs               # ITaskbarList3 (solo Windows)
      tray.rs                  # icono y menú de bandeja
      oauth.rs                 # ventana de login social + captura del callback
      state.rs                 # token, puerto, allowlist, estado de reproducción
    web/
      auris_desktop.js         # se inyecta con include_str!
```

## 6. Contrato del proxy local (`proxy.rs`)

- **Escucha:** `127.0.0.1:0`, solo IPv4 loopback. El puerto se guarda en estado.
- **Token:** 32 bytes aleatorios en hex por ejecución. Se exige en `?_t=<token>` o en cabecera `X-Auris-Token`. Cualquier petición sin token válido → `403` (incluye `OPTIONS`).
- **Origen:** `Access-Control-Allow-Origin` solo si `Origin` es el origen exacto de la app (`https://tauri.localhost` o el que quede confirmado en Fase 0). Nunca `*`. `Vary: Origin`. `Access-Control-Allow-Credentials` no se emite. `Access-Control-Allow-Headers` refleja los pedidos; métodos `GET, HEAD, POST, PUT, DELETE, OPTIONS`.
- **Ruta:** `/p/<scheme>/<host[:puerto]>/<ruta>?<query>`.
  - Ejemplo: `https://cdn.example/a/master.m3u8?k=1` → `http://127.0.0.1:PORT/p/https/cdn.example/a/master.m3u8?k=1&_t=TOKEN`.
  - El estilo de ruta conserva la resolución relativa de manifiestos (`seg.ts` sale como `/p/https/cdn.example/a/seg.ts`).
- **Allowlist:**
  - Fija: `anime.auristv.dpdns.org`, `movies-series.auristv.dpdns.org`, `kdramas.auristv.dpdns.org`.
  - Dinámica: hosts de pistas registrados con `register_media_host(url, headers)` (host + cabeceras por host).
  - Bloqueo: esquemas distintos de `http/https`, IP literales privadas/loopback/link-local y hosts que resuelvan a esas IP. Excepción de desarrollo declarada aparte para `localhost:3003` (sports), desactivada por defecto.
- **Cabeceras hacia arriba:**
  - Del cliente se reenvían las de extremo a extremo, excepto `host`, `origin`, `referer`, `cookie`, `connection`, `content-length`, `accept-encoding` y hop-by-hop.
  - Para hosts de medios se aplican las cabeceras registradas (Referer/User-Agent/Origin propias del CDN). Un `Referer` del navegador nunca se reenvía (sería `tauri.localhost`).
  - `User-Agent` por defecto: tipo Edge/Chrome de escritorio (no el de reqwest), configurable por host.
  - Redirecciones: seguir hasta 8; al cambiar de host se descartan las cabeceras inyectadas del host anterior salvo que el nuevo host tenga las suyas.
- **Respuestas:**
  - Copiar de extremo a extremo: `content-type`, `content-length`, `content-range`, `accept-ranges`, `content-disposition`, `cache-control`, `etag`, `last-modified`, `date`.
  - No descomprimir ni recomprimir (`identity`).
  - Rango: reenviar `Range` / `If-Range` y devolver `206` con `Content-Range` tal cual.
- **SSE:** si el `Content-Type` es `text/event-stream` o el cliente pide `Accept: text/event-stream`, la respuesta se reenvía como `Body::from_stream` sin buffers, sin `Content-Length`, con `Cache-Control: no-cache` y `X-Accel-Buffering: no`. Sin timeout de recepción total.
- **Cancelación:** al soltar el cliente la respuesta, se suelta la de reqwest y se cierra la conexión con el upstream.
- **Timeouts:** conexión 20 s; sin timeout total para streams/SSE. Cuerpo de peticiones no-stream limitado a 2 MB.
- **Errores:** `502`/`504` en JSON con cabeceras CORS. Los logs nunca incluyen el token.
- **CORS local y preflight:** el proxy responde `OPTIONS` por su cuenta sin salir a la red.

## 7. Comandos y eventos Tauri

- `get_proxy_info() -> { port: u16, token: String }` (respaldo; la vía principal es la inyección de `window.__AURIS_DESKTOP__`).
- `register_media_host(url: String, headers: Map<String, String>)`: añade host + cabeceras a la allowlist dinámica. Solo acepta `http/https`.
- `update_playback_state(is_playing: bool, title: String)`: actualiza icono Play/Pausa de la barra de tareas, título de ventana (`Titulo — AurisTV`, truncado a ~60 caracteres) y la etiqueta Play/Pausa del tray.
- Evento Rust → JS: `taskbar-media-action` con `"toggle_play" | "next" | "prev"` (también emitido por el tray).
- Configuración Tauri confirmada (2.13.1): `app.withGlobalTauri: true`, `frontendDist: "../build/web"`, sin `devUrl`, `security.csp: null`. La ventana principal se crea en Rust con `WebviewWindowBuilder::new(...).use_https_scheme(true).initialization_script(...)`; el script inyectado define `window.__AURIS_DESKTOP__` y carga `auris_desktop.js`.
- `open_oauth_popup(url)`: abre la ventana `oauth` con `use_https_scheme(true)` e `initialization_script`; al detectar navegación a `auth.html` emite `oauth-callback-url` y cierra la ventana.

## 8. Integración en la capa JS (`auris_desktop.js`)

Sin tocar `web/auris_shaka.js`, `shaka_player_web.dart` ni `web/index.html`.

1. **Arranque:** Rust inyecta antes de los scripts de la página: `window.__AURIS_DESKTOP__ = { port, token, origin }` y el contenido de `auris_desktop.js`.
2. **Reescritura de red:** parchear `XMLHttpRequest.prototype.open` y `window.fetch`.
   - Hosts del backend → siempre al proxy.
   - Hosts registrados como medios → al proxy con `_t`.
   - Resto → intacto.
   - Dio en web usa XHR, así que la API y el SSE pasan por el parche sin tocar Dart.
3. **Registro de pistas:** envolver `AurisShaka.load(url, headersJson, mimeType)` (sondeo corto hasta que exista, respaldo si no aparece): antes de llamar al `load` original, `invoke('register_media_host', ...)` con la URL y sus cabeceras. La promesa resultante se devuelve igual. Shaka y hls.js resuelven manifiestos, claves, init, audio y subtítulos como peticiones XHR/fetch absolutas, y el parche las manda al proxy.
4. **Estado de reproducción:** escuchar en captura eventos `play`, `pause`, `ended` del `<video>` (o `document`) y `AurisShaka.state()`; llamar `invoke('update_playback_state', { isPlaying, title })` cuando cambie.
   - `title`: `window.__AURIS_DESKTOP__.title` que actualiza el puente Dart (Fase 4); mientras no exista, `"AurisTV"`.
5. **Acciones de barra de tareas/tray:** `window.__TAURI__.event.listen('taskbar-media-action', ...)`:
   - `toggle_play` → según `AurisShaka.state().playing`, llamar `pause()` o `play()`.
   - `next` / `prev` → despachar `KeyboardEvent('keydown', { key:'n'|'p', code:'KeyN'|'KeyP', bubbles:true })` en `window` (usa los atajos existentes del reproductor). Si Flutter ignora eventos sintéticos, pasa al puente Dart (Fase 4).
6. **Media Session (opcional, Fase 4):** `navigator.mediaSession.metadata` y handlers para teclas multimedia del sistema/SMTC.
7. **OAuth y token de AniList:**
   - Parchear `window.open`: si la URL es de autorización de AniList o Simkl, reemplazar `redirect_uri` por `https://auristv.dpdns.org/auth.html`, invocar `open_oauth_popup(url)` y devolver un objeto simulado no nulo.
   - Escuchar el evento `oauth-callback-url` y despachar en `window` un `MessageEvent` con `{ type: 'authorization_response', response: url }`.
   - Interceptar la petición XHR a `https://api.allorigins.win/get?url=...` y enviarla al endpoint local `/allorigins?url=...` del proxy (respuesta con el mismo formato `{ contents }`).

## 9. Barra de tareas, bandeja y ventana (Windows)

- **Ventana:** `AurisTV`, 1280×720, mínima ~960×540, `decorations: true`, título inicial `AurisTV`. Cerrar = salir. Aceleración GPU de WebView2: por defecto, sin argumentos extra.
- **ITaskbarList3:**
  - Obtener el `HWND` de la ventana principal desde Rust y convertir el handle de Tauri.
  - Registrar `TaskbarButtonCreated` (subclass de ventana con `SetWindowSubclass`) y añadir los botones al recibirlo (cubre arranque y reinicio de Explorer).
  - Botones: id 1 Anterior, id 2 Play/Pausa, id 3 Siguiente; `HICON` desde `.ico` embebidos (`CreateIconFromResourceEx` o recurso).
  - `WM_COMMAND` de esos ids → emitir `taskbar-media-action`.
  - `update_playback_state` → `ThumbBarUpdateButtons` para cambiar el icono de Play/Pausa y tooltip.
  - La vista previa en vivo es la miniatura estándar de Windows; no requiere código.
- **Tray:**
  - Icono de la app; menú con `Mostrar/Ocultar AurisTV`, `Play/Pausa`, separador, `Salir`.
  - Clic izquierdo: mostrar/ocultar ventana.
  - `Play/Pausa` emite `taskbar-media-action: toggle_play`; etiqueta/estado se actualizan con `update_playback_state`.
  - Ocultar a bandeja solo desde el menú/tray; cerrar la ventana sale de la app.
- **Instancia única:** `tauri-plugin-single-instance` para evitar dos tray/proxy.

## 10. Flujo de arranque

1. `main` inicia tokio, genera token, arranca axum en `127.0.0.1:0` y obtiene el puerto.
2. Registra estado (puerto, token, allowlist, estado de reproducción).
3. Crea bandeja y ventana con el script inyectado.
4. Hook de barra de tareas en el hilo UI.
5. Al salir: se aborta el servidor y el proxy se apaga con el proceso.

## 11. Build y release

- **Local:**
  1. `cd Web_Desktop && flutter build web --release --base-href / --pwa-strategy=none`
  2. `cd src-tauri && cargo build --release` (o `cargo tauri build --no-bundle`), ejecutable en `src-tauri/target/release/`.
- **CI (`build-windows` en `.github/workflows/release_all.yml`):**
  - `windows-latest`, `dtolnay/rust-toolchain@stable` (x86_64-pc-windows-msvc) con caché de cargo.
  - `flutter build web --release --base-href / --pwa-strategy=none` en `Web_Desktop`.
  - Compilar `src-tauri` en release y comprimir el `.exe` (solo portable, sin instalador) como `auristv-windows-x64.zip`.
  - El job `release` no cambia: siguen siendo exactamente 7 assets con los mismos nombres.
- **Requisito en el usuario:** WebView2 Evergreen Runtime (viene en Windows 11; en Windows 10 puede faltar; se documenta como requisito).
- **Firma de código:** fuera de alcance. SmartScreen puede avisar con `.exe` sin firmar.
- `guia.md`: actualizar la descripción de Windows y la checklist; el nombre del asset no cambia.

## 12. Trabajo en paralelo con el ingeniero de WEB

Sí se puede empezar sin esperar a WEB. La integración se aísla fuera de los archivos de Shaka y de la lógica del reproductor:

| Zona | Lo toca AurisTV Desktop | Conflicto con WEB |
|------|-------------------------|-------------------|
| `Web_Desktop/src-tauri/**` (nuevo) | Sí | Ninguno |
| Proxy axum + pruebas propias | Sí | Ninguno |
| `auris_desktop.js` (nuevo) | Sí | Ninguno |
| `web/index.html`, `web/auris_shaka.js`, `shaka_player_web.dart` | No | Ninguno |
| `Core/packages/auris_core/**` | No | Ninguno |
| `Web_Desktop/lib/main.dart`, `Web_Desktop/pubspec.yaml` | Sí (retirar wrapper Windows; gancho mínimo del puente) | Bajo: cambios pequeños, rebase fácil |
| `.github/workflows/release_all.yml` | Sí (job `build-windows`) | Ninguno salvo que WEB también cambie el workflow |

**Contrato que debe mantenerse para que el aislamiento funcione:**
- `window.AurisShaka.load(url, headersJson, mimeType)` sigue existiendo con esa firma (la usa Dart hoy).
- El reproductor sigue cargando medios con XHR/fetch (Shaka y hls.js lo hacen).
- `auris_desktop.js` reescribe a nivel de red; no depende de la lógica interna de Shaka/hls.js ni de sus correcciones.

**Riesgo:** si WEB cambia la firma de `AurisShaka.load` o el motor de red, solo se ajusta el punto 3 de la sección 8. Se verifica contra el build WEB más reciente al integrar. Si un ajuste afecta el comportamiento de la app, se corrige en WEB; el escritorio solo adapta su capa inyectada.

**Orden recomendado:**
1. Empezar ya: Fase 0, Fase 1 (crear Tauri y arrancarlo), Fase 2 (proxy) y Fase 3 (JS de red) trabajan sobre archivos nuevos.
2. Fase 1b (borrar el `.exe` viejo) y Fase 4 (puente Dart de título/atajos) en un commit pequeño y aislado; si WEB toca `main.dart` o `pubspec.yaml`, se rebasa al final.
3. Fase 5 (verificación completa, reemplazo del CI y release) después de que WEB cierre su rama, compilando su build más reciente.

## 13. Fases, entregables y criterios de aceptación

### Fase 0 — Herramientas y auditoría (COMPLETADA)
- [x] Rust 1.101.0 `stable-x86_64-pc-windows-msvc` instalado (`%USERPROFILE%\.cargo\bin` añadido al PATH de usuario). Build Tools 2026 + Windows SDK 10.0.26100 ya presentes.
- [x] Tauri CLI 2.13.1 instalado (`cargo tauri --version`).
- [x] APIs confirmadas en ejecución: `use_https_scheme(true)` + `initialization_script(...)` + `withGlobalTauri: true`; origen `https://tauri.localhost`.
- [x] Sonda de hosts documentada (sección 2.1).
- [x] Decisión de login social y origen local (sección 2.1 y sección 8, punto 7). Pendiente prueba con cuentas reales.
- [x] Aceptación: tabla de hosts/cabeceras documentada y decisión de origen `https://tauri.localhost`.

### Fase 1 — Esqueleto Tauri (COMPLETADA, 30 dic 2026)
- [x] `Web_Desktop/src-tauri/` creado: `Cargo.toml`, `build.rs`, `tauri.conf.json` (`frontendDist: "../build/web"`, `withGlobalTauri: true`, `csp: null`, `bundle.active: false`), `capabilities/default.json`, `icons/icon.ico` (copiado del runner actual), `src/main.rs`.
- [x] Ventana principal en Rust: `AurisTV`, 1280×720 (mín. 960×540), `use_https_scheme(true)`, `initialization_script` que define `window.__AURIS_DESKTOP__ = { origin: location.origin }`, plugin `tauri-plugin-single-instance` (enfoca la ventana existente).
- [x] `Web_Desktop/.gitignore`: añadido `/src-tauri/target/` y `/src-tauri/gen/schemas/`.
- [x] Build web: `flutter build web --release --base-href / --pwa-strategy=none` → `<base href="/">`, `serviceWorkerVersion: null`, sin service worker activo.
- [x] Build Tauri debug (`cargo build`) y arranque verificado en ejecución (`https://tauri.localhost/inicio`, título `AurisTV`, `flutterView: true`, scripts solo desde `tauri.localhost`, `__TAURI__` y `__AURIS_DESKTOP__` presentes, `navigator.serviceWorker.controller` = ninguno). La UI de Flutter renderiza (captura revisada).
- [x] Rutas limpias: la carga inicial en `/inicio` resuelve a `index.html`.
- [ ] Pantalla completa del `<video>` y reproducción de stream directo: no verificables sin proxy (la API del backend rechaza el origen local por CORS). Pasa a Fase 3.
- **Nota de entorno de pruebas:** los `.exe` lanzados desde la terminal dentro de `E:\` corren aislados y no pueden escribir en `AppData` (error 5 / WebView2 `0x800700AA`). La misma `AurisTV.exe` copiada a `%TEMP%` arranca bien. Para probar desde terminal, copiar el `.exe` a `%TEMP%`; desde el Explorador no hay problema.
- **Nota Flutter web:** el build carga CanvasKit y fuentes desde `www.gstatic.com` / `fonts.gstatic.com` (requiere internet). Evaluar `--no-web-resources-cdn` en Fase 5 si se quiere arranque sin red.
- **Fase 1b (COMPLETADA, 30 dic 2026):** borrado `Web_Desktop/windows/` y `Web_Desktop/lib/features/windows/`; `main.dart` usa `MaterialApp.router` en todas las plataformas; quitado `webview_win_floating` de `pubspec.yaml` y `pubspec.lock` (regenerado con `flutter pub get`); README, Core/README y guia.md actualizados. `flutter analyze`: 0 errores (282 avisos previos: 91 warnings y 191 info; en `main.dart` solo el warning previo de `fallbackKey`). Pendiente de commit.

### Fase 2 — Proxy local en Rust (COMPLETADA, 30 dic 2026; sin commit)
- [x] `src-tauri/src/state.rs`: token de 32 bytes en hex por ejecución, puerto, allowlist fija (`anime`, `movies-series`, `kdramas` en puerto por defecto) y dinámica por `esquema://host[:puerto]` con cabeceras por host, excepción de desarrollo `http://localhost:3003` desactivada por defecto, estado de reproducción (título truncado a 60).
- [x] `src-tauri/src/proxy.rs`: axum 0.8 en `127.0.0.1:0`; token en `?_t=` o `X-Auris-Token` (constante en tiempo, obligatorio también en `OPTIONS`); CORS solo para `https://tauri.localhost` exacto (un solo `Origin`, `Vary: Origin`, sin `*` ni credenciales), `Access-Control-Expose-Headers` para rangos; preflight local 204 que refleja `Access-Control-Request-Headers`; ruta `/p/<scheme>/<host[:puerto]>/<ruta>` que quita `_t` de la query; bloqueo de IP privadas/loopback/link-local/CGNAT/documentación/reservadas/multicast (literal y por resolver DNS propio anti-rebinding); filtrado de cabeceras del cliente (sin `origin`, `referer`, `cookie`, `accept-encoding`, `x-auris-token` ni hop-by-hop); cabeceras inyectadas por host + User-Agent Edge/Chrome por defecto; `Accept-Encoding: identity`; `Range`/`If-Range` reenviados y `206`/`Content-Range` copiados; streaming sin buffers (`Body::from_stream`); SSE sin `Content-Length`, con `Cache-Control: no-cache` y `X-Accel-Buffering: no`; redirecciones hasta 8 (301/302/303 cambian POST a GET; al cambiar de host se descartan las cabeceras inyectadas del anterior y se aplican las del nuevo; `Authorization` se quita al salir del host original); cuerpo máximo 2 MB (rechazo temprano por `Content-Length` y límite al leer); timeouts de conexión 20 s; errores 502/504 en JSON con CORS; logs sin token.
- [x] `src-tauri/src/commands.rs`: `get_proxy_info`, `register_media_host`, `update_playback_state` (guarda estado; los efectos de barra de tareas/tray van en Fase 4).
- [x] `src-tauri/src/main.rs`: arranca el proxy en `setup`, inyecta `window.__AURIS_DESKTOP__ = { port, token, origin }`, registra los comandos y aborta el servidor al salir (`RunEvent::Exit`).
- [x] `cargo test`: 24 pruebas en verde (parseo de ruta/query/token, allowlist fija y dinámica, registro y saneo de cabeceras, excepción de desarrollo, IP bloqueadas, token inválido en query/header, preflight y origen, host fuera de allowlist, IP literal privada bloqueada, filtrado de cabeceras y UA por host, `Range`/`If-Range`/206, SSE sin buffering, redirecciones y cambio de cabeceras por host, límite de 8 redirecciones, cancelación que cierra el upstream, cuerpo > 2 MB).
- [x] Aceptación con la app real (copia en `%TEMP%`, puerto/token leídos por CDP de `window.__AURIS_DESKTOP__`): sin token → 403; host fuera de allowlist → 403 `host_not_allowed`; origen distinto → sin `Access-Control-Allow-Origin` (con `Vary: Origin`); origen app → ACAO exacto + expose-headers; preflight → 204 con métodos y cabeceras reflejadas; GET a la API del backend a través del proxy → llega la respuesta del backend; SSE real de `/api/extract/stream` (con `url`/`source` de prueba) → 200 `text/event-stream`, `cache-control: no-cache`, `x-accel-buffering: no`, sin `content-length`, evento SSE recibido; el token no aparece en los logs.
- [ ] Nota: la prueba de SSE real usó un `source` inexistente (`jkanime`), así que el backend devolvió un evento `done` con error; el transporte SSE y los encabezados sí quedaron verificados. El streaming de video real llega en Fase 3.
- **Decisión de diseño:** las redirecciones se siguen también hacia hosts públicos fuera de la allowlist (la allowlist filtra las peticiones entrantes del WebView; el bloqueo de IP privadas y el resolver DNS siguen activos en cada salto).

### Fase 3 — `auris_desktop.js` e integración de red (COMPLETADA, 30 dic 2026; sin commit)
- [x] `src-tauri/web/auris_desktop.js` inyectado con `include_str!` en el `initialization_script` de la ventana principal (después de `window.__AURIS_DESKTOP__`). Sin cambios en `auris_shaka.js`, `shaka_player_web.dart` ni `index.html`.
  - Reescritura de red en `XMLHttpRequest.open` y `window.fetch`: hosts del backend (`anime`, `movies-series`, `kdramas`) y hosts de medios registrados van a `http://127.0.0.1:<puerto>/p/<scheme>/<host[:puerto]>/<ruta>?...&_t=<token>`; URLs ya del proxy (resueltas por hls.js desde un manifiesto) reciben `_t` si falta; `api.allorigins.win/get?url=...` va a `/allorigins?url=...&_t=...`.
  - Shaka reproduce MP4 progresivo con `video.src = url` sin XHR/fetch: también se parchean `HTMLMediaElement.src` (setter) y `setAttribute('src', ...)` para reescribir solo URLs `http(s)` de hosts de medios registrados; las `blob:` de MSE no se tocan.
  - Registro de pistas: `Object.defineProperty(window, 'AurisShaka', {get,set})` envuelve el objeto en un `Proxy`; `load(url, headersJson, mimeType)` llama `register_media_host` (host + cabeceras) y espera la respuesta antes de llamar al `load` original.
  - Estado de reproducción: listeners en captura de `play`, `pause`, `ended`, `emptied` en `document`; `update_playback_state({ isPlaying, title })` solo cuando cambia. Título desde `__AURIS_DESKTOP__.title` (respaldo `AurisTV`). Se expone `__AURIS_DESKTOP__.refreshPlaybackState()` para el puente Dart de la Fase 4.
  - Acciones `taskbar-media-action`: `toggle_play` usa `AurisShaka.state().playing` y llama `pause()`/`play()`; `next`/`prev` despachan `KeyboardEvent` (`n`/`p`, `KeyN`/`KeyP`) en `window`.
  - Login social: `window.open` parcheado; para `anilist.co/api/v2/oauth/authorize` y `simkl.com/oauth/authorize` reemplaza `redirect_uri` por `https://auristv.dpdns.org/auth.html`, invoca `open_oauth_popup(url)` y devuelve un objeto ventana simulado. El evento `oauth-callback-url` se convierte en `MessageEvent` `{ type: 'authorization_response', response: url }` en `window`.
- [x] `src-tauri/src/oauth.rs` + comando `open_oauth_popup` (async: un comando síncrono que crea una ventana bloquea el hilo principal): abre la ventana `oauth` con `WebviewUrl::External` y `use_https_scheme(true)`; `on_navigation` detecta `https://auristv.dpdns.org/auth.html...`, emite `oauth-callback-url` a `main` y cierra la ventana.
- [x] Proxy: ruta `/allorigins?url=...` (token y CORS iguales al resto; solo GET/HEAD; destino permitido `anilist.co/api/v2/oauth/*`, `api.simkl.com/oauth/*`, `simkl.com/oauth/*`; bloqueo de IP privadas; cuerpo máximo 1 MB) que devuelve `{ "contents": "<cuerpo>" }`. 2 pruebas nuevas (`cargo test`: 26 en verde).
- [x] Verificación con la app real (CDP sobre la copia en `%TEMP%`):
  - `fetch`/XHR a `anime` y `movies-series` responden 200 a través del proxy; la propia app carga el catálogo real por el proxy (18 recursos `/p/https/.../api/...`).
  - `/allorigins`: responde 200 con `{ contents }`; con código dummy AniList devolvió `{"error":{"status":404,"messages":["API route not found."]}}` (el endpoint de token es POST; el flujo real se valida con login real en Fase 3/5).
  - HLS (hls.js) con `test-streams.mux.dev/x36xhzz`: manifiesto, variantes y segmentos `.ts` por el proxy; reproduce (`dur` 634.6 s, posición avanzando, sin error). Requiere el `<video>` montado en el DOM (`attach`), como en la pantalla de reproducción.
  - DASH (Shaka) con `shaka-demo-assets/angel-one/dash.mpd`: manifiesto, `.webm` de video/audio por el proxy con `206`; reproduce (60 s, 14 pistas, sin error).
  - MP4 progresivo (Shaka) con `interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4`: `206` por el proxy y reproduce (5.1 s). Los MP4 de `gtv-videos-bucket` dan 403 del propio Google, no es del proxy.
  - `window.open` de AniList: devuelve el objeto simulado y abre la ventana `oauth` real en `anilist.co/login` con `redirect_uri=https://auristv.dpdns.org/auth.html` (el login completo con cuentas reales sigue pendiente).
  - `oauth-callback-url` emitido desde la app -> `window` recibe `MessageEvent` `authorization_response|https://auristv.dpdns.org/auth.html?code=abc123`.
- **Pendiente:** prueba de login real con cuentas de AniList y Simkl (sin credenciales en este entorno).
- **Nota:** `next`/`prev` despachan `KeyboardEvent` sintéticos; se comprobará en la Fase 4/5 si el reproductor de Flutter los atiende (si no, va por el puente Dart).

### Fase 4 — Nativo Windows
- `ITaskbarList3` (3 botones, icono dinámico), tray, `update_playback_state` y título de ventana.
- Puente Dart minimo en archivo nuevo (`lib/core/desktop/desktop_bridge.dart` + gancho de una línea en `main.dart`) para título y, si hace falta, next/prev. Nada de Shaka.
- Aceptación: al pasar el ratón por el icono aparecen los 3 botones; Play/Pausa cambia el icono; Anterior/Siguiente cambian de episodio con los atajos existentes; el título de ventana refleja el contenido; el tray muestra/oculta, play/pausa y sale.

### Fase 5 — Release y verificación final
- [x] Reemplazar el job `build-windows` del CI por build web (`flutter build web --release --base-href / --pwa-strategy=none`) + Tauri (`cargo build --release`), comprimiendo `AurisTV.exe` como `auristv-windows-x64.zip`.
- [x] Actualizar `guia.md`, `README.md`, `Core/README.md`, `RELEASE_NOTES.md`.
- [ ] Prueba en máquina limpia: arranque, login, catálogo, HLS, MP4, DASH, SSE, barra de tareas, tray, salida y cierre del proceso.
- [ ] Verificar en CI (tag de prueba) los 7 assets con los nombres correctos.

## 14. Riesgos y pendientes de verificar

| Riesgo | Cómo se resuelve |
|--------|------------------|
| Rust/MSVC | Resuelto en Fase 0: Rust 1.101.0 MSVC + Tauri CLI 2.13.1 funcionando (prueba compilada y ejecutada). |
| Nombres exactos de APIs Tauri v2 | Resuelto en Fase 0: `initialization_script`, `use_https_scheme`, `withGlobalTauri`, origen `https://tauri.localhost`. Las ventanas se crean en Rust (las de config no admiten script de inicio). |
| Login social con origen `tauri.localhost` | Resuelto en diseño: popup propio de Tauri + `redirect_uri` de producción + `MessageEvent` sintético (sección 8, punto 7). Pendiente prueba real con cuentas en Fase 3/5. |
| AllOrigins caído (520) para el token de AniList | El proxy local hace el intercambio directo vía `/allorigins?url=...`; no depende de AllOrigins. |
| Supabase sin DNS en la red local de prueba | No es de Tauri; el tráfico va directo. Verificar en la red del usuario en Fase 5. |
| Rutas limpias (`/watch/...`) al recargar bajo protocolo Tauri | Verificar en Fase 1; si no hay fallback a `index.html`, usar handler propio o estrategia de URL con hash solo en Tauri. |
| Service worker con assets viejos | Compilar con `--pwa-strategy=none` para Tauri. |
| Eventos de teclado sintéticos ignorados por Flutter | Fase 4: si ocurre, el puente Dart llama a los callbacks del reproductor. |
| Cabeceras de CDN desconocidas | Se capturan de `AurisShaka.load` (las que ya calcula el extractor) y se aplican por host; ampliar allowlist con la sonda. |
| Servidor `sports` en `localhost:3003` | Excepción de desarrollo opt-in; en producción definir host. |
| SmartScreen con `.exe` sin firmar | Documentar; firma fuera de alcance. |

## 15. Criterios de aceptación finales

- [ ] La app arranca desde Tauri con el bundle local y sin usar la URL remota.
- [ ] API del backend, SSE y streams funcionan a través del proxy con token, allowlist y origen restringido.
- [ ] HLS (hls.js) y DASH/MP4 (Shaka) reproducen con manifiestos, claves, segmentos y subtítulos.
- [ ] SSE en tiempo real sin cortes.
- [ ] Título de ventana y botones Anterior / Play-Pausa / Siguiente en la miniatura de la barra de tareas.
- [ ] Tray con Mostrar/Ocultar, Play/Pausa y Salir; cerrar la ventana sale.
- [ ] El código del `.exe` viejo (runner C++, `WindowsWebWrapper`, `webview_win_floating`) ya no existe.
- [ ] CI produce `auristv-windows-x64.zip` y la release conserva exactamente 7 assets.
- [ ] `flutter analyze` sin errores nuevos en `Web_Desktop`; `cargo test` del proxy en verde.
