import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:auris_core/auris_core.dart';
import '../../features/home/presentation/home_screen.dart';
import '../../features/content/presentation/content_screen.dart';
import '../../features/explore/presentation/explore_screen.dart';
import '../../features/library/presentation/library_screen.dart';
import '../../features/player/presentation/player_screen.dart';
import '../../features/schedule/presentation/schedule_screen.dart';
import '../../features/search/presentation/search_screen.dart';
import '../../features/settings/presentation/settings_screen.dart';
import '../../features/settings/presentation/playlists_screen.dart';
import '../../features/settings/presentation/playlist_channels_screen.dart';
import '../../features/auth/presentation/login_screen.dart';
import '../../features/auth/presentation/connections_screen.dart';
import '../../features/avatar/presentation/avatar_selector_screen.dart';
import '../../features/avatar/presentation/profile_selection_screen.dart';
import '../../features/avatar/presentation/profile_setup_screen.dart';
import '../../features/avatar/presentation/profile_add_screen.dart';
import '../../features/intro/presentation/splash_screen.dart';
import '../../features/profile/presentation/profile_screen.dart';
import '../../features/avatar/presentation/profile_edit_screen.dart';
import '../../shared/widgets/main_navigation_wrapper.dart';

/// Observador global para detectar cambios de ruta y gestionar estados de widgets (ej: trailers)
final RouteObserver<ModalRoute<void>> routeObserver = RouteObserver<ModalRoute<void>>();

/// Root navigator key. Se usa para mostrar el diálogo de confirmación de salida
/// cuando el usuario pulsa "atrás" del sistema y no queda nada que popear (raíz),
/// en lugar de permitir que el sistema cierre la app en TV.
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'root');

/// Dispatcher de "atrás" personalizado para TV.
///
/// Todo el back del sistema (botón ATRÁS del mando) pasa por aquí y ejecuta
/// [handleAppBack], la única lógica de retroceso de la app: pop respetando los
/// `PopScope` (cierran paneles/menús antes de salir), volver a Inicio desde
/// cualquier pestaña y, solo en Inicio, pedir confirmación para salir.
class AppBackButtonDispatcher extends RootBackButtonDispatcher {
  final GoRouter router;
  AppBackButtonDispatcher(this.router);

  @override
  Future<bool> invokeCallback(Future<bool> defaultValue) => handleAppBack(router);
}

/// Lógica única del botón "atrás" de la app.
///
/// El dispatcher del sistema y los manejadores de teclado del mando deben
/// llamar a esta función para que el botón ATRÁS del remoto se comporte
/// siempre igual, sea cual sea la pantalla o el widget con el foco.
Future<bool> handleAppBack(GoRouter router) async {
  final GoRouterDelegate delegate = router.routerDelegate;

  // 1) Hay una ruta por encima de la raíz (detalle, reproductor, diálogo...):
  //    pop normal. Los PopScope de la pantalla tienen prioridad: si tragan el
  //    back (p.ej. el reproductor cierra un panel), aquí termina el proceso.
  if (await delegate.popRoute()) return true;
  // Si había rutas pero no se pudo popear (p.ej. un `onExit` lo bloquea),
  // no forzamos la salida.
  if (router.canPop()) return true;

  // 2) Estamos en una pestaña raíz: su ruta no se puede popear, pero sí
  //    tiene PopScope (buscador de Home, menú de Perfil, desplegables...).
  //    Sin este paso esos overlays nunca recibirían el "atrás" y la acción
  //    dependería de qué widget tuviera el foco. Se lo preguntamos al
  //    navigator de la pestaña para que el overlay se cierre primero.
  if (await _popInShellRoutes(router)) return true;

  // 3) En una ruta intermedia (no Inicio ni Login) -> volver a Inicio o Login según sesión.
  final String top = delegate.currentConfiguration.uri.path;
  if (top != '/' && top != '/login') {
    final ctx = rootNavigatorKey.currentContext;
    bool hasSession = false;
    if (ctx != null && ctx.mounted) {
      try {
        final user = ProviderScope.containerOf(ctx).read(authProvider);
        hasSession = user != null && user.id != 'guest_user';
      } catch (_) {}
    }
    router.go(hasSession ? '/' : '/login');
    return true;
  }

  // 4) Estamos en Inicio: en lugar de dejar que el sistema cierre la app,
  // pedimos confirmación.
  final BuildContext? context = rootNavigatorKey.currentContext;
  if (context == null || !context.mounted) return false;

  final bool? shouldExit = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => const _ExitConfirmationDialog(),
  );

  if (shouldExit == true) {
    await SystemNavigator.pop();
  }
  // En cualquier caso, ya gestionamos el "atrás" (sin cierre accidental).
  return true;
}

