import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Posición capturada en el instante en que se cambia de servidor en el embed.
///
/// La navegación del watch no puede llevar la posición (su URL va firmada) y el
/// motor se pausa al navegar, así que el embed nuevo consume este valor una
/// sola vez al abrir el stream del servidor nuevo. `title`/`episode` evitan
/// aplicar una posición sobrante a otro contenido.
typedef ServerSwitchResume = ({String title, String episode, int positionMs});

final serverSwitchResumeProvider =
    StateProvider<ServerSwitchResume?>((ref) => null);
