<div align="center">

<img src="Movil/assets/icons/auris-tv-icon.png" width="120" height="120" alt="AurisTV Logo">

# AurisTV

### **Plataforma multimedia personal ultrarrápida, moderna y adaptativa.**

Construida con Flutter y Tauri (Rust), optimizada para Móvil, Android TV / Google TV, Web y Desktop sin comprometer rendimiento.

[![Release](https://img.shields.io/github/v/release/Botsdiscordv1/AurisTV-Platform?style=flat-square&color=ef7a1e)](https://github.com/Botsdiscordv1/AurisTV-Platform/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Botsdiscordv1/AurisTV-Platform/total?style=flat-square&color=blue)](https://github.com/Botsdiscordv1/AurisTV-Platform/releases/latest)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPLv3-blue.svg?style=flat-square)](https://github.com/Botsdiscordv1/AurisTV-Platform/blob/main/LICENSE)
[![Platform](https://img.shields.io/badge/Platform-Android%20%7C%20TV%20%7C%20Windows%20%7C%20Web-orange?style=flat-square)]()

[Descargar Releases](https://github.com/Botsdiscordv1/AurisTV-Platform/releases/latest) • [Características](#-características-principales) • [Capturas de Pantalla](#-capturas-de-pantalla-web--desktop) • [Tecnologías](#️-tecnologías-utilizadas)

</div>

---

## 🚀 Características Principales

- **Multiplataforma Nativa:** Experiencia unificada en **Móvil (Android/iOS)**, **Android TV / Google TV** (con navegación optimizada por control remoto D-Pad) y **Windows/Web** (potenciado con Tauri).
- **Reproductor Multimedia Avanzado (ExoPlayer & MediaKit):** Soporte para múltiples fuentes, subtítulos personalizados, gestos de volumen/brillo, boost de audio (*LoudnessEnhancer*) e iluminación ambiental cinemática.
- **Sistema de Casting Local y Remoto:** Transmisión fluida entre dispositivos, selector de dispositivos y control remoto virtual D-Pad.
- **Gestión Avanzada de Perfiles y Avatares:** Creación, edición y selección de perfiles de usuario con avatares personalizados.
- **Módulo de Deportes y Playlists M3U:** Guía de programación en vivo (`schedule_screen`), eventos deportivos en vivo y gestión de listas M3U personalizadas.
- **Sección de Openings, Endings (OP/ED) y Galería:** Explora temas musicales dedicados y galerías de imágenes/artwork de alta resolución de tus animes favoritos.
- **Actualizador In-App:** Sistema integrado para verificar, descargar e instalar actualizaciones automáticamente con APKs firmados de producción (`upload-keystore.jks`).

---

## 📸 Capturas de Pantalla (Web & Desktop)

<div align="center">

### 🖥️ Pantalla Principal (Home Anime)
<img src="docs/screenshots/home_anime.png" width="90%" alt="Home Anime">

### 🖥️ Pantalla de Detalles de Contenido
<img src="docs/screenshots/content_screen.png" width="90%" alt="Content Screen">

### 🎵 Sección de Openings y Endings (OP/ED)
<img src="docs/screenshots/anime_oped.png" width="90%" alt="Anime OP/ED">

### 🖼️ Galería de Imágenes & Artwork
<img src="docs/screenshots/anime_gallery.png" width="90%" alt="Anime Gallery">

### 🖥️ Reproducción con Trailer Activo
<img src="docs/screenshots/content_trailer.png" width="90%" alt="Content Trailer">

### 🖥️ Reproductor Multimedia (Player)
<img src="docs/screenshots/player.png" width="90%" alt="Player">

### 🖥️ Reproductor de Anime Dedicado
<img src="docs/screenshots/anime_player.png" width="90%" alt="Anime Player">

### 🖥️ Detalles de Película
<img src="docs/screenshots/movie_content.png" width="90%" alt="Movie Content">

### 🖥️ Reproductor de Película
<img src="docs/screenshots/movie_player.png" width="90%" alt="Movie Player">

</div>

---

## 🛠️ Tecnologías Utilizadas

- **Framework:** Flutter (Material Design 3)
- **Escritorio:** Tauri (Rust) + Web
- **Gestión de Estado:** Riverpod
- **Enrutamiento:** GoRouter
- **Reproductor:** ExoPlayer (Android) / MediaKit / Shaka Player
- **Persistencia:** Hive CE, Flutter Secure Storage
- **Backend & Auth:** Supabase

---

## 📦 Descarga e Instalación

Dirígete a la sección de [Releases](https://github.com/Botsdiscordv1/AurisTV-Platform/releases/latest) para descargar:
- **APKs de Móvil** (`app-mobile-app-*-release.apk`)
- **APKs de Android TV** (`app-tv-app-*-release.apk`)
- **Instalador de Windows Desktop** (`auristv-windows-x64.zip`)

---

## 📄 Licencia

This project is under the **GPL-3.0** license. See the [LICENSE](LICENSE) file for details.
