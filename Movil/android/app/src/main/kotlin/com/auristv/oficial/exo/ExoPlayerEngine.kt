package com.auristv.oficial.exo

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.common.text.CueGroup
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Motor de reproducción nativo Android (Media3 / ExoPlayer) para Móvil.
 *
 * Sustituye a mpv (media_kit) en Android conservando el contrato que ya usa
 * Dart: mismo nombre de estados/streams, headers HTTP por petición, pistas de
 * audio/subtítulos, HLS/DASH y tamaño real del vídeo.
 *
 * La superficie de vídeo vive en su propia PlatformView
 * (`auris/exo-video-surface`), igual que el `MobileVideoSurfaceView` de mpv,
 * así el player grande, el mini player y PiP pueden compartir el motor.
 *
 * Canal Dart -> nativo: `auris/exo_player` (métodos con `playerId`).
 * Canal nativo -> Dart: el mismo canal con `onState` / `onError`.
 */
class ExoPlayerEngine(
    private val context: Context,
    val playerId: Int,
    messenger: BinaryMessenger,
) : Player.Listener {

    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())

    private var player: ExoPlayer? = null
    private var httpDataSourceFactory: DefaultHttpDataSource.Factory? = null
    private var surface: Surface? = null

    private var videoWidth = 0
    private var videoHeight = 0
    private var cueText = ""
    private var errorMessage: String? = null

    /** El motor no se crea hasta que Dart hace `create`; las vistas pueden llegar antes. */
    fun create(): Unit = onMain {
        if (player != null) return@onMain
        val factory = DefaultHttpDataSource.Factory()
            .setUserAgent(DEFAULT_USER_AGENT)
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(15_000)
            .setAllowCrossProtocolRedirects(true)
        httpDataSourceFactory = factory

        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                /* minBufferMs = */ 15_000,
                /* maxBufferMs = */ 60_000,
                /* bufferForPlaybackMs = */ 1_500,
                /* bufferForPlaybackAfterRebufferMs = */ 3_000,
            )
            .build()

        val p = ExoPlayer.Builder(context)
            .setMediaSourceFactory(DefaultMediaSourceFactory(factory))
            .setLoadControl(loadControl)
            .setSeekBackIncrementMs(10_000)
            .setSeekForwardIncrementMs(10_000)
            .build()

        p.addListener(this)
        p.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build(),
            /* handleAudioFocus = */ true,
        )
        p.setHandleAudioBecomingNoisy(true)
        p.setWakeMode(C.WAKE_MODE_NETWORK)

        player = p
        surface?.let { p.setVideoSurface(it) }
        emit()
    }

    fun open(
        url: String,
        headers: Map<String, String>,
        startMs: Long,
        autoplay: Boolean,
    ): Unit = onMain {
        val p = player ?: run { create(); player } ?: return@onMain
        val base = httpDataSourceFactory ?: return@onMain
        val withHeaders = base.setDefaultRequestProperties(headers)
        // Cada apertura reconstruye la factoría: los headers (Referer, Cookie,
        // User-Agent) cambian por episodio y servidor.
        p.setMediaSource(
            DefaultMediaSourceFactory(withHeaders).createMediaSource(MediaItem.fromUri(url)),
        )
        errorMessage = null
        cueText = ""
        if (startMs > 0) p.seekTo(startMs)
        p.prepare()
        p.playWhenReady = autoplay
        emit()
    }

    fun play(): Unit = onMain { player?.play() }
    fun pause(): Unit = onMain { player?.pause() }
    fun stop(): Unit = onMain {
        player?.pause()
        player?.seekTo(0)
        cueText = ""
        emit()
    }

    fun seekTo(positionMs: Long): Unit = onMain { player?.seekTo(positionMs) }

    fun setRate(rate: Float): Unit = onMain {
        val p = player ?: return@onMain
        p.playbackParameters = PlaybackParameters(rate.coerceIn(0.25f, 4f), p.playbackParameters.pitch)
    }

    fun setVolume(volume: Double): Unit = onMain {
        player?.volume = volume.coerceIn(0.0, 1.0).toFloat()
    }

    /** ExoPlayer no cambia el tono por separado sin un AudioProcessor; se ignora. */
    fun setPitch(@Suppress("UNUSED_PARAMETER") pitch: Double): Unit = Unit

    fun selectAudioTrack(groupId: Int, trackIndex: Int): Unit = onMain {
        selectTrack(C.TRACK_TYPE_AUDIO, groupId, trackIndex)
    }

    fun selectTextTrack(groupId: Int, trackIndex: Int): Unit = onMain {
        selectTrack(C.TRACK_TYPE_TEXT, groupId, trackIndex)
    }

    fun disableTextTracks(): Unit = onMain {
        val p = player ?: return@onMain
        p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_TEXT)
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
            .build()
    }

    private fun selectTrack(type: Int, groupId: Int, trackIndex: Int) {
        val p = player ?: return
        val group = p.currentTracks.groups.getOrNull(groupId) ?: return
        if (group.type != type) return
        val builder = p.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(type, false)
            .clearOverridesOfType(type)
            .addOverride(TrackSelectionOverride(group.mediaTrackGroup, trackIndex))
        p.trackSelectionParameters = builder.build()
    }

    fun dispose() {
        main.removeCallbacksAndMessages(null)
        player?.removeListener(this)
        player?.release()
        player = null
        surface = null
        try {
            channel.setMethodCallHandler(null)
        } catch (_: Throwable) {
        }
    }

    // ---------------------------------------------------------------------
    // Superficie de vídeo (la comparte la PlatformView de cada vista)
    // ---------------------------------------------------------------------

    fun attachSurface(newSurface: Surface) {
        surface = newSurface
        player?.setVideoSurface(newSurface)
        emit()
    }

    /** Solo suelta la superficie si sigue siendo la activa (vista vieja vs nueva). */
    fun detachSurface(target: Surface?) {
        if (target != null && surface !== target) return
        surface = null
        player?.setVideoSurface(null)
    }

    // ---------------------------------------------------------------------
    // Player.Listener
    // ---------------------------------------------------------------------

    override fun onPlaybackStateChanged(playbackState: Int) {
        if (playbackState == Player.STATE_ENDED) cueText = ""
        emit()
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) = emit()

    override fun onVideoSizeChanged(videoSize: VideoSize) {
        videoWidth = if (videoSize.pixelWidthHeightRatio > 0f) {
            (videoSize.width * videoSize.pixelWidthHeightRatio).toInt()
        } else {
            videoSize.width
        }
        videoHeight = videoSize.height
        emit()
    }

    override fun onTracksChanged(tracks: Tracks) = emit()

    override fun onCues(cueGroup: CueGroup) {
        cueText = cueGroup.cues.joinToString("\n") { it.text?.toString().orEmpty() }
        emit()
    }

    override fun onPlaybackParametersChanged(playbackParameters: PlaybackParameters) = emit()

    override fun onVolumeChanged(volume: Float) = emit()

    override fun onPlayerError(error: PlaybackException) {
        errorMessage = "${error.errorCodeName}: ${error.message}"
        emit()
    }

    // ---------------------------------------------------------------------
    // Estado hacia Dart
    // ---------------------------------------------------------------------

    private var lastEmitAt = 0L

    private fun emit() {
        val p = player
        if (p == null) {
            sendState(emptyMap())
            return
        }
        // Sin motor no hay reloj que empuje posición: un tick de 250 ms basta y
        // no cuesta batería (solo mientras la app está en primer plano).
        lastEmitAt = System.currentTimeMillis()
        main.removeCallbacks(tick)
        main.postDelayed(tick, TICK_MS)
        sendState(
            mapOf(
                "positionMs" to p.currentPosition,
                "durationMs" to maxOf(p.duration, 0L),
                "bufferedMs" to p.bufferedPosition,
                "playing" to p.isPlaying,
                "playWhenReady" to p.playWhenReady,
                "buffering" to (p.playbackState == Player.STATE_BUFFERING),
                "completed" to (p.playbackState == Player.STATE_ENDED),
                "width" to videoWidth,
                "height" to videoHeight,
                "rate" to p.playbackParameters.speed.toDouble(),
                "volume" to p.volume.toDouble(),
                "cueText" to cueText,
                "error" to errorMessage,
                "tracks" to tracksMap(p),
            ),
        )
    }

    private val tick = object : Runnable {
        override fun run() {
            val p = player ?: return
            sendState(
                mapOf(
                    "positionMs" to p.currentPosition,
                    "durationMs" to maxOf(p.duration, 0L),
                    "bufferedMs" to p.bufferedPosition,
                    "playing" to p.isPlaying,
                    "playWhenReady" to p.playWhenReady,
                    "buffering" to (p.playbackState == Player.STATE_BUFFERING),
                    "completed" to (p.playbackState == Player.STATE_ENDED),
                ),
            )
            main.postDelayed(this, TICK_MS)
        }
    }

    private fun sendState(payload: Map<String, Any?>) {
        main.post {
            try {
                channel.invokeMethod("onState", mapOf("playerId" to playerId) + payload)
            } catch (_: Throwable) {
                // El engine de Flutter ya no existe (hot restart): se deja de emitir.
            }
        }
    }

    private fun tracksMap(p: ExoPlayer): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        p.currentTracks.groups.forEachIndexed { groupId, group ->
            if (!group.isSupported) return@forEachIndexed
            val type = when (group.type) {
                C.TRACK_TYPE_AUDIO -> "audio"
                C.TRACK_TYPE_TEXT -> "subtitle"
                C.TRACK_TYPE_VIDEO -> "video"
                else -> return@forEachIndexed
            }
            for (i in 0 until group.length) {
                val format = group.getTrackFormat(i)
                out.add(
                    mapOf(
                        "type" to type,
                        "groupId" to groupId,
                        "index" to i,
                        "selected" to group.isTrackSelected(i),
                        "language" to (format.language ?: ""),
                        "label" to (format.label ?: format.language ?: ""),
                        "codec" to (format.sampleMimeType ?: ""),
                        "channels" to format.channelCount,
                        "bitrate" to format.bitrate,
                        "width" to format.width,
                        "height" to format.height,
                    ),
                )
            }
        }
        return out
    }

    private fun onMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block)
    }

    companion object {
        private const val CHANNEL = "auris/exo_player"
        private const val TICK_MS = 250L
        private const val DEFAULT_USER_AGENT = "Mozilla/5.0 (Linux; Android) AurisTV"
    }
}

