package com.nerelict.nerelict

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 下载完成通知。
 *
 * 为什么单开一个渠道：播放器的媒体通知（`nerelict_player_media`）常年常驻，
 * 也让用户能在系统设置里单独关掉「下载完成」这类打扰，而不必连播放控制一起关。
 *
 * 三条约定：
 * - 一批完成 / 失败合成**一条**通知，只给数量，不逐条刷；
 * - 文案里不出现路径与地址：通知会出现在锁屏上，没必要把用户在存什么暴露出去；
 * - 点击通知把「落在下载页」的意图交给 Dart（`openDownloads`），
 *   页面层级由 Flutter 自己决定，原生不越权去起 Activity。
 */
class DownloadNotifier(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    companion object {
        /** 与 `lib/services/download_notify.dart` 里的渠道 ID 一致。 */
        const val CHANNEL_ID = "nerelict_downloads"

        /** 与播放器媒体通知（8801）分开，互不干扰。 */
        const val NOTIFICATION_ID = 8802

        /** MainActivity 用它判断「这次启动是点通知进来的」。 */
        const val EXTRA_OPEN_DOWNLOADS = "open_downloads"

        private const val REQ_NOTIFICATION = 2003
    }

    private val manager =
        activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "permission" -> result.success(hasPermission())
                "requestPermission" -> {
                    requestPermission()
                    // 系统对话框是异步的，这一轮几乎总是 false；Dart 侧只把它当状态
                    result.success(hasPermission())
                }
                "notify" -> {
                    val done = (call.argument<Number>("done") ?: 0).toInt()
                    val failed = (call.argument<Number>("failed") ?: 0).toInt()
                    post(done, failed)
                    result.success(true)
                }
                "cancel" -> {
                    manager.cancel(NOTIFICATION_ID)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("NOTIFY_FAILED", e.message ?: "通知发送失败", null)
        }
    }

    private fun hasPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (hasPermission()) return
        activity.requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_NOTIFICATION,
        )
    }

    /** 通知渠道：低优先级、不出声、不出横幅，只安静地待在通知栏里。 */
    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val c = NotificationChannel(
            CHANNEL_ID,
            "下载完成",
            NotificationManager.IMPORTANCE_LOW,
        )
        c.description = "下载任务完成后汇总提示，点击可回到下载页"
        c.setSound(null, null)
        c.enableVibration(false)
        manager.createNotificationChannel(c)
    }

    private fun post(done: Int, failed: Int) {
        if (done <= 0 && failed <= 0) return
        // 没授权就什么都不做：静默降级，不影响下载本身
        if (!hasPermission()) return
        ensureChannel()

        val title: String
        val text: String
        when {
            done > 0 && failed > 0 -> {
                title = "下载部分失败"
                text = "$done 个已完成，$failed 个失败"
            }
            failed > 0 -> {
                title = "下载失败"
                text = if (failed == 1) "1 个任务没有完成" else "$failed 个任务没有完成"
            }
            done == 1 -> {
                title = "下载完成"
                text = "1 个文件已保存到下载目录"
            }
            else -> {
                title = "下载完成"
                text = "$done 个文件已保存到下载目录"
            }
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(activity, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(activity)
        }

        val notification = builder
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(openDownloadsIntent())
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .build()

        try {
            manager.notify(NOTIFICATION_ID, notification)
        } catch (_: Exception) {
            // 渠道被用户关掉时 notify 会静默失败，这是预期行为
        }
    }

    /**
     * 点击通知回到应用并落在下载页。
     *
     * 用 `SINGLE_TOP` 而不是新起一个任务：用户回到的是原来那个界面，
     * 播放器、网页状态都还在；页面切换交给 Dart 侧完成。
     */
    private fun openDownloadsIntent(): PendingIntent {
        val intent = Intent(activity, activity.javaClass).apply {
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(EXTRA_OPEN_DOWNLOADS, true)
        }
        return PendingIntent.getActivity(
            activity,
            NOTIFICATION_ID,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    /** 冷启动时若入口就是这条通知，等 Flutter 挂好回调再发一次。 */
    fun deliverPendingIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(EXTRA_OPEN_DOWNLOADS, false) != true) return
        intent.removeExtra(EXTRA_OPEN_DOWNLOADS)
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            try {
                channel.invokeMethod("openDownloads", null)
            } catch (_: Exception) {
            }
        }, 1200)
    }
}
