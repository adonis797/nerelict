package com.nerelict.nerelict

import android.app.Activity
import android.content.Context
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.Settings
import android.provider.OpenableColumns
import android.util.Log
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.core.content.FileProvider
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.util.Collections
import java.util.WeakHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private class NativeHttpStreamJob(
    val id: Int,
    val url: String,
    val method: String,
    val headers: Map<String, String>,
    val range: String?,
    val connectTimeoutMs: Int,
    val readTimeoutMs: Int,
) {
    val cancelled = AtomicBoolean(false)

    @Volatile
    var connection: HttpURLConnection? = null

    fun cancel() {
        cancelled.set(true)
        try {
            connection?.disconnect()
        } catch (_: Exception) {
        }
    }
}

class MainActivity : FlutterActivity() {

    companion object {
        private const val MP4_CHANNEL = "com.nerelict/mp4"
        private const val STORAGE_CHANNEL = "com.nerelict/storage"
        private const val PLAYER_CHANNEL = "com.nerelict/player"
        private const val SCREEN_CHANNEL = "com.nerelict/screen"
        private const val INSTALL_CHANNEL = "com.nerelict/install"
        private const val NETWORK_CHANNEL = "com.nerelict/network"
        private const val COOKIE_CHANNEL = "com.nerelict/cookie"
        private const val EXTERNAL_CHANNEL = "com.nerelict/external"
        private const val MEDIA_CHANNEL = "com.nerelict/media"
        private const val WEBPROBE_CHANNEL = "com.nerelict/webprobe"
        private const val NATIVE_HTTP_CHANNEL = "com.nerelict/nativehttp"
        private const val NATIVE_HTTP_STREAM_CHANNEL = "com.nerelict/nativehttp_stream"
        private const val NOTIFY_CHANNEL = "com.nerelict/notify"
        private const val WEBVIEW_HOOKS_CHANNEL = "com.nerelict/webview_hooks"
        private const val NATIVE_HTTP_MAX_REDIRECTS = 8
        private const val REQ_PICK_DIR = 1001
        private const val REQ_PICK_APK = 1002
    }

    private var pendingDirResult: MethodChannel.Result? = null
    private var pendingApkResult: MethodChannel.Result? = null
    private var playerPlatform: PlayerPlatform? = null
    private var nativePlayerEngine: NativePlayerEngine? = null
    private var downloadNotifier: DownloadNotifier? = null
    private var notifyChannel: MethodChannel? = null
    private val nativeHttpStreams = ConcurrentHashMap<Int, NativeHttpStreamJob>()
    private val pendingNativeHttpStreams = ConcurrentLinkedQueue<NativeHttpStreamJob>()
    private var nativeHttpSink: EventChannel.EventSink? = null
    private val nativeHttpMainHandler = Handler(Looper.getMainLooper())
    private val earlyHookedWebViews: MutableSet<WebView> =
        Collections.newSetFromMap(WeakHashMap())

    /**
     * 把 `EventSink` 的投递切回主线程。
     *
     * `FlutterJNI.dispatchPlatformMessage` 标了 `@UiThread`，而回源是在
     * `nerelict-http-N` 工作线程上边读边发的：直接 `sink.success` 会抛
     * `RuntimeException: Methods marked with @UiThread must be executed on the
     * main thread`，进程当场死掉（真机/模拟器实测：点开视频接管后必崩）。
     * 这里只做线程跳转，正文仍在工作线程读，不改变流式语义。
     */
    private fun EventChannel.EventSink.emit(event: Any) {
        nativeHttpMainHandler.post { success(event) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        configureMp4Channel(flutterEngine)
        configureStorageChannel(flutterEngine)
        configurePlayerChannel(flutterEngine)
        configureScreenChannel(flutterEngine)
        configureInstallChannel(flutterEngine)
        configureNetworkChannel(flutterEngine)
        configureCookieChannel(flutterEngine)
        configureExternalChannel(flutterEngine)
        configureMediaChannel(flutterEngine)
        configureWebProbeChannel(flutterEngine)
        configureNativeHttpChannel(flutterEngine)
        configureNotifyChannel(flutterEngine)
        configureWebViewHooksChannel(flutterEngine)
    }

    /**
     * 文档开始注入（P0 后续）：把嗅探脚本注册到当前 Flutter 视图树里所有
     * WebView 的 document-start 阶段，让 fetch / XHR 包装在页面脚本之前就位，
     * 才能抓到 hls.js 最早发出的 m3u8 请求自己的精确请求头（x-cdn-auth 等）。
     *
     * 只注册后续文档加载；已加载的页面需要刷新一次才生效。WebView 实例由
     * webview_flutter_android 创建，没有公开引用，只能从 decorView 递归查找；
     * 同一个 WebView 只注册一次（WeakHashMap 去重，不持有额外生命周期）。
     */
    private fun configureWebViewHooksChannel(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            WEBVIEW_HOOKS_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "installDocumentStart" -> {
                    val script = call.argument<String>("script")
                    if (script.isNullOrEmpty()) {
                        result.error("bad_args", "script is empty", null)
                        return@setMethodCallHandler
                    }
                    if (!WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                        result.success(
                            mapOf(
                                "supported" to false,
                                "found" to 0,
                                "installed" to 0,
                            ),
                        )
                        return@setMethodCallHandler
                    }
                    val found = ArrayList<WebView>()
                    try {
                        collectWebViews(window.decorView, found)
                    } catch (_: Throwable) {
                    }
                    var installed = 0
                    for (web in found) {
                        if (earlyHookedWebViews.contains(web)) continue
                        try {
                            WebViewCompat.addDocumentStartJavaScript(web, script, setOf("*"))
                            earlyHookedWebViews.add(web)
                            installed++
                        } catch (_: Throwable) {
                        }
                    }
                    result.success(
                        mapOf(
                            "supported" to true,
                            "found" to found.size,
                            "installed" to installed,
                        ),
                    )
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun collectWebViews(view: View?, out: MutableList<WebView>) {
        if (view == null) return
        if (view is WebView) {
            out.add(view)
            return
        }
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                collectWebViews(view.getChildAt(i), out)
            }
        }
    }

    /**
     * 下载完成通知：独立渠道与独立通道。
     *
     * 与播放器的媒体通知分开，用户可以在系统设置里单独关掉“下载完成”
     * 而不影响通知栏播放控制；点击通知的落点由 Dart 侧决定。
     */
    private fun configureNotifyChannel(flutterEngine: FlutterEngine) {
        val channel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NOTIFY_CHANNEL)
        notifyChannel = channel
        val notifier = DownloadNotifier(this, channel)
        downloadNotifier = notifier
        channel.setMethodCallHandler { call, result -> notifier.handle(call, result) }
        // 冷启动就是从通知点进来的：等 Dart 挂好回调再补发一次
        notifier.deliverPendingIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        downloadNotifier?.deliverPendingIntent(intent)
    }

