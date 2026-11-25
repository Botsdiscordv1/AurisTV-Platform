package com.auristv.oficial.exo

import android.content.Context
import android.media.AudioManager
import android.media.audiofx.LoudnessEnhancer
import android.os.Handler
import android.os.Looper
import android.view.TextureView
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
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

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
    private var httpDataSourceFactory: OkHttpDataSource.Factory? = null
    private var textureView: TextureView? = null

    /** Sesión de audio propia para enganchar el boost (LoudnessEnhancer). */
    private var audioSessionId = 0
    private var loudnessEnhancer: LoudnessEnhancer? = null

    /**
     * Ritmo del tick de estado. Con los controles en pantalla la posición se
     * mueve a 4 Hz; ocultos, nada visible depende de ella y 1 Hz basta (mitad
     * de puente Kotlin→Dart y de repintados del timeline).
     */
    private var tickMs: Int = TICK_MS

    private var videoWidth = 0
    private var videoHeight = 0
    private var cueText = ""
    private var errorMessage: String? = null

    /** El motor no se crea hasta que Dart hace `create`; las vistas pueden llegar antes. */
    fun create(): Unit = onMain {
        if (player != null) return@onMain
        // OkHttp en lugar de HttpURLConnection: mantiene el pool de conexiones
        // vivo entre segmentos HLS (keep-alive + HTTP/2 cuando el CDN lo
        // soporta) y evita el handshake TLS por segmento, que es lo que hacía
        // que el cargador llegara tarde al siguiente fragmento.
        val client = OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .retryOnConnectionFailure(true)
            .followRedirects(true)
            .followSslRedirects(true)
            .connectionPool(ConnectionPool(8, 5, TimeUnit.MINUTES))
            .build()
        // `setUserAgent` es el UA por defecto: los headers que manda Dart en
        // cada `open` siguen teniendo prioridad.
        val factory = OkHttpDataSource.Factory(client)
            .setUserAgent(DEFAULT_USER_AGENT)
        httpDataSourceFactory = factory

        // Colchón por delante del playhead: es lo que hace que Media3 siga
        // pidiendo segmentos HLS al servidor mientras el vídeo suena (paridad
        // con `demuxer-readahead-secs 30` / `demuxer-max-bytes` de mpv).
        // `minBufferMs` es el objetivo real de precarga: con 15 s el cargador
        // se paraba tras uno o dos segmentos y la reproducción llegaba a
        // esperar la descarga del siguiente.
        val loadControl = DefaultLoadControl.Builder()
            .setBufferDurationsMs(
                /* minBufferMs = */ 30_000,
                /* maxBufferMs = */ 60_000,
                /* bufferForPlaybackMs = */ 1_000,
                /* bufferForPlaybackAfterRebufferMs = */ 2_000,
            )
            // El objetivo en tiempo manda sobre el tope en bytes: sin esto un
            // HLS de bitrate alto deja de precargar al llenar el allocator y
            // vuelve a esperar al siguiente segmento.
            .setPrioritizeTimeOverSizeThresholdsForStreaming(true)
            // Conserva 30 s hacia atrás desde el keyframe anterior, así un
            // retroceso corto no vuelve a descargar segmentos.
            .setBackBuffer(30_000, true)
            .build()

        // Calor: techo de decodificación. El catálogo llega como mucho a
        // 1080p, así que el techo es el lado largo del panel (nunca menos de
        // 1280) y no decodificamos 4K para que la GPU lo reduzca después.
        // Se usa el lado **largo** en ancho y alto: un clip vertical
        // (1080×1920) también pasa el techo, y uno apaisado de 1080p idem.
        // Si el usuario elige una variante concreta en el menú de calidad, esa
        // URL llega como media playlist de un solo formato y `exceedVideoConstraintsIfNecessary`
        // (por defecto) la reproduce igual: el techo no anula su elección.
        val metrics = context.resources.displayMetrics
        val maxVideoSide = maxOf(metrics.widthPixels, metrics.heightPixels, 1280)
        val trackSelector = DefaultTrackSelector(context)
        trackSelector.setParameters(
            trackSelector.buildUponParameters()
                .setMaxVideoSize(maxVideoSide, maxVideoSide)
                // Explícito: si TODAS las pistas superan el techo (p. ej. el
                // usuario eligió 1080p en un panel de 720p), se reproduce la de
                // menor calidad en vez de dejarlo sin vídeo. El techo es solo
                // el límite del modo automático.
                .setExceedVideoConstraintsIfNecessary(true)
                .build(),
        )

        val p = ExoPlayer.Builder(context)
            .setMediaSourceFactory(DefaultMediaSourceFactory(factory))
            .setLoadControl(loadControl)
            .setTrackSelector(trackSelector)
            .setSeekBackIncrementMs(10_000)
            .setSeekForwardIncrementMs(10_000)
            .build()

        // Sesión de audio propia (antes de prepare): el boost 200% del
        // fullscreen se aplica con un LoudnessEnhancer sobre esta sesión, sin
        // tocar el volumen del sistema.
        audioSessionId = try {
            val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            am.generateAudioSessionId()
        } catch (_: Throwable) {
            0
        }
        if (audioSessionId != 0) {
            try {
                p.setAudioSessionId(audioSessionId)
            } catch (_: Throwable) {
            }
        }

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
        textureView?.let { p.setVideoTextureView(it) }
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
        val mediaItem = if (url.contains(".m3u8", ignoreCase = true)) {
            MediaItem.Builder()
                .setUri(url)
                .setMimeType(androidx.media3.common.MimeTypes.APPLICATION_M3U8)
                .build()
        } else {
            MediaItem.fromUri(url)
        }
        p.setMediaSource(
            DefaultMediaSourceFactory(withHeaders)
                // Un corte de red puntual en un segmento no debe tumbar la
                // reproducción: más reintentos por carga que el default (3).
                .setLoadErrorHandlingPolicy(DefaultLoadErrorHandlingPolicy(6))
                .createMediaSource(mediaItem),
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

    /** Cambia el ritmo del tick de estado (ms). 0 = valor por defecto. */
    fun setTickMs(ms: Int): Unit = onMain {
        val next = if (ms <= 0) TICK_MS else ms.coerceIn(MIN_TICK_MS, MAX_TICK_MS)
        if (next == tickMs) return@onMain
        tickMs = next
        main.removeCallbacks(tick)
        // Pausado no hay reloj que mover: el tick solo corre reproduciendo.
        if (player?.isPlaying == true) main.postDelayed(tick, tickMs.toLong())
    }

    fun setRate(rate: Float): Unit = onMain {
        val p = player ?: return@onMain
        p.playbackParameters = PlaybackParameters(rate.coerceIn(0.25f, 4f), p.playbackParameters.pitch)
    }

    fun setVolume(volume: Double): Unit = onMain {
        player?.volume = volume.coerceIn(0.0, 1.0).toFloat()
    }

    /**
     * Boost de volumen por encima del 100% para el fullscreen del embed.
     *
     * [gainMb] es la ganancia extra en milibelios (600 mB ≈ 200% percibido).
     * No modifica el volumen del dispositivo: refuerza solo el audio del motor.
     */
    fun setBoost(enabled: Boolean, gainMb: Int = 600): Unit = onMain {
        try {
            if (enabled) {
                val session = if (audioSessionId != 0) {
                    audioSessionId
                } else {
                    player?.audioSessionId ?: 0
                }
                if (session == 0) return@onMain
                val enhancer = loudnessEnhancer
                    ?: LoudnessEnhancer(session).also { loudnessEnhancer = it }
                enhancer.setTargetGain(gainMb.coerceIn(0, 1500))
                enhancer.enabled = true
            } else {
                loudnessEnhancer?.enabled = false
            }
        } catch (t: Throwable) {
            android.util.Log.w("AurisExoBoost", "setBoost failed", t)
        }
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
        try {
            loudnessEnhancer?.release()
        } catch (_: Throwable) {
        }
        loudnessEnhancer = null
        player?.removeListener(this)
        player?.release()
        player = null
        textureView = null
        try {
            channel.setMethodCallHandler(null)
        } catch (_: Throwable) {
        }
    }

    // ---------------------------------------------------------------------
    // Superficie de vídeo (la comparte la PlatformView de cada vista)
    // ---------------------------------------------------------------------

    /**
     * Se entrega la `TextureView` (no la `Surface` cruda): así Media3 fija el
     * tamaño del `SurfaceTexture` con el `VideoSize` real del stream. Con una
     * `Surface` suelta el buffer puede quedarse en 1x1 o en el tamaño de la
     * vista y el vídeo nunca se pinta (aunque el audio suene).
     */
    fun attachTextureView(view: TextureView) {
        textureView = view
        player?.setVideoTextureView(view)
        emit()
    }

    /**
     * Solo suelta la superficie si sigue siendo la activa (vista vieja vs nueva).
     *
     * Si otra vista del mismo motor sigue en pantalla — el watch embebido debajo
     * del fullscreen al volver atrás — se le devuelve el render en lugar de
     * dejar el motor sin superficie (eso dejaba el watch en negro).
     */
    fun detachTextureView(target: TextureView?) {
        if (target != null && textureView !== target) return
        val fallback = ExoPlayerRegistry.otherAttachedTextureView(playerId, target)
        if (fallback != null) {
            textureView = fallback
            player?.setVideoTextureView(fallback)
            return
        }
        textureView = null
        player?.setVideoTextureView(null)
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
        // El SurfaceTexture arranca con un buffer por defecto (1x1) cuando se
        // crea antes que el stream; sin este ajuste el vídeo decodifica a un
        // buffer diminuto y nunca se pinta aunque el audio suene.
        val w = videoSize.width
        val h = videoSize.height
        onMain {
            if (w > 0 && h > 0) {
                try {
                    textureView?.surfaceTexture?.setDefaultBufferSize(w, h)
                } catch (_: Throwable) {
                }
            }
            emit()
        }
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
        // Con el player pausado no se emite posición periódica: el siguiente
        // `emit()` (play, seek, pista, buffer) o `onIsPlayingChanged` reanuda
        // el tick. Ahorra despertar al SoC y repintados con el vídeo parado.
        if (p.isPlaying) main.postDelayed(tick, tickMs.toLong())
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
            if (!p.isPlaying) return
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
            main.postDelayed(this, tickMs.toLong())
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
        private const val TICK_MS = 1000
        private const val MIN_TICK_MS = 200
        private const val MAX_TICK_MS = 5_000
        private const val DEFAULT_USER_AGENT = "Mozilla/5.0 (Linux; Android) AurisTV"
    }
}

/**
 * Registro de motores por `playerId`. Lo comparten el canal de métodos y las
 * PlatformViews de superficie, que pueden llegar antes o después que el motor.
 */
object ExoPlayerRegistry {

    private val engines = mutableMapOf<Int, ExoPlayerEngine>()
    private val pendingTextures = mutableMapOf<Int, TextureView>()

    /** Vistas vivas por motor: al soltar la del fullscreen se devuelve el render. */
    private val textureViews = mutableMapOf<Int, MutableList<TextureView>>()

    fun create(context: Context, playerId: Int, messenger: BinaryMessenger): ExoPlayerEngine {
        engines.remove(playerId)?.dispose()
        val engine = ExoPlayerEngine(context, playerId, messenger)
        engines[playerId] = engine
        engine.create()
        pendingTextures.remove(playerId)?.let { engine.attachTextureView(it) }
        return engine
    }

    fun get(playerId: Int): ExoPlayerEngine? = engines[playerId]

    fun attachTextureView(playerId: Int, view: TextureView) {
        val list = textureViews.getOrPut(playerId) { mutableListOf() }
        if (!list.contains(view)) list.add(view)
        val engine = engines[playerId]
        if (engine != null) engine.attachTextureView(view) else pendingTextures[playerId] = view
    }

    fun detachTextureView(playerId: Int, view: TextureView) {
        textureViews[playerId]?.remove(view)
        engines[playerId]?.detachTextureView(view)
        if (pendingTextures[playerId] === view) pendingTextures.remove(playerId)
    }

    /** Otra vista del mismo motor todavía en pantalla y con textura disponible. */
    fun otherAttachedTextureView(playerId: Int, excluding: TextureView?): TextureView? {
        val list = textureViews[playerId] ?: return null
        return list.lastOrNull { it !== excluding && it.isAttachedToWindow && it.isAvailable }
    }

    fun dispose(playerId: Int) {
        engines.remove(playerId)?.dispose()
        pendingTextures.remove(playerId)
        textureViews.remove(playerId)
    }
}