/**
 * Registro de motores por `playerId`. Lo comparten el canal de métodos y las
 * PlatformViews de superficie, que pueden llegar antes o después que el motor.
 */
object ExoPlayerRegistry {

    private val engines = mutableMapOf<Int, ExoPlayerEngine>()
    private val pendingSurfaces = mutableMapOf<Int, Surface>()

    fun create(context: Context, playerId: Int, messenger: BinaryMessenger): ExoPlayerEngine {
        engines.remove(playerId)?.dispose()
        val engine = ExoPlayerEngine(context, playerId, messenger)
        engines[playerId] = engine
        engine.create()
        pendingSurfaces.remove(playerId)?.let { engine.attachSurface(it) }
        return engine
    }

    fun get(playerId: Int): ExoPlayerEngine? = engines[playerId]

    fun attachSurface(playerId: Int, surface: Surface) {
        val engine = engines[playerId]
        if (engine != null) engine.attachSurface(surface) else pendingSurfaces[playerId] = surface
    }

    fun detachSurface(playerId: Int, surface: Surface) {
        engines[playerId]?.detachSurface(surface)
        if (pendingSurfaces[playerId] === surface) pendingSurfaces.remove(playerId)
    }

    fun dispose(playerId: Int) {
        engines.remove(playerId)?.dispose()
        pendingSurfaces.remove(playerId)
    }
}
