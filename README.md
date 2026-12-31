# 🚀 AurisTV - Ecosistema Multimedia Multiplataforma

Este repositorio contiene el ecosistema completo de **AurisTV**, organizado bajo una arquitectura de **Monorepo**. Esta estructura separa la lógica de negocio central (Core) de las implementaciones visuales para cada factor de forma y dispositivo, permitiendo una máxima reutilización de código y mantenimiento modular.

---

## 🏗️ Arquitectura del Ecosistema

El proyecto está dividido en los siguientes módulos y directorios principales:

*   **`Core/`**: El cerebro del sistema. Contiene `auris_core` con modelos de datos, servicios de API (Supabase, Dio), persistencia local (Hive CE) y lógica compartida.
*   **`Movil/`**: Aplicación Flutter optimizada para smartphones y tablets (Android / iOS). Incluye soporte para **motor de reproducción dual** (`media_kit` / MPV y `ExoPlayer` / Media3), casting, perfiles de usuario, deportes y actualizador in-app.
*   **`TV/`**: Versión específica optimizada para Android TV / Google TV, diseñada para navegación por control remoto (D-Pad).
*   **`Web_Desktop/`**: Implementación optimizada para navegadores web. En Windows se empaqueta como app de escritorio con Flutter web + Tauri (portable, requiere WebView2 Evergreen Runtime).
*   **`AurisSDK/`**: Utilidades y SDK compartido para la integración de plataformas.
*   **`Document/` & `docs/`**: Documentación técnica del proyecto.

---

## 📁 Estructura General del Monorepo

```text
E:/AurisTV_plataformas/
├── Core/
│   └── packages/
│       └── auris_core/            # Lógica central del sistema
├── Movil/                         # App Flutter Móvil (Android/iOS) - Motor Dual (MediaKit/ExoPlayer)
├── TV/                            # App Flutter para Android TV
├── Web_Desktop/                   # App Flutter para Web y Desktop (Windows: Flutter web + Tauri)
├── AurisSDK/                      # SDK y utilidades de integración
├── Document/                      # Documentación y guías
└── README.md                      # Esta guía general
```

---

## ⚙️ Destacados Recientes (Módulo Móvil)

- **Motor de Reproducción Dual:** Configuración sencilla en [Movil/lib/core/config/player_config.dart](file:///E:/AurisTV_plataformas/Movil/lib/core/config/player_config.dart) para alternar entre **ExoPlayer (Media3)** y **MediaKit (MPV)** mediante la constante `kSelectedPlayerEngine`.
- **Casting y Control Remoto:** Integración completa con Chromecast y control remoto virtual D-Pad.
- **Gestión de Perfiles y Avatares:** Catálogo dinámico de avatares y perfiles personalizados.

---

## 🚀 Guía de Desarrollo

### Requisitos
*   Flutter SDK (v3.3.0 o superior)
*   Dart SDK (v3.3.0 o superior)

### Inicialización y Dependencias
Para cada submódulo (`Movil`, `TV`, `Web_Desktop`), asegúrate de resolver las dependencias locales y remotas:

```bash
cd Movil
flutter pub get
```

### Ejecutar la Versión Móvil
```bash
cd Movil
flutter run -d <device-id>
```

---

## 🌐 Despliegue (Cloudflare Pages)

Este repositorio está configurado para desplegarse automáticamente en **Cloudflare Pages**. 

**Configuración de Build en Cloudflare:**
- **Root directory:** `/`
- **Build command:** `cd Web_Desktop && flutter build web --release --base-href /Web/`
- **Build output directory:** `/Web_Desktop/build/web`

---

## ⚠️ Nota para usuarios de Windows (SmartScreen)

Al descargar e iniciar la aplicación de escritorio en Windows por primera vez, es posible que aparezca una ventana azul de **Windows SmartScreen** indicando que la aplicación es de un *"Editor desconocido"*. Esto ocurre porque se trata de una aplicación comunitaria y abierta de código libre (sin firmar digitalmente con certificados comerciales de pago).

Para iniciar la aplicación con total tranquilidad:
1. Haz clic en el enlace **"Más información"** que aparece en el cuadro de advertencia.
2. Haz clic en el botón **"Ejecutar de todas formas"**.

---
© 2026 AurisTV - Multimedia Personal


---