    /**
     * 把 WebView 里的 Cookie 交给 Dart 侧的下载器与播放代理。
     *
     * 下载器此前只发 Referer / UA，需要登录态的分片会被 CDN 判 403，
     * 而同一地址在 WebView 里能播——差别就是浏览器自己带了 Cookie。
     * 这里只做读取，不写入、不持久化；凭证由 Dart 侧存内存，用完即弃。
     */
    private fun configureCookieChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, COOKIE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "get" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        // CookieManager 只能在主线程访问
                        runOnUiThread {
                            try {
                                val manager = CookieManager.getInstance()
                                manager.setAcceptCookie(true)
                                result.success(manager.getCookie(url))
                            } catch (_: Exception) {
                                // 取不到就按匿名请求继续，不阻断下载
                                result.success(null)
                            }
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /**
     * 自定义 scheme 深链：微信 / QQ / 支付宝 / 运营商一键登录。
     *
     * WebView 自己开不了这些地址，拦下来用户就只会看到“点登录没反应”，
     * 所以交给系统去起对应应用；没有可用应用时返回 false，由 Dart 侧给提示。
     */
    private fun configureExternalChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, EXTERNAL_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrEmpty() || !url.contains("://")) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            // 没有能处理该 scheme 的应用（ActivityNotFoundException）
                            result.success(false)
                        }
                    }

                    "share" -> {
                        // 文件分享：只接受 FileProvider 声明目录内的路径。
                        // 路径不在声明范围时 getUriForFile 会抛
                        // IllegalArgumentException，这里返回 false，
                        // Dart 侧退回复制到 cache/shared 再试一次。
                        val path = call.argument<String>("path")
                        val name = call.argument<String>("name")
                        val mime = call.argument<String>("mime")
                            ?: "application/octet-stream"
                        if (path.isNullOrEmpty()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        result.success(shareFile(path, name, mime))
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /**
     * 用 `ACTION_SEND` 把本地文件交给系统分享面板。
     *
     * 身份走 `FileProvider`（`content://`），不暴露 `file://`：
     * 后者在 Android 7+ 直接触发 `FileUriExposedException`，
     * 也会把真实路径写进对方应用能读到的位置。
     */
    private fun shareFile(path: String, name: String?, mime: String): Boolean {
        return try {
            val file = File(path)
            if (!file.exists()) return false
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                file
            )
            val send = Intent(Intent.ACTION_SEND).apply {
                type = mime
                putExtra(Intent.EXTRA_STREAM, uri)
                putExtra(Intent.EXTRA_TITLE, name ?: file.name)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(send, "分享文件"))
            true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * 用 Android 自带的 HTTP 栈取字节。
     *
     * 为什么需要：有些站点按 TLS / HTTP 栈识别客户端。同一个地址、同样只剩
     * `UA` + `Referer`，ExoPlayer 直连能过，而 Dart 的 `dart:io` 被拦（实测某站点
     * HLS 关掉“边下边播缓存”能播、开启后走 Dart 代理就 403）。
     * `HttpURLConnection` 与 ExoPlayer 用的是同一层 TLS 实现，因此下载改走这里。
     *
     * 只做最小转发：调用方给什么头就发什么头，不猜、不补。
     */
    private fun configureNativeHttpChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NATIVE_HTTP_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "fetch" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        val headers = call.argument<Map<String, String>>("headers")
                            ?: emptyMap()
                        val range = call.argument<String>("range")
                        // 网络请求必须离开主线程
                        Thread {
                            try {
                                val payload = fetchNativeHttp(url, headers, range)
                                runOnUiThread { result.success(payload) }
                            } catch (e: Exception) {
                                Log.i("NerelictHttp", "fetch failed: " + e.javaClass.simpleName)
                                runOnUiThread { result.success(null) }
                            }
                        }.start()
                    }

                    "startStream" -> {
                        val url = call.argument<String>("url")
                        val id = call.argument<Int>("id")
                        val method = call.argument<String>("method")?.uppercase() ?: "GET"
                        if (id == null || url.isNullOrEmpty() ||
                            (method != "GET" && method != "HEAD")
                        ) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        val headers = call.argument<Map<String, String>>("headers")
                            ?: emptyMap()
                        val range = call.argument<String>("range")
                        val connectTimeoutMs =
                            (call.argument<Int>("connectTimeoutMs") ?: 20_000)
                                .coerceIn(100, 120_000)
                        val readTimeoutMs =
                            (call.argument<Int>("readTimeoutMs") ?: 40_000)
                                .coerceIn(100, 120_000)
                        val job = NativeHttpStreamJob(
                            id = id,
                            url = url,
                            method = method,
                            headers = HashMap(headers),
                            range = range,
                            connectTimeoutMs = connectTimeoutMs,
                            readTimeoutMs = readTimeoutMs,
                        )
                        if (nativeHttpStreams.putIfAbsent(id, job) != null) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        val sink = nativeHttpSink
                        if (sink == null) {
                            pendingNativeHttpStreams.add(job)
                        } else {
                            startNativeHttpStream(job, sink)
                        }
                        result.success(true)
                    }

                    "cancelStream" -> {
                        val id = call.argument<Int>("id")
                        val job = if (id == null) null else nativeHttpStreams.remove(id)
                        if (job != null) pendingNativeHttpStreams.remove(job)
                        job?.cancel()
                        result.success(job != null)
                    }

                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, NATIVE_HTTP_STREAM_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, sink: EventChannel.EventSink) {
                    nativeHttpSink = sink
                    while (true) {
                        val job = pendingNativeHttpStreams.poll() ?: break
                        if (nativeHttpStreams[job.id] === job && !job.cancelled.get()) {
                            startNativeHttpStream(job, sink)
                        }
                    }
                }

                override fun onCancel(ignored: Any?) {
                    nativeHttpSink = null
                    pendingNativeHttpStreams.clear()
                    val active = nativeHttpStreams.values.toList()
                    nativeHttpStreams.clear()
                    active.forEach { it.cancel() }
                }
            })
    }

    private fun startNativeHttpStream(
        job: NativeHttpStreamJob,
        sink: EventChannel.EventSink,
    ) {
        Thread(
            { streamNativeHttp(job, sink) },
            "nerelict-http-${job.id}",
        ).start()
    }

    /**
     * 手动跟随重定向并保留真实最终 URI。
     *
     * `HttpURLConnection` 自动跟随重定向后，`conn.url` 仍可能是初始地址；
     * 最后一跳若是相对 Location，后续相对分片就会解析到旧目录。这里逐跳
     * 基于上一跳地址解析 Location，并限制跳数与协议，请求头与 Range 原样保留。
     */
    private fun fetchNativeHttp(
        url: String,
        headers: Map<String, String>,
        range: String?,
    ): Map<String, Any> {
        var currentUrl = URL(url)
        var redirects = 0
        while (true) {
            val protocol = currentUrl.protocol.lowercase()
            if (protocol != "http" && protocol != "https") {
                throw IOException("unsupported protocol: $protocol")
            }
            val conn = (currentUrl.openConnection() as HttpURLConnection).apply {
                connectTimeout = 20_000
                readTimeout = 40_000
                instanceFollowRedirects = false
                requestMethod = "GET"
                headers.forEach { (key, value) -> setRequestProperty(key, value) }
                if (!range.isNullOrEmpty()) setRequestProperty("Range", range)
            }
            try {
                val code = conn.responseCode
                if (code == 301 || code == 302 || code == 303 ||
                    code == 307 || code == 308
                ) {
                    val location = conn.getHeaderField("Location")
                    if (!location.isNullOrBlank()) {
                        if (redirects >= NATIVE_HTTP_MAX_REDIRECTS) {
                            throw IOException("too many redirects")
                        }
                        redirects += 1
                        val next = URL(currentUrl, location.trim())
                        val nextProtocol = next.protocol.lowercase()
                        if (nextProtocol != "http" && nextProtocol != "https") {
                            throw IOException("unsupported redirect protocol: $nextProtocol")
                        }
                        currentUrl = next
                        continue
                    }
                }
                val stream = if (code in 200..299) conn.inputStream else conn.errorStream
                val bytes = stream?.use { it.readBytes() } ?: ByteArray(0)
                return mapOf(
                    "status" to code,
                    "bytes" to bytes,
                    "url" to currentUrl.toString(),
                )
            } finally {
                try {
                    conn.disconnect()
                } catch (_: Exception) {
                }
            }
        }
    }

    /**
     * 单次原生回源：先发响应头，再边读边发正文。
     *
     * 不跟随重定向；跳转由 Dart 侧逐跳解析后重新构造请求头，确保跨源时不会把
     * Cookie / Authorization / X-* 带到新站点。每次请求只建一条连接，不复用
     * 另一次“先取头再取体”的连接。
     */
    private fun streamNativeHttp(
        job: NativeHttpStreamJob,
        sink: EventChannel.EventSink,
    ) {
        var failed = false
        try {
            if (job.cancelled.get()) return
            val currentUrl = URL(job.url)
            val protocol = currentUrl.protocol.lowercase()
            if (protocol != "http" && protocol != "https") {
                throw IOException("unsupported protocol")
            }
            val conn = (currentUrl.openConnection() as HttpURLConnection).apply {
                connectTimeout = job.connectTimeoutMs
                readTimeout = job.readTimeoutMs
                instanceFollowRedirects = false
                requestMethod = job.method
                useCaches = false
                job.headers.forEach { (key, value) ->
                    setRequestProperty(key, value)
                }
                if (!job.range.isNullOrEmpty()) setRequestProperty("Range", job.range)
            }
            job.connection = conn
            if (job.cancelled.get()) {
                conn.disconnect()
                return
            }

            val code = conn.responseCode
            if (job.cancelled.get()) return
            val responseHeaders = HashMap<String, String>()
            for (entry in conn.headerFields.entries) {
                val name = entry.key ?: continue
                val values = entry.value
                if (values != null && values.isNotEmpty()) {
                    responseHeaders[name.lowercase()] = values.joinToString(", ")
                }
            }
            sink.emit(
                hashMapOf(
                    "id" to job.id,
                    "type" to "headers",
                    "status" to code,
                    "url" to job.url,
                    "headers" to responseHeaders,
                ),
            )
            if (job.method == "HEAD") return

            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            if (stream == null) return
            stream.use { input ->
                val buffer = ByteArray(64 * 1024)
                while (!job.cancelled.get()) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (read == 0) continue
                    sink.emit(
                        hashMapOf(
                            "id" to job.id,
                            "type" to "data",
                            "bytes" to buffer.copyOf(read),
                        ),
                    )
                }
            }
        } catch (e: Exception) {
            if (!job.cancelled.get()) {
                failed = true
                val code = if (e is SocketTimeoutException) "timeout" else "io"
                sink.emit(
                    hashMapOf(
                        "id" to job.id,
                        "type" to "error",
                        "code" to code,
                        "message" to e.javaClass.simpleName,
                    ),
                )
            }
        } finally {
            try {
                job.connection?.disconnect()
            } catch (_: Exception) {
            }
            job.connection = null
            nativeHttpStreams.remove(job.id, job)
            if (!job.cancelled.get() && !failed) {
                sink.emit(hashMapOf("id" to job.id, "type" to "end"))
            }
        }
    }

    /**
     * 用 WebView 上下文代取请求头。
     *
     * 为什么需要：Cloudflare 的 `cf_clearance` 带 HttpOnly，`CookieManager.getCookie()`
     * 走的是 JS 可见的那份存储，读不到；而 `shouldInterceptRequest` 拿到的是**真实出站头**，
     * 包含 HttpOnly。这里只抓“某个地址这一次请求的头”，抓完立即销毁 WebView，
     * 不加载页面、不执行页面脚本、不保存任何 Cookie 值。
     */
    private fun configureWebProbeChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WEBPROBE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "captureHeaders" -> {
                        val url = call.argument<String>("url")
                        val ua = call.argument<String>("userAgent")
                        if (url.isNullOrEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        runOnUiThread { captureHeadersViaWebView(url, ua, result) }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun captureHeadersViaWebView(
        url: String,
        ua: String?,
        result: MethodChannel.Result,
    ) {
        var finished = false
        var webView: WebView? = null
        var seenRequests = 0
        var reqsWithCookie = 0
        var pagesLoaded = 0
        var fetchRounds = 0
        var loopStarted = false
        var errorText: String? = null
        var lastFetchResult = ""

        val main = Handler(Looper.getMainLooper())

        // 用 Log.i 而不是 Log.d：部分 ROM（含实测这台）会过滤第三方应用的 debug 日志
        fun log(msg: String) {
            Log.i("NerelictProbe", msg)
        }

        /** 永远回传诊断字段，哪怕没抓到 Cookie——否则 Dart 侧只能看到 null，无从判断。 */
        fun finish(headers: Map<String, String>?) {
            if (finished) return
            finished = true
            log("finish req=$seenRequests withCookie=$reqsWithCookie pages=$pagesLoaded fetches=$fetchRounds")
            val payload = HashMap<String, String>()
            headers?.let { payload.putAll(it) }
            payload["__probeRequests"] = seenRequests.toString()
            payload["__probeWithCookie"] = reqsWithCookie.toString()
            payload["__probePages"] = pagesLoaded.toString()
            payload["__probeFetches"] = fetchRounds.toString()
            // fetch 的真实返回：`ok:403` 说明请求发出去了但被拒，
            // `err:...` 说明连发都没发出去（CSP / 混合内容）。这两种修法完全不同。
            if (lastFetchResult.isNotEmpty()) payload["__probeFetchResult"] = lastFetchResult
            // 该域在 WebView 里到底有没有 cookie：0 表示挑战根本没走完，
            // 大于 0 却仍没带上是另一回事（头被裁）。两者不能混。
            try {
                val parsed = Uri.parse(url)
                val cookieUrl = parsed.scheme + "://" + parsed.host + "/"
                val raw = CookieManager.getInstance().getCookie(cookieUrl) ?: ""
                val count = raw.split(";").count { it.trim().contains("=") }
                payload["__probeDomainCookies"] = count.toString()
            } catch (_: Exception) {
                payload["__probeDomainCookies"] = "-1"
            }
            if (!errorText.isNullOrEmpty()) payload["__probeError"] = errorText!!
            try {
                webView?.let { wv ->
                    wv.stopLoading()
                    (wv.parent as? ViewGroup)?.removeView(wv)
                    wv.destroy()
                }
            } catch (_: Exception) {
            }
            webView = null
            result.success(payload)
        }

        /** evaluateJavascript 回传的是 JSON 字面量，去掉外层引号与转义。 */
        fun decodeJsString(raw: String?): String {
            if (raw.isNullOrEmpty() || raw == "null") return ""
            return try {
                org.json.JSONTokener(raw).nextValue() as? String ?: raw
            } catch (_: Exception) {
                raw
            }
        }

        /**
         * 发一次页面内 fetch。
         *
         * 主框架导航拿不到完整请求头（Cookie 常被略去），子资源请求才有；
         * 另一点是**要允许重复发**：人机验证常常是“页面先显示挑战、几秒后
         * 自动跳回”，只在 onPageFinished 那一刻发一次，正好撞在挑战页上。
         */
        fun startFetch(wv: WebView, round: Int) {
            fetchRounds = round
            val quoted = org.json.JSONObject.quote(url)
            // evaluateJavascript 对 Promise 只会回 `{}`（序列化不了），
            // 所以必须让 JS 把结果写到 window 上，下一轮再来取。
            wv.evaluateJavascript("(window.__nr||'')") { value ->
                val prev = decodeJsString(value)
                if (prev.isNotEmpty() && prev != "pending") lastFetchResult = prev
            }
            // 带上响应体开头：被 Cloudflare 拦下时正文是挑战页，
            // 只看状态码分不出“403 防盗链”和“403 人机验证”。
            val js = "(function(){window.__nr='pending';" +
                "fetch($quoted,{credentials:'include',cache:'no-store'})" +
                ".then(function(r){return r.text().then(function(t){" +
                "window.__nr='ok:'+r.status+':'+t.replace(/\\s+/g,' ').slice(0,120)})})" +
                ".catch(function(e){window.__nr='err:'+e});" +
                "return 'sent'})()"
            log("fetch #$round")
            wv.evaluateJavascript(js) { }
        }

        /** 每 2 秒重试一次 fetch，给挑战页留出自动通过的时间窗。 */
        val fetchLoop = object : Runnable {
            override fun run() {
                if (finished) return
                if (fetchRounds >= 6) return
                val wvm = webView ?: return
                startFetch(wvm, fetchRounds + 1)
                main.postDelayed(this, 2_000)
            }
        }

        fun kickLoop() {
            if (loopStarted) return
            loopStarted = true
            main.postDelayed(fetchLoop, 2_000)
        }

        try {
            val target = Uri.parse(url)
            val host = target.host ?: ""
            val originRoot = "${target.scheme}://$host/"
            val wv = WebView(this)
            webView = wv
            wv.settings.javaScriptEnabled = true
            wv.settings.blockNetworkImage = true
            wv.settings.cacheMode = WebSettings.LOAD_NO_CACHE
            if (!ua.isNullOrEmpty()) wv.settings.userAgentString = ua
            wv.webViewClient = object : WebViewClient() {
                override fun shouldInterceptRequest(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): WebResourceResponse? {
                    val req = request ?: return null
                    val reqUrl = req.url ?: return null
                    if (host.isNotEmpty() && reqUrl.host != host) return null
                    seenRequests++
                    val headers = req.requestHeaders ?: emptyMap()
                    val cookieKey = headers.keys.firstOrNull {
                        it.equals("Cookie", ignoreCase = true)
                    }
                    if (cookieKey != null) reqsWithCookie++
                    log("req #$seenRequests ${reqUrl.path} headers=${headers.size} cookie=${cookieKey != null}")
                    if (cookieKey != null) {
                        finish(HashMap(headers))
                        return null
                    }
                    return null
                }

                override fun onPageFinished(view: WebView?, pageUrl: String?) {
                    super.onPageFinished(view, pageUrl)
                    pagesLoaded++
                    log("onPageFinished #$pagesLoaded")
                    // 先来一轮，之后交给轮询
                    if (view != null && fetchRounds == 0) startFetch(view, 1)
                    kickLoop()
                }
            }
            val root = findViewById<ViewGroup>(android.R.id.content)
            root.addView(wv, ViewGroup.LayoutParams(1, 1))
            log("load $originRoot")
            wv.loadUrl(originRoot)
            main.postDelayed({
                if (!finished && reqsWithCookie == 0) {
                    log("fallback load target")
                    webView?.loadUrl(url)
                }
            }, 5_000)
            main.postDelayed({
                // 收尾前再取一次结果：最后一轮 fetch 可能刚好完成
                val wvm = webView
                if (wvm == null) {
                    finish(null)
                } else {
                    wvm.evaluateJavascript("(window.__nr||'')") { value ->
                        val last = decodeJsString(value)
                        if (last.isNotEmpty() && last != "pending") lastFetchResult = last
                        finish(null)
                    }
                }
            }, 18_000)
        } catch (e: Exception) {
            errorText = e.message ?: e.javaClass.simpleName
            finish(null)
        }
    }

    /**
     * 本地媒体元数据：时长与分辨率。
     *
     * 只读元信息、不解码整段（`MediaMetadataRetriever` 内部按需解析头部），
     * 失败一律回 null，由 Dart 侧标成“读不出元数据”而不是时长 0。
     */
    private fun configureMediaChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "probe" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrEmpty() || !File(path).exists()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        // 元数据读取是阻塞操作，放到工作线程，避免卡住主线程
                        Thread {
                            var retriever: MediaMetadataRetriever? = null
                            try {
                                retriever = MediaMetadataRetriever()
                                retriever.setDataSource(path)
                                val duration = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                                    ?.toLongOrNull() ?: 0L
                                val width = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                                    ?.toIntOrNull() ?: 0
                                val height = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                                    ?.toIntOrNull() ?: 0
                                val payload = mapOf(
                                    "durationMs" to duration,
                                    "width" to width,
                                    "height" to height,
                                )
                                runOnUiThread { result.success(payload) }
                            } catch (_: Exception) {
                                runOnUiThread { result.success(null) }
                            } finally {
                                try {
                                    retriever?.release()
                                } catch (_: Exception) {
                                }
                            }
                        }.start()
                    }

                    "thumbnail" -> {
                        val path = call.argument<String>("path")
                        val outPath = call.argument<String>("outPath")
                        val maxDim = (call.argument<Number>("maxDimension") ?: 384)
                            .toInt().coerceIn(96, 768)
                        if (path.isNullOrEmpty() || outPath.isNullOrEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        // 抽帧与缩放都在工作线程；Android 直接编码为小尺寸 JPEG，
                        // 列表只读这个确定性缓存文件，不在 UI 线程碰解码器
                        Thread {
                            var retriever: MediaMetadataRetriever? = null
                            var decoded: Bitmap? = null
                            var scaled: Bitmap? = null
                            var tmpFile: File? = null
                            try {
                                val input = File(path)
                                if (!input.exists() || input.length() <= 0L) {
                                    throw IllegalStateException("视频文件不存在或为空")
                                }
                                retriever = MediaMetadataRetriever()
                                retriever.setDataSource(path)
                                val durationMs = retriever.extractMetadata(
                                    MediaMetadataRetriever.METADATA_KEY_DURATION
                                )?.toLongOrNull() ?: 0L
                                val posUs = if (durationMs > 0L) {
                                    min(durationMs / 10L, 1000L) * 1000L
                                } else {
                                    0L
                                }
                                val srcW = retriever.extractMetadata(
                                    MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH
                                )?.toIntOrNull() ?: 0
                                val srcH = retriever.extractMetadata(
                                    MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT
                                )?.toIntOrNull() ?: 0
                                val rotation = retriever.extractMetadata(
                                    MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION
                                )?.toIntOrNull() ?: 0
                                val normalLandscape = rotation != 90 && rotation != 270
                                if (Build.VERSION.SDK_INT >= 27 &&
                                    normalLandscape && srcW > 0 && srcH > 0
                                ) {
                                    val ratio = min(
                                        1.0,
                                        maxDim.toDouble() / max(srcW, srcH).toDouble()
                                    )
                                    val dstW = max(1, (srcW * ratio).roundToInt())
                                    val dstH = max(1, (srcH * ratio).roundToInt())
                                    decoded = retriever.getScaledFrameAtTime(
                                        posUs,
                                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                        dstW,
                                        dstH,
                                    )
                                }
                                if (decoded == null) {
                                    decoded = retriever.getFrameAtTime(
                                        posUs,
                                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                    ) ?: retriever.frameAtTime
                                }
                                val frame = decoded
                                    ?: throw IllegalStateException("没有可解码的视频画面")
                                val finalBitmap: Bitmap
                                if (max(frame.width, frame.height) > maxDim) {
                                    val ratio = maxDim.toDouble() /
                                        max(frame.width, frame.height).toDouble()
                                    val w = max(1, (frame.width * ratio).roundToInt())
                                    val h = max(1, (frame.height * ratio).roundToInt())
                                    scaled = Bitmap.createScaledBitmap(frame, w, h, true)
                                    finalBitmap = scaled ?: frame
                                } else {
                                    finalBitmap = frame
                                }
                                val out = File(outPath)
                                out.parentFile?.mkdirs()
                                val tmp = File("$outPath.tmp")
                                tmpFile = tmp
                                if (tmp.exists()) tmp.delete()
                                FileOutputStream(tmp).use { stream ->
                                    if (!finalBitmap.compress(
                                            Bitmap.CompressFormat.JPEG, 82, stream
                                        )
                                    ) {
                                        throw IOException("封面编码失败")
                                    }
                                    stream.flush()
                                }
                                if (!tmp.renameTo(out)) {
                                    if (out.exists()) out.delete()
                                    if (!tmp.renameTo(out)) {
                                        throw IOException("封面缓存落盘失败")
                                    }
                                }
                                tmpFile = null
                                runOnUiThread { result.success(outPath) }
                            } catch (_: Exception) {
                                runOnUiThread { result.success(null) }
                            } finally {
                                try {
                                    retriever?.release()
                                } catch (_: Exception) {
                                }
                                try {
                                    if (tmpFile != null && tmpFile.exists()) tmpFile.delete()
                                } catch (_: Exception) {
                                }
                                try {
                                    if (scaled != null && scaled !== decoded) scaled.recycle()
                                    decoded?.recycle()
                                } catch (_: Exception) {
                                }
                            }
                        }.start()
                    }

                    "imageThumbnail" -> {
                        val path = call.argument<String>("path")
                        val outPath = call.argument<String>("outPath")
                        val maxDim = (call.argument<Number>("maxDimension") ?: 384)
                            .toInt().coerceIn(96, 768)
                        if (path.isNullOrEmpty() || outPath.isNullOrEmpty()) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        // 相册缩略图：只读尺寸→inSampleSize 降采样→EXIF 方向→缩放→小 JPEG
                        Thread {
                            var decoded: Bitmap? = null
                            var oriented: Bitmap? = null
                            var scaled: Bitmap? = null
                            var tmpFile: File? = null
                            try {
                                val input = File(path)
                                if (!input.exists() || input.length() <= 0L) {
                                    throw IllegalStateException("图片不存在或为空")
                                }
                                val bounds = BitmapFactory.Options().apply {
                                    inJustDecodeBounds = true
                                }
                                BitmapFactory.decodeFile(path, bounds)
                                val srcW = bounds.outWidth
                                val srcH = bounds.outHeight
                                if (srcW <= 0 || srcH <= 0) {
                                    throw IllegalStateException("无法识别图片尺寸")
                                }
                                var sample = 1
                                while (max(srcW / sample, srcH / sample) > maxDim * 2 &&
                                    sample < 64
                                ) {
                                    sample *= 2
                                }
                                val options = BitmapFactory.Options().apply {
                                    inSampleSize = sample
                                    inPreferredConfig = Bitmap.Config.ARGB_8888
                                }
                                val decodedBitmap = BitmapFactory.decodeFile(path, options)
                                    ?: throw IllegalStateException("图片解码失败")
                                decoded = decodedBitmap
                                val orientation = try {
                                    ExifInterface(path).getAttributeInt(
                                        ExifInterface.TAG_ORIENTATION,
                                        ExifInterface.ORIENTATION_NORMAL,
                                    )
                                } catch (_: Exception) {
                                    ExifInterface.ORIENTATION_NORMAL
                                }
                                val matrix = Matrix()
                                when (orientation) {
                                    ExifInterface.ORIENTATION_FLIP_HORIZONTAL ->
                                        matrix.postScale(-1f, 1f)
                                    ExifInterface.ORIENTATION_ROTATE_180 ->
                                        matrix.postRotate(180f)
                                    ExifInterface.ORIENTATION_FLIP_VERTICAL ->
                                        matrix.postScale(1f, -1f)
                                    ExifInterface.ORIENTATION_TRANSPOSE -> {
                                        matrix.postRotate(90f)
                                        matrix.postScale(-1f, 1f)
                                    }
                                    ExifInterface.ORIENTATION_ROTATE_90 ->
                                        matrix.postRotate(90f)
                                    ExifInterface.ORIENTATION_TRANSVERSE -> {
                                        matrix.postRotate(270f)
                                        matrix.postScale(-1f, 1f)
                                    }
                                    ExifInterface.ORIENTATION_ROTATE_270 ->
                                        matrix.postRotate(270f)
                                }
                                val base: Bitmap = if (!matrix.isIdentity) {
                                    oriented = Bitmap.createBitmap(
                                        decodedBitmap, 0, 0,
                                        decodedBitmap.width, decodedBitmap.height,
                                        matrix, true,
                                    )
                                    oriented!!
                                } else {
                                    decodedBitmap
                                }
                                val maxSide = max(base.width, base.height)
                                val finalBitmap: Bitmap = if (maxSide > maxDim) {
                                    val ratio = maxDim.toDouble() / maxSide.toDouble()
                                    val dstW = max(1, (base.width * ratio).roundToInt())
                                    val dstH = max(1, (base.height * ratio).roundToInt())
                                    scaled = Bitmap.createScaledBitmap(base, dstW, dstH, true)
                                    scaled!!
                                } else {
                                    base
                                }
                                val out = File(outPath)
                                out.parentFile?.mkdirs()
                                val tmp = File("$outPath.tmp")
                                tmpFile = tmp
                                if (tmp.exists()) tmp.delete()
                                FileOutputStream(tmp).use { stream ->
                                    if (!finalBitmap.compress(
                                            Bitmap.CompressFormat.JPEG, 82, stream
                                        )
                                    ) {
                                        throw IOException("缩略图编码失败")
                                    }
                                    stream.flush()
                                }
                                if (!tmp.renameTo(out)) {
                                    if (out.exists()) out.delete()
                                    if (!tmp.renameTo(out)) {
                                        throw IOException("缩略图缓存落盘失败")
                                    }
                                }
                                tmpFile = null
                                runOnUiThread { result.success(outPath) }
                            } catch (_: Throwable) {
                                runOnUiThread { result.success(null) }
                            } finally {
                                try {
                                    if (tmpFile != null && tmpFile!!.exists()) tmpFile!!.delete()
                                } catch (_: Throwable) {
                                }
                                try {
                                    if (scaled != null && scaled !== decoded && scaled !== oriented) {
                                        scaled!!.recycle()
                                    }
                                    if (oriented != null && oriented !== decoded) {
                                        oriented!!.recycle()
                                    }
                                    if (decoded != null && !decoded!!.isRecycled) {
                                        decoded!!.recycle()
                                    }
                                } catch (_: Throwable) {
                                }
                            }
                        }.start()
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /** Nerelict 播放器：通知栏媒体控制、音频焦点、亮度、PIP、截帧、分享。 */
    private fun configurePlayerChannel(flutterEngine: FlutterEngine) {
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYER_CHANNEL)
        val platform = PlayerPlatform(this, channel)
        playerPlatform = platform
        // 0.12.0：原生播放内核（唯一的 ExoPlayer），悬浮窗与 Flutter 播放页共用
        val engine = NativePlayerEngine(this, flutterEngine)
        nativePlayerEngine = engine
        platform.attachNativeEngine(engine)
        channel.setMethodCallHandler { call, result -> platform.handle(call, result) }
    }

    override fun onDestroy() {
        playerPlatform?.dispose()
        playerPlatform = null
        nativePlayerEngine?.dispose()
        nativePlayerEngine = null
        super.onDestroy()
    }

    /**
     * PiP 状态回报给 Flutter：进入时只画播放画面，退出时恢复完整界面。
     *
     * 画中画只是播放器菜单里的手动选项，不再接管首页键——切后台要继续播放靠的是
     * `PlaybackService` 的 mediaPlayback 前台服务，而不是把整个界面缩成小窗。
     */
    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        playerPlatform?.notifyPipChanged(isInPictureInPictureMode)
    }

    /**
     * 屏幕常亮：FLAG_KEEP_SCREEN_ON 只在窗口可见时生效，
     * 不需要 WAKE_LOCK 权限，也不会阻止用户按电源键锁屏。
     */
    private fun configureScreenChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SCREEN_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepAwake" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(true)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /**
     * APK 安装：能力探测 / 静默安装 / 选择安装包安装 / 未知来源授权页。
     * 静默安装需要系统权限或 root，能力不足时自动回退系统安装器。
     */
    /** 网络类型：仅 Wi-Fi 下载门控用，不读 SSID */
    private fun configureNetworkChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isWifi" -> result.success(isWifi())
                    else -> result.notImplemented()
                }
            }
    }

    private fun isWifi(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        } catch (_: Exception) {
            false
        }
    }

    private fun configureInstallChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, INSTALL_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "capability" -> Thread {
                        val cap = ApkInstaller.capability(this)
                        post {
                            result.success(
                                mapOf(
                                    "privileged" to cap.privileged,
                                    "root" to cap.root,
                                    "canSilent" to cap.canSilent,
                                    "detail" to cap.detail
                                )
                            )
                        }
                    }.start()

                    "install" -> {
                        val path = call.argument<String>("path")
                        val silent = call.argument<Boolean>("silent") ?: true
                        if (path.isNullOrEmpty()) {
                            result.error("BAD_ARG", "安装包路径为空", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            val res = ApkInstaller.install(this, path, silent)
                            post { result.success(res) }
                        }.start()
                    }

                    "pickAndInstall" -> pickApk(result)

                    "openUnknownSources" -> {
                        ApkInstaller.openUnknownSourcesSettings(this)
                        result.success(true)
                    }

                    "appVersion" -> result.success(
                        mapOf(
                            "versionName" to (packageManager
                                .getPackageInfo(packageName, 0).versionName ?: ""),
                            "versionCode" to (if (android.os.Build.VERSION.SDK_INT >= 28) {
                                packageManager.getPackageInfo(packageName, 0).longVersionCode
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getPackageInfo(packageName, 0).versionCode.toLong()
                            })
                        )
                    )

                    else -> result.notImplemented()
                }
            }
    }

    private fun pickApk(result: MethodChannel.Result) {
        if (pendingApkResult != null) {
            result.error("BUSY", "已有安装请求在处理", null)
            return
        }
        pendingApkResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/vnd.android.package-archive"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            startActivityForResult(intent, REQ_PICK_APK)
        } catch (e: Exception) {
            pendingApkResult = null
            result.error("NO_PICKER", e.message ?: "无法打开文件选择器", null)
        }
    }

    private fun handlePickApk(resultCode: Int, data: Intent?) {
        val pending = pendingApkResult ?: return
        pendingApkResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.success(mapOf("ok" to false, "mode" to "none", "message" to "已取消"))
            return
        }
        Thread {
            try {
                val name = queryDisplayName(uri) ?: "selected.apk"
                val dir = File(cacheDir, "apk_install").apply { mkdirs() }
                val target = File(dir, "${System.currentTimeMillis()}_$name")
                contentResolver.openInputStream(uri)?.use { input ->
                    target.outputStream().use { out -> input.copyTo(out, 64 * 1024) }
                } ?: throw IllegalStateException("无法读取所选文件")
                // 这个入口只用于安装本应用的更新包，别的 APK 直接拒绝
                val archive = packageManager.getPackageArchiveInfo(target.absolutePath, 0)
                val apkPackage = archive?.packageName
                if (apkPackage != packageName) {
                    target.delete()
                    post {
                        pending.success(
                            mapOf(
                                "ok" to false,
                                "mode" to "none",
                                "message" to "所选安装包不是本应用（${apkPackage ?: "无法识别"}）"
                            )
                        )
                    }
                    return@Thread
                }
                val res = ApkInstaller.install(this, target.absolutePath, true)
                // 系统安装器分支已把文件复制到 cache/shared，这里可以安全清理
                target.delete()
                post { pending.success(res) }
            } catch (e: Exception) {
                post {
                    pending.success(
                        mapOf(
                            "ok" to false,
                            "mode" to "none",
                            "message" to (e.message ?: "读取安装包失败")
                        )
                    )
                }
            }
        }.start()
    }

    private fun queryDisplayName(uri: Uri): String? = try {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
    } catch (_: Exception) {
        null
    }

    private fun configureMp4Channel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MP4_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "convert" -> {
                        val path = call.argument<String>("path")
                        // 音轨被拆成独立流时多带一条音轨路径，原生侧做双输入归并
                        val audioPath = call.argument<String>("audioPath")
                        if (path.isNullOrEmpty()) {
                            result.error("BAD_ARG", "源文件路径为空", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            try {
                                val out = Mp4Converter.convert(path, audioPath)
                                post { result.success(out) }
                            } catch (e: Exception) {
                                post {
                                    result.error(
                                        "CONVERT_FAILED",
                                        e.message ?: "转换失败",
                                        null
                                    )
                                }
                            }
                        }.start()
                    }

                    // 用系统解码器读一下产物，用于确认生成的 mp4 确实可解析
                    "info" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrEmpty()) {
                            result.error("BAD_ARG", "路径为空", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            val retriever = MediaMetadataRetriever()
                            try {
                                retriever.setDataSource(path)
                                val duration = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                                    ?.toLongOrNull() ?: 0L
                                val width = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                                    ?.toIntOrNull() ?: 0
                                val height = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                                    ?.toIntOrNull() ?: 0
                                val hasAudio = retriever
                                    .extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) == "yes"
                                val frame: Bitmap? = retriever.frameAtTime
                                post {
                                    result.success(
                                        mapOf(
                                            "durationMs" to duration,
                                            "width" to width,
                                            "height" to height,
                                            "hasFrame" to (frame != null),
                                            "hasAudio" to hasAudio
                                        )
                                    )
                                    frame?.recycle()
                                }
                            } catch (e: Exception) {
                                post { result.error("INFO_FAILED", e.message ?: "无法解析", null) }
                            } finally {
                                try {
                                    retriever.release()
                                } catch (_: Exception) {
                                }
                            }
                        }.start()
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /** 用户自选下载位置：系统目录选择器 + 成品导出（SAF，无需存储权限）。 */
    private fun configureStorageChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickDirectory" -> pickDirectory(result)
                    "exportFile" -> exportFile(call, result)
                    "allFilesAccess" -> result.success(hasAllFilesAccess())
                    "openAllFilesSettings" -> result.success(openAllFilesSettings())
                    "externalRoot" -> result.success(
                        Environment.getExternalStorageDirectory()?.absolutePath
                    )
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * “所有文件访问权限”是否已授予。
     *
     * Android 11+ 用 `Environment.isExternalStorageManager()` 判断；
     * 低版本没有这个限制，恒为 true。
     */
    private fun hasAllFilesAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                Environment.isExternalStorageManager()
            } catch (_: Exception) {
                false
            }
        } else {
            true
        }

    /**
     * 跳到系统的“所有文件访问权限”开关。
     *
     * 先试应用自己的那一页，部分国产 ROM 没有实现，退回通用列表页；
     * 都打不开就返回 false，由 Dart 侧提示手动去找。
     */
    private fun openAllFilesSettings(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return true
        val direct = Intent(
            Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
            Uri.parse("package:$packageName")
        )
        try {
            startActivity(direct)
            return true
        } catch (_: Exception) {
        }
        return try {
            startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun pickDirectory(result: MethodChannel.Result) {
        if (pendingDirResult != null) {
            result.error("BUSY", "已有目录选择请求", null)
            return
        }
        pendingDirResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
            )
        }
        try {
            startActivityForResult(intent, REQ_PICK_DIR)
        } catch (e: Exception) {
            pendingDirResult = null
            result.error("NO_PICKER", e.message ?: "无法打开目录选择器", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQ_PICK_DIR -> handlePickDirectory(resultCode, data)
            REQ_PICK_APK -> handlePickApk(resultCode, data)
        }
    }

    private fun handlePickDirectory(resultCode: Int, data: Intent?) {
        val pending = pendingDirResult ?: return
        pendingDirResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.success(null)
            return
        }
        try {
            try {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
            } catch (_: Exception) {
                // 部分系统不授予持久权限，仍尝试当次使用
            }
            val name = runCatching {
                val id = DocumentsContract.getTreeDocumentId(uri)
                id.substringAfterLast(':').substringAfterLast('/').ifEmpty { "已选目录" }
            }.getOrDefault("已选目录")
            pending.success(mapOf("uri" to uri.toString(), "name" to name))
        } catch (e: Exception) {
            pending.error("PICK_FAILED", e.message ?: "目录授权失败", null)
        }
    }

    private fun exportFile(call: MethodCall, result: MethodChannel.Result) {
        val uriStr = call.argument<String>("uri")
        val path = call.argument<String>("path")
        val name = call.argument<String>("name")
        if (uriStr.isNullOrEmpty() || path.isNullOrEmpty() || name.isNullOrEmpty()) {
            result.error("BAD_ARG", "参数不完整", null)
            return
        }
        Thread {
            try {
                val treeUri = Uri.parse(uriStr)
                val treeId = DocumentsContract.getTreeDocumentId(treeUri)
                val parent = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeId)
                val mime = if (name.endsWith(".mp4", true)) "video/mp4" else "video/mp2t"
                val target = DocumentsContract.createDocument(
                    contentResolver, parent, mime, name
                ) ?: throw IllegalStateException("无法在所选目录创建文件")
                contentResolver.openOutputStream(target, "w")?.use { out ->
                    File(path).inputStream().use { src -> src.copyTo(out) }
                } ?: throw IllegalStateException("无法写入所选目录")
                post { result.success(true) }
            } catch (_: Exception) {
                post { result.success(false) }
            }
        }.start()
    }

    private fun post(block: () -> Unit) {
        Handler(Looper.getMainLooper()).post(block)
    }
}
