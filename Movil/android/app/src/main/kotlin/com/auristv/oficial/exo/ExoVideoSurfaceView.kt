package com.auristv.oficial.exo

import android.content.Context
import android.graphics.SurfaceTexture
import android.util.Log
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

    init {
        textureView.isOpaque = true
        textureView.surfaceTextureListener = this
        // Al volver a primer plano (watch debajo del fullscreen) la textura
        // puede seguir viva sin que el sistema reanuncie el SurfaceTexture:
        // se reengancha al motor al enganchar la vista a la ventana.
        textureView.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) {
                if (playerId >= 0 && textureView.isAvailable) {
                    ExoPlayerRegistry.attachTextureView(playerId, textureView)
                }
            }

            override fun onViewDetachedFromWindow(v: View) = Unit
        })
    }

    override fun onSurfaceTextureAvailable(
        surfaceTexture: SurfaceTexture,
        width: Int,
        height: Int,
    ) {
        Log.i(TAG, "surface available view=$viewId player=$playerId ${width}x$height")
        // Se entrega la TextureView completa: Media3 (y el motor) ajustan el
        // buffer al tamaño real del vídeo. Con una Surface suelta ese ajuste no
        // ocurre y el SurfaceTexture puede quedarse en 1x1.
        if (playerId >= 0) ExoPlayerRegistry.attachTextureView(playerId, textureView)
    }

    override fun onSurfaceTextureSizeChanged(
        surfaceTexture: SurfaceTexture,
        width: Int,
        height: Int,
    ) = Unit

    override fun onSurfaceTextureDestroyed(surfaceTexture: SurfaceTexture): Boolean {
        if (playerId >= 0) {
            ExoPlayerRegistry.detachTextureView(playerId, textureView)
        }
        return true
    }

    override fun onSurfaceTextureUpdated(surfaceTexture: SurfaceTexture) = Unit

    override fun getView(): View = textureView

    override fun dispose() {
        if (playerId >= 0) {
            ExoPlayerRegistry.detachTextureView(playerId, textureView)
        }
        try {
            textureView.surfaceTextureListener = null
        } catch (t: Throwable) {
            Log.e(TAG, "dispose listener", t)
        }
    }

    companion object {
        private const val TAG = "AurisExoSurface"
        const val VIEW_TYPE = "auris/exo-video-surface"
    }
}
