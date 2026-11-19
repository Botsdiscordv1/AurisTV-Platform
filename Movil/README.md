# 🚀 AurisTV - Plataforma Multimedia Multiplataforma

AurisTV es una aplicación multimedia personal moderna y adaptativa, desarrollada en **Flutter**, diseñada para ofrecer una experiencia fluida y unificada en múltiples plataformas:
- 📱 **Móvil** (Android / iOS)
- 📺 **Android TV / Google TV** (Optimizado para control remoto)
- 💻 **Web & Desktop** (Navegadores y Windows)

---

## ✨ Características Principales

- **Motor de Reproducción Dual (Android):** Soporte configurable para dos motores de reproducción en Android: **MediaKit (MPV)** y **ExoPlayer (Media3)**, optimizado para reproducción fluida de streams HLS y DASH.
- **Reproductor Multimedia Avanzado:** Soporte para múltiples fuentes, subtítulos personalizados, gestos de volumen/brillo y reproducción en segundo plano (PIP).
- **Sistema de Casting Local y Remoto:** Transmisión fluida entre dispositivos, selector de dispositivos y control remoto virtual D-Pad.
- **Gestión Avanzada de Perfiles y Avatares:** Creación, edición y selección de perfiles de usuario con avatares personalizados.
- **Módulo de Deportes y Programación:** Guía de programación y eventos deportivos en vivo.
- **Actualizador In-App:** Sistema integrado para verificar, descargar e instalar actualizaciones automáticamente desde GitHub Releases.

---

## ⚙️ Configuración del Motor de Reproducción (Android)

Puedes alternar fácilmente entre los motores de reproducción en Android modificando un único parámetro en [lib/core/config/player_config.dart](file:///E:/AurisTV_plataformas/Movil/lib/core/config/player_config.dart):

```dart
// Cambia a 'exo' para Media3/ExoPlayer o a 'media_kit' para MPV
const String kSelectedPlayerEngine = 'exo';
```

---

## 🛠️ Tecnologías

- **Framework:** Flutter (Material Design 3)
- **Gestión de Estado:** Riverpod
- **Enrutamiento:** GoRouter
- **Reproductor:** MediaKit & ExoPlayer (Media3)
- **Persistencia:** Hive CE, Flutter Secure Storage
- **Backend / Auth:** Supabase

---

📥 *¡Disfruta de tu contenido favorito en cualquier pantalla con AurisTV!*