/// Intenta popear la ruta activa de cada pestaña del shell (de la más
/// interna a la más externa). Devuelve `true` si algo la gestionó: que la
/// ruta se popeara o que su `PopScope` hubiera interceptado el back.
Future<bool> _popInShellRoutes(GoRouter router) async {
  final List<ShellRouteMatch> shells = <ShellRouteMatch>[];
  void collect(List<RouteMatchBase> matches) {
    for (final RouteMatchBase match in matches) {
      if (match is ShellRouteMatch) {
        shells.add(match);
        collect(match.matches);
      }
    }
  }

  collect(router.routerDelegate.currentConfiguration.matches);

  for (final ShellRouteMatch shell in shells.reversed) {
    final NavigatorState? navigator = shell.navigatorKey.currentState;
    if (navigator == null) continue;
    if (await navigator.maybePop()) return true;
  }
  return false;
}

class _ExitConfirmationDialog extends StatelessWidget {
  const _ExitConfirmationDialog();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF1A1A1D),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Text(
        '¿Salir de AurisTV?',
        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
      ),
      content: const Text(
        'Pulsa atrás o CANCELAR para volver. Elige SALIR para cerrar la aplicación.',
        style: TextStyle(color: Colors.white70),
      ),
      actions: [
        TvDialogAction(
          label: 'CANCELAR',
          color: Colors.white70,
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        TvDialogAction(
          label: 'SALIR',
          color: AurisPalette.brand,
          bold: true,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
  }
}

final GoRouter appRouter = GoRouter(
  initialLocation: '/splash',
  observers: [routeObserver],
  navigatorKey: rootNavigatorKey,
  routes: [
    // Intro / Splash
    GoRoute(
      path: '/splash',
      builder: (context, state) => const SplashScreen(),
    ),
    // Rutas con Navegación Inferior Persistente (Shell)
    StatefulShellRoute.indexedStack(
      builder: (context, state, navigationShell) {
        return MainNavigationWrapper(navigationShell: navigationShell);
      },
      branches: [
        // Rama 0: Inicio
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => const HomeScreen(),
            ),
          ],
        ),
        // Rama 1: Búsqueda
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/search',
              builder: (context, state) => const SearchScreen(),
            ),
          ],
        ),
        // Rama 2: Explorar
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/explore',
              builder: (context, state) => const ExploreScreen(),
            ),
          ],
        ),
        // Rama 3: Perfil
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/profile',
              builder: (context, state) => const ProfileScreen(),
            ),
          ],
        ),
      ],
    ),

    // Rutas fuera del Shell (Full screen)
    GoRoute(
      path: '/settings',
      builder: (context, state) => const SettingsScreen(),
      routes: [
        GoRoute(
          path: 'library',
          builder: (context, state) => const LibraryScreen(),
        ),
        GoRoute(
          path: 'avatar',
          builder: (context, state) {
            final profileId = state.uri.queryParameters['profileId'];
            return AvatarSelectorScreen(profileId: profileId);
          },
        ),
        GoRoute(
          path: 'listas',
          builder: (context, state) => const PlaylistsScreen(),
          routes: [
            GoRoute(
              path: ':playlistId',
              builder: (context, state) => PlaylistChannelsScreen(
                playlistId: state.pathParameters['playlistId']!,
              ),
            ),
          ],
        ),
      ],
    ),
    GoRoute(
      path: '/select-profile',
      builder: (context, state) => const ProfileSelectionScreen(),
    ),
    GoRoute(
      path: '/add-profile',
      builder: (context, state) => const ProfileAddScreen(),
    ),
    GoRoute(
      path: '/edit-profile/:profileId',
      builder: (context, state) {
        final profileId = state.pathParameters['profileId']!;
        return ProfileEditScreen(profileId: profileId);
      },
    ),
    GoRoute(
      path: '/profile-setup',
      builder: (context, state) => const ProfileSetupScreen(),
    ),
    GoRoute(
      path: '/login',
      builder: (context, state) => const LoginScreen(),
    ),
    GoRoute(
      path: '/connections',
      builder: (context, state) => const ConnectionsScreen(),
    ),
    GoRoute(
      path: '/schedule',
      builder: (context, state) => const ScheduleScreen(),
    ),
    GoRoute(
      path: '/content/:title',
      builder: (context, state) {
        final title = state.pathParameters['title']!;
        final source = state.uri.queryParameters['source'] ?? '';
        final url = state.uri.queryParameters['url'] ?? '';
        final quality = state.uri.queryParameters['quality'];
        final type = state.uri.queryParameters['type'];
        final metadataTitle = state.uri.queryParameters['metadataTitle'];
        final banner = state.uri.queryParameters['banner'];
        final category = state.uri.queryParameters['category'] ?? 'all';
        final year = int.tryParse(state.uri.queryParameters['year'] ?? '');
        final season = int.tryParse(state.uri.queryParameters['season'] ?? '');
        final kind = state.uri.queryParameters['kind'];
        final totalSeasons =
            int.tryParse(state.uri.queryParameters['totalSeasons'] ?? '');
        final sectionId = state.uri.queryParameters['sectionId'];
        final extraResult =
            state.extra is SearchResult ? state.extra as SearchResult : null;
        return ContentScreen(
          title: title,
          source: source,
          url: url,
          quality: quality,
          type: type,
          metadataTitle: metadataTitle,
          banner: banner,
          category: category,
          year: year,
          season: season,
          kind: kind,
          totalSeasons: totalSeasons,
          sectionId: sectionId,
          result: extraResult,
        );
      },
    ),
    GoRoute(
      path: '/player/:contentId',
      pageBuilder: (context, state) {
        final contentId = state.pathParameters['contentId']!;
        final sourceUrl = state.uri.queryParameters['url'] ?? '';
        final source = state.uri.queryParameters['source'] ?? '';
        final episode = state.uri.queryParameters['episode'];
        final seasonStr = state.uri.queryParameters['season'];
        final season = (seasonStr != null && seasonStr.isNotEmpty) ? int.tryParse(seasonStr) : null;
        final serverName = state.uri.queryParameters['serverName'];
        final startPosition = int.tryParse(state.uri.queryParameters['startPosition'] ?? '');
        final category = state.uri.queryParameters['category'];
        final totalEpisodes = int.tryParse(state.uri.queryParameters['totalEpisodes'] ?? '');
        
        // Metadata para "Continuar Viendo"
        final title = state.uri.queryParameters['title'];
        final metadataTitle = state.uri.queryParameters['metadataTitle'];
        final episodeTitle = state.uri.queryParameters['episodeTitle'];
        final posterUrl = state.uri.queryParameters['posterUrl'];
        final bannerUrl = state.uri.queryParameters['bannerUrl'];
        final logoUrl = state.uri.queryParameters['logoUrl'];
        // Kind/year para historial fiel (ver Movil).
        final kind = state.uri.queryParameters['kind'];
        final year = int.tryParse(state.uri.queryParameters['year'] ?? '');
        
        final video720 = state.uri.queryParameters['video720'];
        final video1080 = state.uri.queryParameters['video1080'];
        final skipResume = state.uri.queryParameters['skipResume'] == '1';
        // Directo (lista M3U): sin historial de "Continuar viendo".
        final isLive = state.uri.queryParameters['isLive'] == '1';
        // Variantes del directo ya extraídas por el resolvedor (lacancha) y si
        // su playlist permite retroceder (DVR).
        final liveVariants = <QualityOption>[];
        final variantsRaw = state.uri.queryParameters['variants'];
        if (variantsRaw != null && variantsRaw.isNotEmpty) {
          try {
            final decoded = jsonDecode(variantsRaw);
            if (decoded is List) {
              for (final item in decoded) {
                if (item is! Map) continue;
                final String url = item['url']?.toString() ?? '';
                final String label = item['label']?.toString() ?? '';
                if (url.isEmpty || label.isEmpty) continue;
                liveVariants.add(QualityOption(
                  key: item['key']?.toString() ?? label,
                  label: label,
                  url: url,
                  height: int.tryParse(item['height']?.toString() ?? ''),
                  bandwidth: int.tryParse(item['bandwidth']?.toString() ?? ''),
                ));
              }
            }
          } catch (_) {}
        }
        final liveCanSeek = state.uri.queryParameters['seekable'] == '1';
        // Sesión de cast espejo: la TV reproduce para el emisor y no debe
        // escribir historial (ver PlayerScreen.isCastMirror).
        final isCastMirror = state.uri.queryParameters['cast'] == '1';

        // Cabeceras HTTP del stream (Referer/UA) serializadas como JSON string
        // por el canal de cast (open_media con stream ya resuelto).
        Map<String, String>? initialHeaders;
        final headersRaw = state.uri.queryParameters['headers'];
        if (headersRaw != null && headersRaw.isNotEmpty) {
          try {
            final decoded = jsonDecode(headersRaw);
            if (decoded is Map) {
              initialHeaders = decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
            }
          } catch (_) {}
        }
        
        // El player abre con fondo negro puro, sin transición de fade/zoom que
        // deje ver la pantalla anterior durante unos frames.
        return NoTransitionPage<void>(
          key: state.pageKey,
          child: PlayerScreen(
          contentId: contentId,
          sourceUrl: sourceUrl,
          source: source,
          episode: episode,
          season: season,
          serverName: serverName,
          startPosition: startPosition,
          category: category,
          totalEpisodes: totalEpisodes,
          title: title,
          metadataTitle: metadataTitle,
          episodeTitle: episodeTitle,
          posterUrl: posterUrl,
          bannerUrl: bannerUrl,
          logoUrl: logoUrl,
          video720: video720,
          video1080: video1080,
          skipResume: skipResume,
          isLive: isLive,
          liveVariants: liveVariants,
          liveCanSeek: liveCanSeek,
          kind: kind,
          year: year,
          initialHeaders: initialHeaders,
          isCastMirror: isCastMirror,
          ),
        );
      },
    ),
  ],
);
