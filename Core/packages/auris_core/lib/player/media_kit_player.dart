import 'dart:async';

import 'package:media_kit/media_kit.dart';

import 'auris_player.dart';

/// Adaptador que expone la interfaz [AurisPlayer] usando el motor [media_kit]
/// (mpv). Es el motor de Android, iOS, macOS, Windows y Linux.
///
/// En Web ya no se usa: allí el motor es `ShakaPlayer` (ver auris_player_factory
/// y el paquete web de la app).
class MediaKitPlayer implements AurisPlayer {
  MediaKitPlayer({this.bufferSizeBytes = 32 << 20}) {
    _player = Player(
      configuration: PlayerConfiguration(bufferSize: bufferSizeBytes),
    );
    _bindStreams();
  }

  /// Tamaño del buffer de demuxer en bytes.
  final int bufferSizeBytes;

  late final Player _player;

  /// Motor subyacente de media_kit. Lo usan las superficies nativas
  /// (`VideoController`, `TextureView`, `NativeVideoSurfaceBinder`).
  Player get player => _player;

  @override
  final AurisPlayerStreams streams = AurisPlayerStreams();

  AurisPlayerState _state = const AurisPlayerState();

  bool _isDisposed = false;

  final List<StreamSubscription<dynamic>> _subs = <StreamSubscription<dynamic>>[];

  @override
  AurisPlayerState get state {
    if (_isDisposed) return _state;
    final s = _player.state;
    final position = s.position;
    final duration = s.duration;
    _state = AurisPlayerState(
      position: position,
      duration: duration,
      buffer: s.buffer,
      playing: s.playing,
      buffering: s.buffering,
      completed: duration > Duration.zero &&
          position >= duration - const Duration(milliseconds: 500),
      width: s.width ?? 0,
      height: s.height ?? 0,
      rate: s.rate,
      volume: s.volume,
      cueText: '',
      tracks: _mapTracks(),
    );
    return _state;
  }

  /// Traduce las pistas de media_kit al contrato del motor. El `index` es la
  /// posición dentro de la lista de su tipo, que es lo que recibe
  /// `selectAudioTrack` / `selectTextTrack`.
  List<AurisPlayerTrack> _mapTracks() {
    final Tracks t = _player.state.tracks;
    final AudioTrack currentAudio = _player.state.track.audio;
    final SubtitleTrack currentText = _player.state.track.subtitle;
    final List<AurisPlayerTrack> out = <AurisPlayerTrack>[];
    for (int i = 0; i < t.audio.length; i++) {
      final AudioTrack a = t.audio[i];
      out.add(AurisPlayerTrack(
        type: 'audio',
        groupId: 0,
        index: i,
        selected: currentAudio.id == a.id,
        language: a.language ?? '',
        label: a.title ?? '',
        codec: a.codec ?? '',
        channels: 2,
        bitrate: 0,
        width: 0,
        height: 0,
        id: a.id,
      ));
    }
    for (int i = 0; i < t.subtitle.length; i++) {
      final SubtitleTrack st = t.subtitle[i];
      out.add(AurisPlayerTrack(
        type: 'subtitle',
        groupId: 0,
        index: i,
        selected: currentText.id == st.id,
        language: st.language ?? '',
        label: st.title ?? '',
        codec: '',
        channels: 0,
        bitrate: 0,
        width: 0,
        height: 0,
        id: st.id,
      ));
    }
    return out;
  }

  void _bindStreams() {
    void add<T>(Stream<T> source, void Function(T) sink) {
      _subs.add(source.listen(sink));
    }

    add<Duration>(_player.stream.position, streams.emitPosition);
    add<Duration>(_player.stream.duration, streams.emitDuration);
    add<Duration>(_player.stream.buffer, streams.emitBuffer);
    add<bool>(_player.stream.playing, streams.emitPlaying);
    add<bool>(_player.stream.buffering, streams.emitBuffering);
    add<bool>(_player.stream.completed, streams.emitCompleted);
    add<int?>(_player.stream.width, (int? w) => streams.emitWidth(w ?? 0));
    add<int?>(_player.stream.height, (int? h) => streams.emitHeight(h ?? 0));
    add<double>(_player.stream.rate, streams.emitRate);
    add<double>(_player.stream.volume, streams.emitVolume);
    add<String>(_player.stream.error, streams.emitError);
    add<Tracks>(_player.stream.tracks, (Tracks _) {
      if (!_isDisposed) streams.emitTracks(_mapTracks());
    });
  }

  @override
  Future<void> openUrl(
    String url, {
    Map<String, String> headers = const {},
    bool play = true,
    String? mimeType,
  }) async {
    await _player.open(
      Media(url, httpHeaders: headers),
      play: play,
    );
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> setRate(double rate) async {
    try {
      await _player.setRate(rate);
    } catch (_) {}
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      await _player.setVolume(volume.clamp(0, 100));
    } catch (_) {}
  }

  @override
  Future<void> selectAudioTrack(int groupId, int trackIndex) async {
    final List<AudioTrack> audio = _player.state.tracks.audio;
    if (trackIndex < 0 || trackIndex >= audio.length) return;
    await _player.setAudioTrack(audio[trackIndex]);
  }

  @override
  Future<void> selectTextTrack(int groupId, int trackIndex) async {
    final List<SubtitleTrack> subs = _player.state.tracks.subtitle;
    if (trackIndex < 0 || trackIndex >= subs.length) return;
    await _player.setSubtitleTrack(subs[trackIndex]);
  }

  @override
  Future<void> disableTextTracks() async {
    await _player.setSubtitleTrack(SubtitleTrack.no());
  }

  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    for (final StreamSubscription<dynamic> sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    try {
      await _player.dispose();
    } catch (_) {}
    streams.dispose();
  }

  @override
  bool get isCreated {
    if (_isDisposed) return false;
    try {
      return _player.state.duration > Duration.zero;
    } catch (_) {
      return false;
    }
  }

  @override
  String get engineName => 'media_kit';
}
