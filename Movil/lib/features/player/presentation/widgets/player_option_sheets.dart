import 'package:flutter/material.dart';
import 'package:auris_core/auris_core.dart';

/// Entrada de una hoja de selección del reproductor.
///
/// Las hojas del embed reutilizan la misma tarjeta (`AurisOptionCard`) y el
/// mismo contenedor oscuro que los paneles de `player_screen`, para que la UI
/// de calidad/audio/subtítulos/servidores/episodios sea idéntica en ambos
/// caminos (embed y fullscreen en sitio).
class PlayerSheetOption {
  const PlayerSheetOption({
    required this.title,
    required this.onTap,
    this.subtitle,
    this.icon,
    this.isCurrent = false,
    this.isAvailable = true,
  });

  final String title;
  final String? subtitle;
  final String? icon;
  final bool isCurrent;
  final bool isAvailable;
  final VoidCallback onTap;
}

class PlayerSheets {
  PlayerSheets._();

  /// Hoja inferior con una lista de opciones (una sola selección).
  static Future<void> show(
    BuildContext context, {
    required String title,
    required List<PlayerSheetOption> options,
    PlayerSheetOption? leading,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) {
        Widget tile(PlayerSheetOption option) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: AurisOptionCard(
              title: option.title,
              subtitle: option.subtitle ?? '',
              icon: option.icon,
              isCurrent: option.isCurrent,
              isAvailable: option.isAvailable,
              onTap: () {
                if (!option.isAvailable) return;
                Navigator.of(sheetContext).pop();
                option.onTap();
              },
            ),
          );
        }

        return ClipRRect(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          child: Container(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetContext).size.height * 0.75,
            ),
            decoration: const BoxDecoration(color: Color(0xE61C1C1C)),
            child: SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 10),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      children: [
                        if (leading != null) tile(leading),
                        ...options.map(tile),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
