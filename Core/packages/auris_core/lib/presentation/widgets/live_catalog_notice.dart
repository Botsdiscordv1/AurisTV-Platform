import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/brand_colors.dart';
import '../../data/providers/lacancha_events_provider.dart';

/// Aviso de la categoría Live cuando el catálogo no trae eventos.
///
/// Compartido por Móvil, TV y Web: evita que un cambio de HTML en lacancha o un
/// bloqueo de DNS se vea como "no hay eventos" sin más. Sin eventos pero con
/// HTML correcto solo muestra una línea informativa; con error ofrece
/// "Reintentar", que invalida el catálogo (respeta vagamente el foco/TV porque
/// es un botón normal del árbol de foco de Flutter).
class LiveCatalogNotice extends ConsumerWidget {
  const LiveCatalogNotice({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
    this.compact = false,
  });

  final EdgeInsets padding;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(liveCatalogProvider);
    final catalog = async.valueOrNull;

    // Con eventos no hay nada que avisar; durante la primera carga, silencio.
    if (catalog == null) return const SizedBox.shrink();
    if (catalog.events.isNotEmpty) return const SizedBox.shrink();
    if (async.isLoading) return const SizedBox.shrink();

    final message = catalog.notice;
    if (message == null) return const SizedBox.shrink();

    final isProblem = catalog.isProblem;

    return Padding(
      padding: padding,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 12 : 16,
          vertical: compact ? 10 : 14,
        ),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A20),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          children: [
            Icon(
              isProblem ? Icons.wifi_off_rounded : Icons.info_outline_rounded,
              color: isProblem ? AurisPalette.brand : Colors.white54,
              size: compact ? 18 : 22,
            ),
            SizedBox(width: compact ? 10 : 14),
            Expanded(
              child: Text(
                message,
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: compact ? 12 : 13.5,
                  height: 1.35,
                ),
              ),
            ),
            if (isProblem) ...[
              const SizedBox(width: 12),
              TextButton(
                onPressed: () => ref.read(liveCatalogProvider.notifier).refresh(),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  minimumSize: Size(0, compact ? 32 : 38),
                ),
                child: Text(
                  'Reintentar',
                  style: TextStyle(
                    fontSize: compact ? 12 : 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
