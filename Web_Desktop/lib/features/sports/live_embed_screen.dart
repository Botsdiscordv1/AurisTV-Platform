import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Reproductor **in-app** del embed de un evento Live en Web.
///
/// Antes el canal se abría en una pestaña nueva del navegador. En Web sí se
/// puede montar el embed en un `<iframe>`, así que el partido se ve dentro de
/// la app. En escritorio (Windows) no hay iframe: se ofrece el botón para
/// abrirlo fuera.
class LiveEmbedScreen extends StatelessWidget {
  const LiveEmbedScreen({
    super.key,
    required this.embedUrl,
    this.title,
  });

  final String embedUrl;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          title?.trim().isNotEmpty == true ? title! : 'Evento en vivo',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        actions: [
          IconButton(
            tooltip: 'Abrir en pestaña nueva',
            icon: const Icon(Icons.open_in_new),
            onPressed: () => _openExternal(context),
          ),
        ],
      ),
      body: kIsWeb ? _buildIframe() : _buildNoIframe(context),
    );
  }

  Widget _buildIframe() {
    return HtmlElementView.fromTagName(
      key: ValueKey('live-embed-$embedUrl'),
      tagName: 'iframe',
      onElementCreated: (Object element) {
        // ignore: avoid_dynamic_calls
        final dynamic el = element;
        // Sin `allow-popups` ni `allow-top-navigation`: el embed trae un
        // popunder que se dispara al tocar play y, sin sandbox, abriría el
        // anuncio encima del reproductor.
        el.setAttribute(
            'sandbox',
            'allow-scripts allow-same-origin allow-forms '
                'allow-presentation allow-orientation-lock');
        el.src = embedUrl;
        el.style.border = 'none';
        el.style.width = '100%';
        el.style.height = '100%';
        el.allow = 'autoplay; encrypted-media; picture-in-picture; fullscreen';
        el.allowFullscreen = true;
        // El embed valida el origen del que viene: se manda nuestro origen
        // (origin) para no romper la reproducción con un referrer vacío.
        el.setAttribute('referrerpolicy', 'origin');
      },
    );
  }

  Widget _buildNoIframe(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.open_in_browser, color: Colors.white70, size: 48),
            const SizedBox(height: 16),
            const Text(
              'En escritorio el embed se abre en el navegador.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70, fontSize: 14),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => _openExternal(context),
              child: const Text('Abrir evento'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openExternal(BuildContext context) async {
    final uri = Uri.tryParse(embedUrl);
    if (uri == null) return;
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No se pudo abrir el enlace')),
      );
    }
  }
}
