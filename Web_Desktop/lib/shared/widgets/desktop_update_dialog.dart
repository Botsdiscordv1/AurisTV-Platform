import 'dart:async';

import 'package:auris_core/auris_core.dart';
import 'package:flutter/material.dart';

import '../../core/desktop/desktop_bridge.dart';
import '../../core/router/app_router.dart';

/// Datos de una actualización disponible en GitHub Releases.
class DesktopUpdateInfo {
  final String version;
  final String currentVersion;
  final String notes;
  final String releaseUrl;
  final String assetName;
  final int assetSize;

  const DesktopUpdateInfo({
    required this.version,
    required this.currentVersion,
    required this.notes,
    required this.releaseUrl,
    required this.assetName,
    required this.assetSize,
  });

  factory DesktopUpdateInfo.fromJson(Map<String, dynamic> json) {
    return DesktopUpdateInfo(
      version: (json['version'] ?? '').toString(),
      currentVersion: (json['current_version'] ?? '').toString(),
      notes: (json['notes'] ?? '').toString().trim(),
      releaseUrl: (json['release_url'] ?? '').toString(),
      assetName: (json['asset_name'] ?? '').toString(),
      assetSize: (json['asset_size'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Comprueba actualizaciones al abrir la app (solo en el escritorio Tauri) y
/// muestra el diálogo para descargar e instalar el nuevo `.exe`.
class DesktopUpdateChecker extends StatefulWidget {
  final Widget child;

  const DesktopUpdateChecker({super.key, required this.child});

  @override
  State<DesktopUpdateChecker> createState() => _DesktopUpdateCheckerState();
}

class _DesktopUpdateCheckerState extends State<DesktopUpdateChecker> {
  static bool _checkedThisRun = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    if (_checkedThisRun || !DesktopBridge.isDesktop) return;
    _checkedThisRun = true;
    // Deja terminar el arranque antes de consultar la red.
    await Future.delayed(const Duration(seconds: 3));
    if (!mounted) return;
    final json = await DesktopBridge.checkUpdate();
    if (json == null || !mounted) return;
    final info = DesktopUpdateInfo.fromJson(json);
    if (info.version.isEmpty) return;
    final navContext = rootNavigatorKey.currentContext;
    if (navContext == null) return;
    showDialog<void>(
      context: navContext,
      barrierDismissible: false,
      builder: (_) => DesktopUpdateDialog(info: info),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Diálogo de actualización de escritorio: muestra las novedades, descarga el
/// `.exe` con progreso y reinicia la app para aplicar el cambio.
class DesktopUpdateDialog extends StatefulWidget {
  final DesktopUpdateInfo info;

  const DesktopUpdateDialog({super.key, required this.info});

  @override
  State<DesktopUpdateDialog> createState() => _DesktopUpdateDialogState();
}

enum _UpdatePhase { idle, downloading, ready, error }

class _DesktopUpdateDialogState extends State<DesktopUpdateDialog> {
  static const Color _brand = AurisPalette.brand;
  static const Color _surface = Color(0xFF1A1D24);

  _UpdatePhase _phase = _UpdatePhase.idle;
  String? _error;
  double _progress = 0;
  int _received = 0;
  int _total = 0;
  bool _applying = false;
  Timer? _poll;

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);

  Future<void> _startDownload() async {
    setState(() {
      _phase = _UpdatePhase.downloading;
      _error = null;
      _progress = 0;
      _received = 0;
      _total = widget.info.assetSize;
    });
    final ok = await DesktopBridge.downloadUpdate();
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _phase = _UpdatePhase.error;
        _error = 'No se pudo iniciar la descarga.';
      });
      return;
    }
    _poll?.cancel();
    _poll = Timer.periodic(
      const Duration(milliseconds: 300),
      (_) => _readProgress(),
    );
  }

  Future<void> _readProgress() async {
    final json = await DesktopBridge.getUpdateProgress();
    if (!mounted || json == null) return;
    final String state = (json['state'] ?? '').toString();
    final int received = (json['received'] as num?)?.toInt() ?? 0;
    int total = (json['total'] as num?)?.toInt() ?? 0;
    if (total <= 0) total = _total;

    if (state == 'downloading') {
      setState(() {
        _received = received;
        _total = total;
        _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
      });
    } else if (state == 'ready') {
      _poll?.cancel();
      setState(() {
        _phase = _UpdatePhase.ready;
        _progress = 1.0;
      });
      await _apply();
    } else if (state == 'error') {
      _poll?.cancel();
      setState(() {
        _phase = _UpdatePhase.error;
        _error = (json['error'] ?? 'No se pudo completar la descarga.')
            .toString();
      });
    }
  }

  Future<void> _apply() async {
    if (_applying) return;
    _applying = true;
    // Pequeña pausa para que se vea el estado "Reiniciando…".
    await Future.delayed(const Duration(milliseconds: 800));
    if (!mounted) return;
    final ok = await DesktopBridge.applyUpdate();
    if (!mounted) return;
    if (!ok) {
      _applying = false;
      setState(() {
        _phase = _UpdatePhase.error;
        _error = 'No se pudo iniciar la instalación.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: _surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      title: const Row(
        children: [
          Icon(Icons.system_update, color: _brand, size: 28),
          SizedBox(width: 12),
          Expanded(
            child: Text(
              '¡Nueva versión disponible!',
              style: TextStyle(color: Colors.white, fontSize: 18),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: _buildContent(),
          ),
        ),
      ),
      actions: _buildActions(),
    );
  }

  List<Widget> _buildContent() {
    switch (_phase) {
      case _UpdatePhase.downloading:
        final bool known = _total > 0;
        return [
          Text(
            'Descargando versión ${widget.info.version}…',
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 15,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 16),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              value: known && _progress > 0 ? _progress : null,
              minHeight: 8,
              backgroundColor: Colors.white.withValues(alpha: 0.1),
              valueColor: const AlwaysStoppedAnimation<Color>(_brand),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                known ? '${(_progress * 100).toStringAsFixed(0)} %' : '…',
                style: const TextStyle(color: Colors.white70, fontSize: 13),
              ),
              Text(
                known
                    ? '${_mb(_received)} / ${_mb(_total)} MB'
                    : '${_mb(_received)} MB',
                style: const TextStyle(color: Colors.white54, fontSize: 13),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text(
            'La app se reiniciará automáticamente al terminar la descarga.',
            style: TextStyle(color: Colors.white54, fontSize: 13),
          ),
        ];
      case _UpdatePhase.ready:
        return [
          const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.greenAccent, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Actualización descargada.',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            'Reiniciando AurisTV para instalar la nueva versión…',
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ];
      case _UpdatePhase.error:
        return [
          const Row(
            children: [
              Icon(Icons.error_outline, color: Colors.redAccent, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'No se pudo actualizar.',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _error ?? '',
            style: const TextStyle(color: Colors.white54, fontSize: 13),
          ),
        ];
      case _UpdatePhase.idle:
        return [
          Text(
            'Versión ${widget.info.version} disponible'
            '${widget.info.currentVersion.isNotEmpty ? ' (tienes la ${widget.info.currentVersion})' : ''}.',
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 15,
              color: Colors.white,
            ),
          ),
          if (widget.info.notes.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text(
              'Novedades:',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: Colors.grey,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(8),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: SingleChildScrollView(
                  child: SelectableText(
                    widget.info.notes,
                    style: const TextStyle(color: Colors.white70, fontSize: 13, height: 1.4),
                  ),
                ),
              ),
            ),
          ],
        ];
    }
  }

  List<Widget> _buildActions() {
    switch (_phase) {
      case _UpdatePhase.downloading:
      case _UpdatePhase.ready:
        return [
          TextButton(
            onPressed: null,
            child: Text(
              _phase == _UpdatePhase.ready ? 'Instalando…' : 'Descargando…',
              style: const TextStyle(color: Colors.white38),
            ),
          ),
        ];
      case _UpdatePhase.error:
        return [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cerrar', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton.icon(
            onPressed: _startDownload,
            icon: const Icon(Icons.refresh),
            label: const Text('Reintentar'),
            style: ElevatedButton.styleFrom(
              backgroundColor: _brand,
              foregroundColor: Colors.white,
            ),
          ),
        ];
      case _UpdatePhase.idle:
        return [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Más tarde', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton.icon(
            onPressed: _startDownload,
            icon: const Icon(Icons.download),
            label: const Text('Actualizar ahora'),
            style: ElevatedButton.styleFrom(
              backgroundColor: _brand,
              foregroundColor: Colors.white,
            ),
          ),
        ];
    }
  }
}
