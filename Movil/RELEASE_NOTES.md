# 🚀 AurisTV v1.1.7 - Actualización Mayor & Release Oficial Multiplataforma

¡Nos complace anunciar el lanzamiento oficial de **AurisTV v1.1.7**! Esta versión incluye importantes mejoras en el motor de reproducción (ExoPlayer y MediaKit), iluminación ambiental cinemática, gestión de playlists M3U, control remoto D-Pad, sincronización con el nuevo README y compilación firmada con el keystore oficial de producción en todas las plataformas (**Móvil, Android TV y Web/Desktop**).

---

## ✨ Novedades y Características Principales

- **Integración de ExoPlayer Nativo & Iluminación Ambiental:**
  - Motor ExoPlayer optimizado en Android con soporte de superficies nativas (`SurfaceView`), boost de audio (`LoudnessEnhancer`) e iluminación ambiental cinemática (`cinematic_ambient_lighting`).
- **Gestión de Playlists M3U y Deportes en Vivo:**
  - Nuevas pantallas y parsers para listas M3U personalizadas y eventos deportivos en vivo (`schedule_screen`, `lacancha_events_source`).
- **Actualización de Documentación (`README.md`):**
  - Guía completa y actualizada de arquitectura, características, tecnologías y soporte multiplataforma.
- **Soporte Multiplataforma Sincronizado (`v1.1.7+18`):**
  - Versión unificada con versionCode `18` en Móvil, Android TV y Web/Desktop.

---

## 🛠️ Correcciones de Errores y Mejoras de Rendimiento

- **Estabilidad General:** Refinamientos en la gestión de estado con Riverpod, manejo de eventos de control remoto y transiciones de enrutamiento.
- **Empaquetado y Release:** Automatización limpia con `--split-per-abi`, `--dart-define=NATIVE_VIDEO_SURFACE=true` en Móvil y firma digital segura con el keystore oficial de producción (`upload-keystore.jks`).

---

📥 *¡Actualiza a la versión v1.1.7 para disfrutar de la experiencia multimedia definitiva con AurisTV!*
