package com.nerelict.nerelict

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * 0.12.0 原生播放内核：App 进程里唯一的 ExoPlayer 持有者。
 *
 * 前端（Flutter 播放页）通过 `com.nerelict/native_player` 控制它，画面经
 * [TextureRegistry.SurfaceProducer] 交给 Flutter 的 `Texture` 渲染；切到系统悬浮窗时，
 * 同一实例改挂到悬浮窗的 `TextureView`，不再另建第二个 ExoPlayer，也不停止播放。
 *
 * 只在主线程调用（MethodChannel 回调与生命周期都在主线程）。
 */
@OptIn(UnstableApi::class)
class NativePlayerEngine(
    context: Context,
    flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.nerelict/native_player"

        /** 播放中状态回报节奏：够进度条平滑，又不至于每帧跨通道。 */
        private const val TICK_MS = 200L
    }

    private val appContext = context.applicationContext
    private val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
    private val textures: TextureRegistry = flutterEngine.renderer
    private val main = Handler(Looper.getMainLooper())

    private var producer: TextureRegistry.SurfaceProducer? = null
    private var exo: ExoPlayer? = null
    private var session = 0
    private var sessionReady = false
    private var overlayActive = false
    private var lastError: String? = null
    private var tickerPosted = false

    /** 释放内核之前先通知原生协调层（PlayerPlatform）把悬浮窗摘掉，别让窗口指向已释放的播放器。 */
    var onBeforeRelease: (() -> Unit)? = null

    private val surfaceCallback = object : TextureRegistry.SurfaceProducer.Callback {
        override fun onSurfaceAvailable() {
            // 悬浮窗接管期间纹理只是被挂起，切到这里不能把画面抢回来
            if (!overlayActive) attachProducerSurface()
        }

        override fun onSurfaceCleanup() {
            // Activity 进后台时 Flutter 会回收纹理 surface；返回前台时 onSurfaceAvailable 再挂回去
        }
    }

    private val listener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            if (playbackState == Player.STATE_READY) sessionReady = true
            emitState()
            ensureTicker()
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            emitState()
            ensureTicker()
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            emitState()
            ensureTicker()
        }

        override fun onPlaybackParametersChanged(playbackParameters: PlaybackParameters) {
            emitState()
        }

        override fun onVolumeChanged(volume: Float) {
            emitState()
        }

        override fun onRepeatModeChanged(repeatMode: Int) {
            emitState()
        }

        override fun onVideoSizeChanged(videoSize: VideoSize) {
            emitState()
        }

        override fun onPlayerError(error: PlaybackException) {
            lastError = formatError(error)
            emitState()
        }
    }

    init {
        channel.setMethodCallHandler(this)
    }

    /** 当前是否有活的播放会话（悬浮窗据此决定是接管同一实例还是走旧的独立实例路径）。 */
    fun hasActivePlayer(): Boolean = exo != null

    /** 原生协调层直接持有的播放器实例（悬浮窗接管用）。 */
    fun activePlayer(): ExoPlayer? = exo

    /** 悬浮窗是否正在使用本实例的渲染输出。 */
    fun isOverlayActive(): Boolean = overlayActive

    /** 悬浮窗挂上来时调用：期间 Flutter 纹理的 surface 回调不得把画面抢回。 */
    fun beginOverlay() {
        overlayActive = true
    }

    /** 悬浮窗收掉后调用：把同一个 ExoPlayer 的输出挂回 Flutter 纹理。 */
    fun endOverlay() {
        overlayActive = false
        attachProducerSurface()
        emitState()
    }

    private fun ensureProducer(): TextureRegistry.SurfaceProducer {
        producer?.let { return it }
        val created = textures.createSurfaceProducer()
        created.setCallback(surfaceCallback)
        producer = created
        return created
    }

    private fun attachProducerSurface() {
        val player = exo ?: return
        val surface = producer?.surface ?: return
        try {
            player.setVideoSurface(surface)
        } catch (_: Exception) {
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "open" -> open(call, result)
                "play" -> {
                    val p = exo
                    if (p != null) {
                        // ExoPlayer 播完后 play() 不会自动从头开始；与旧内核行为对齐：重播
                        if (p.playbackState == Player.STATE_ENDED) p.seekTo(0L)
                        p.play()
                    }
                    emitState()
                    result.success(null)
                }
                "pause" -> {
                    exo?.pause()
                    emitState()
                    result.success(null)
                }
                "seekTo" -> {
                    val ms = (call.argument<Number>("positionMs") ?: 0).toLong()
                    exo?.seekTo(ms.coerceAtLeast(0L))
                    emitState()
                    result.success(null)
                }
                "setSpeed" -> {
                    val speed = (call.argument<Number>("speed") ?: 1.0).toFloat()
                    exo?.setPlaybackSpeed(speed.coerceIn(0.25f, 4.0f))
                    emitState()
                    result.success(null)
                }
                "setVolume" -> {
                    val volume = (call.argument<Number>("volume") ?: 1.0).toFloat()
                    exo?.volume = volume.coerceIn(0f, 1f)
                    emitState()
                    result.success(null)
                }
                "setLooping" -> {
                    val looping = call.argument<Boolean>("looping") ?: false
                    exo?.repeatMode =
                        if (looping) Player.REPEAT_MODE_ONE else Player.REPEAT_MODE_OFF
                    emitState()
                    result.success(null)
                }
                "release" -> {
                    val wanted = call.argument<Number>("session")?.toInt()
                    if (wanted == null || wanted == session) releaseCurrent()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("NATIVE_PLAYER", e.message ?: "原生播放器调用失败", null)
        }
    }

    private fun open(call: MethodCall, result: MethodChannel.Result) {
        val url = call.argument<String>("url") ?: ""
        if (url.isEmpty()) {
            result.error("NATIVE_PLAYER", "播放地址为空", null)
            return
        }
        val headers = HashMap<String, String>()
        try {
            call.argument<Map<String, String>>("headers")?.forEach { (k, v) ->
                if (k.isNotEmpty()) headers[k] = v
            }
        } catch (_: Exception) {
        }
        val kind = call.argument<String>("kind") ?: ""
        val startMs = (call.argument<Number>("startPositionMs") ?: 0).toLong()
        val speed = (call.argument<Number>("speed") ?: 1.0).toFloat()
        val playing = call.argument<Boolean>("playing") ?: true

        releaseCurrent()

        val http = DefaultHttpDataSource.Factory()
            .setDefaultRequestProperties(headers)
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(15_000)
            .setReadTimeoutMs(20_000)
        val dataSource = DefaultDataSource.Factory(appContext, http)
        val mediaSourceFactory = DefaultMediaSourceFactory(dataSource)
        val trackSelector = DefaultTrackSelector(appContext)
        val player = ExoPlayer.Builder(appContext)
            .setTrackSelector(trackSelector)
            .setMediaSourceFactory(mediaSourceFactory)
            .setHandleAudioBecomingNoisy(true)
            .build()
        player.setAudioAttributes(
            AudioAttributes.Builder().setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),
            true,
        )
        val itemBuilder = MediaItem.Builder().setUri(Uri.parse(url))
        when (kind) {
            "hls" -> itemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)
            "dash" -> itemBuilder.setMimeType(MimeTypes.APPLICATION_MPD)
        }
        player.repeatMode = Player.REPEAT_MODE_OFF
        player.volume = 1f
        player.setPlaybackSpeed(speed.coerceIn(0.25f, 4.0f))
        player.addListener(listener)
        player.setMediaItem(itemBuilder.build())
        if (startMs > 0) player.seekTo(startMs)

        session += 1
        sessionReady = false
        lastError = null
        exo = player
        val sp = ensureProducer()
        overlayActive = false
        attachProducerSurface()
        player.prepare()
        player.playWhenReady = playing
        ensureTicker()
        emitState()
        Log.i("NerelictNP", "open kind=$kind session=$session host=${Uri.parse(url).host}")
        result.success(mapOf("session" to session, "textureId" to sp.id()))
    }

    private fun releaseCurrent() {
        tickerPosted = false
        main.removeCallbacks(tick)
        try {
            onBeforeRelease?.invoke()
        } catch (_: Exception) {
        }
        val player = exo
        exo = null
        overlayActive = false
        sessionReady = false
        if (player != null) {
            try {
                player.removeListener(listener)
                player.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun ensureTicker() {
        if (tickerPosted || exo == null) return
        tickerPosted = true
        main.postDelayed(tick, TICK_MS)
    }

    private val tick = object : Runnable {
        override fun run() {
            tickerPosted = false
            val player = exo ?: return
            emitState()
            // 暂停时降到 1 秒一次，只为让其它端（媒体会话 / 悬浮窗）看到位置变化；
            // 播放中保持 TICK_MS，进度条与缓冲条才是连续的。
            main.postDelayed(this, if (player.playWhenReady) TICK_MS else 1_000L)
            tickerPosted = true
            if (exo == null) main.removeCallbacks(this)
        }
    }

    private fun emitState() {
        val player = exo ?: return
        try {
            val duration = player.duration
            val durationMs = if (duration == C.TIME_UNSET || duration < 0) 0L else duration
            val state = player.playbackState
            val videoSize = player.videoSize
            var width = videoSize.width
            var height = videoSize.height
            if (videoSize.unappliedRotationDegrees == 90 ||
                videoSize.unappliedRotationDegrees == 270
            ) {
                val swap = width
                width = height
                height = swap
            }
            val payload = hashMapOf<String, Any?>(
                "session" to session,
                "ready" to (sessionReady &&
                    (state == Player.STATE_READY || state == Player.STATE_ENDED)),
                "ended" to (state == Player.STATE_ENDED),
                "buffering" to (state == Player.STATE_BUFFERING),
                "playing" to player.isPlaying,
                "playWhenReady" to player.playWhenReady,
                "positionMs" to player.currentPosition.coerceAtLeast(0L),
                "bufferedMs" to player.bufferedPosition.coerceAtLeast(0L),
                "durationMs" to durationMs,
                "speed" to player.playbackParameters.speed,
                "volume" to player.volume,
                "looping" to (player.repeatMode != Player.REPEAT_MODE_OFF),
                "videoWidth" to width,
                "videoHeight" to height,
                "cropRatio" to videoSize.pixelWidthHeightRatio,
                "error" to lastError,
            )
            channel.invokeMethod("state", payload)
        } catch (_: Exception) {
        }
    }

    private fun formatError(error: PlaybackException): String {
        Log.w("NerelictNP", "player error code=${error.errorCodeName} msg=${error.message}")
        val code = error.errorCodeName ?: "ERROR"
        val cause = error.cause
        val detail = when {
            cause is HttpDataSource.InvalidResponseCodeException ->
                "HTTP ${cause.responseCode}"
            cause != null && !cause.message.isNullOrBlank() -> cause.message
            !error.message.isNullOrBlank() -> error.message
            else -> ""
        }
        return if (detail.isNullOrBlank()) code else "$code · $detail"
    }

    fun dispose() {
        releaseCurrent()
        try {
            producer?.release()
        } catch (_: Exception) {
        }
        producer = null
        channel.setMethodCallHandler(null)
    }
}
