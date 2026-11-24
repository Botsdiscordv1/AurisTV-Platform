import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../sources/lacancha_events_source.dart';
import '../models/content_sports.dart';

/// Instancia compartida de la fuente de eventos de lacancha.tv.
final lacanchaEventsSourceProvider = Provider<LacanchaEventsSource>(
  (ref) => LacanchaEventsSource(),
);

/// Catálogo de eventos en vivo con **TTL** y refresco explícito.
///
/// Antes era un `FutureProvider` que nadie invalidaba: los eventos quedaban
/// congelados durante toda la sesión (seguían los que ya habían acabado y no
/// aparecían los nuevos). Ahora el catálogo caduca a los [ttl] y las pantallas
/// piden [ensureFresh] al abrir la pestaña Live o [refresh] con pull-to-refresh.
class LiveCatalogNotifier extends AsyncNotifier<LacanchaLiveCatalog> {
  /// Caducidad del catálogo: los eventos cambian de estado cada pocos minutos.
  static const Duration ttl = Duration(seconds: 90);

  DateTime? _fetchedAt;

  @override
  Future<LacanchaLiveCatalog> build() => _load();

  Future<LacanchaLiveCatalog> _load() async {
    final catalog =
        await ref.read(lacanchaEventsSourceProvider).fetchLiveCatalog();
    _fetchedAt = DateTime.now();
    return catalog;
  }

  /// `true` si nunca se cargó o ya pasó el TTL.
  bool get isStale =>
      _fetchedAt == null || DateTime.now().difference(_fetchedAt!) > ttl;

  /// Recarga el catálogo manteniendo el anterior en pantalla mientras llega el
  /// nuevo, para que abrir Live no parpadee a vacío.
  Future<void> refresh() async {
    final previous = state.valueOrNull;
    if (previous != null && !state.isRefreshing) {
      state = const AsyncLoading<LacanchaLiveCatalog>().copyWithPrevious(
        AsyncData(previous),
      );
    }
    try {
      final next = await _load();
      state = AsyncData(next);
    } catch (error, stack) {
      state = previous != null
          ? AsyncData(previous)
          : AsyncError<LacanchaLiveCatalog>(error, stack);
    }
  }

  /// Refresca solo si caducó: punto de entrada al abrir la pestaña Live.
  Future<void> ensureFresh() async {
    if (isStale) await refresh();
  }
}

final liveCatalogProvider =
    AsyncNotifierProvider<LiveCatalogNotifier, LacanchaLiveCatalog>(
  LiveCatalogNotifier.new,
);

/// Lista simple de eventos (hero, filas y compatibilidad con lo anterior).
final lacanchaLiveEventsProvider =
    FutureProvider<List<ContentSports>>((ref) async {
  final catalog = await ref.watch(liveCatalogProvider.future);
  return catalog.events;
});

/// Estado del catálogo para los avisos de UI (incluye vacío / HTML cambiado).
final liveCatalogStatusProvider =
    Provider<LacanchaLiveCatalog?>((ref) {
  return ref.watch(liveCatalogProvider).valueOrNull;
});
