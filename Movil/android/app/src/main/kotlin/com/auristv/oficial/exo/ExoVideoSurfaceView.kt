package com.auristv.oficial.exo

import android.content.Context
import android.graphics.SurfaceTexture
import android.util.Log
import android.view.Surface
import android.view.TextureView
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Superficie de vídeo para el motor ExoPlayer.
 *
 * Misma estrategia que `MobileVideoSurfaceView` (mpv): TextureView en lugar de
 * SurfaceView para que Flutter mantenga Texture Layer Hybrid Composition y la
 * UI (controles, gestos, seek) siga a 60fps.
 *
 * A diferencia del caso mpv no hay `wid` JNI: la `Surface` se entrega directa al
 * motor por referencia Kotlin, sin canal de métodos y sin carreras de ids.
 */
class ExoVideoSurfaceFactory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val playerId = (args as? Map<*, *>)?.get("playerId") as? Int ?: -1
        return ExoVideoSurfaceView(context, viewId, playerId)
    }
}

class ExoVideoSurfaceView(
    context: Context,
    private val viewId: Int,
    private val playerId: Int,
) : PlatformView, TextureView.SurfaceTextureListener {

    private val textureView = TextureView(context)
    private var surface: Surface? = null
    private var fixedWidth = 0
    private var fixedHeight = 0

    init {
        textureView.isOpaque = true
        textureView.surfaceTextureListener = this
    }

    override fun onSurfaceTextureAvailable(
        surfaceTexture: SurfaceTexture,
        width: Int,
        height: Int,
    ) {
        val newSurface = Surface(surfaceTexture)
        surface = newSurface
        Log.i(TAG, "surface available view=$viewId player=$playerId ${width}x$height")
        applyBufferSize(width, height)
        if (playerId >= 0) ExoPlayerRegistry.attachSurface(playerId, newSurface)
    }

    override fun onSurfaceTextureSizeChanged(
        surfaceTexture: SurfaceTexture,
        width: Int,
        height: Int,
    ) {
        applyBufferSize(width, height)
    }

    override fun onSurfaceTextureDestroyed(surfaceTexture: SurfaceTexture): Boolean {
        val current = surface
        if (current != null && playerId >= 0) {
            ExoPlayerRegistry.detachSurface(playerId, current)
        }
        surface = null
        try {
            current?.release()
        } catch (t: Throwable) {
            Log.e(TAG, "surface release", t)
        }
        return true
    }

    override fun onSurfaceTextureUpdated(surfaceTexture: SurfaceTexture) = Unit

    /**
     * El tamaño del buffer lo fija Flutter desde el aspect ratio real del
     * vídeo; hasta entonces se usa el tamaño de la vista.
     */
    private fun applyBufferSize(viewW: Int, viewH: Int) {
        val w = if (fixedWidth > 0) fixedWidth else viewW
        val h = if (fixedHeight > 0) fixedHeight else viewH
        if (w <= 0 || h <= 0) return
        try {
            textureView.surfaceTexture?.setDefaultBufferSize(w, h)
        } catch (t: Throwable) {
            Log.e(TAG, "setDefaultBufferSize", t)
        }
    }

    fun setVideoSize(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        fixedWidth = width
        fixedHeight = height
        applyBufferSize(textureView.width, textureView.height)
    }

    override fun getView(): View = textureView

    override fun dispose() {
        try {
            textureView.surfaceTextureListener = null
        } catch (t: Throwable) {
            Log.e(TAG, "dispose listener", t)
        }
        val current = surface
        if (current != null && playerId >= 0) {
            ExoPlayerRegistry.detachSurface(playerId, current)
        }
        surface = null
        try {
            current?.release()
        } catch (t: Throwable) {
            Log.e(TAG, "dispose surface", t)
        }
    }

    companion object {
        private const val TAG = "AurisExoSurface"
        const val VIEW_TYPE = "auris/exo-video-surface"
    }
}
