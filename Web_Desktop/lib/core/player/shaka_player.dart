/// Motor de reproducción por plataforma.
///
/// En Web exporta el motor Shaka Player; en escritorio nativo exporta el stub
/// (media_kit sigue siendo el motor allí).
export 'shaka_player_stub.dart'
    if (dart.library.js_interop) 'shaka_player_web.dart';
