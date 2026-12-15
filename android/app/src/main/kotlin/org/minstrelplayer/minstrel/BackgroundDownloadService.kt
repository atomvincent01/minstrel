package org.minstrelplayer.minstrel

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Keeps the Dart writer running and stages paired satellite ranges during its grant. */
class BackgroundDownloadService : Service() {
    private companion object {
        const val CHANNEL = "org.minstrelplayer.downloads"
        const val NOTIFICATION_ID = 1125
        const val STOP = "org.minstrelplayer.downloads.STOP"
        const val LIMIT_MS = 30 * 60 * 1000L
    }

    /** The application owns the channel even when Android Auto is the only client. */
    internal class Controller(app: Application, messenger: BinaryMessenger) {
        private val channel = MethodChannel(messenger, "org.minstrelplayer/backgroundDownloads")
        private val pending = mutableListOf<MethodChannel.Result>()
        private var running: BackgroundDownloadService? = null

        init {
            channel.setMethodCallHandler { call, result ->
                when {
                    call.method == "fetchRange" -> running?.fetchRange(call, result) ?: result.success(null)
                    call.method == "cancelRange" -> {
                        running?.transfer?.takeIf { it.file.path == call.arguments }?.cancel()
                        result.success(null)
                    }
                    call.method != "setActive" -> result.notImplemented()
                    call.arguments != true -> {
                        running?.stopSelf()
                        complete(null)
                        result.success(false)
                    }
                    running != null -> result.success(true)
                    else -> {
                        pending.add(result)
                        if (pending.size == 1) start(app)
                    }
                }
            }
        }

        private fun start(app: Application) {
            val intent = Intent(app, BackgroundDownloadService::class.java)
            val component = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) app.startForegroundService(intent)
                else app.startService(intent)
            } catch (_: IllegalStateException) {
                // Android can deny a start after the screen or car disconnects.
                null
            } catch (_: SecurityException) {
                null
            }
            if (component == null) complete(null)
        }

        // A transfer can end before onStartCommand. Always promote promptly,
        // but only grant the request if Dart still has work for us.
        fun complete(service: BackgroundDownloadService?) {
            if (service == null) running?.transfer?.cancel()
            running = service
            for (result in pending) result.success(service != null)
            pending.clear()
        }

        val requested get() = pending.isNotEmpty()

        fun expired(service: BackgroundDownloadService) {
            if (running !== service) return
            complete(null)
            channel.invokeMethod("expired", null)
        }
    }

    private val controller get() = (application as MinstrelApplication).backgroundDownloads
    private val main = Handler(Looper.getMainLooper())
    private val timeout = Runnable { expire() }
    private var wakeLock: PowerManager.WakeLock? = null
    private var transfer: SatelliteRange? = null

    private fun fetchRange(call: MethodCall, result: MethodChannel.Result) {
        val path = (call.arguments as? Map<*, *>)?.get("file") as? String
        if (path == null || !path.endsWith(".range") || transfer != null) return result.success(null)
        val task = SatelliteRange(File(path))
        transfer = task
        Thread {
            val headers = try {
                download(task, call)
            } catch (_: Exception) {
                // Permissions and network availability can change during handoff.
                null
            }
            main.post {
                transfer = null
                result.success(headers)
            }
        }.start()
    }

    private fun download(task: SatelliteRange, call: MethodCall): Map<String, String>? {
        if (task.file.canonicalFile.parentFile != File(filesDir, "music-cache").canonicalFile) return null
        val manager = getSystemService(ConnectivityManager::class.java) ?: return null
        val network = manager.activeNetwork ?: return null
        if (call.argument<Boolean>("cellular") != true) {
            val caps = manager.getNetworkCapabilities(network) ?: return null
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            ) return null
        }
        // Bind to the checked route so a Wi-Fi loss cannot silently switch to mobile data.
        return task.fetch(
            call.argument<String>("url") ?: return null,
            call.argument<Map<String, String>>("headers") ?: return null,
            call.argument<ByteArray>("certificate") ?: return null,
            call.argument<Number>("length")?.toLong() ?: return null,
            network::openConnection,
        )
    }

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            expire()
        } else if (wakeLock == null) {
            try {
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                if (controller.requested) {
                    val power = getSystemService(POWER_SERVICE) as PowerManager
                    wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Minstrel:Downloads").apply {
                        acquire(LIMIT_MS)
                    }
                    main.postDelayed(timeout, LIMIT_MS)
                    controller.complete(this)
                } else {
                    stopSelf()
                }
            } catch (_: RuntimeException) {
                // Permission or foreground eligibility can change during launch.
                controller.complete(null)
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) = expire()

    private fun expire() {
        controller.expired(this)
        stopSelf()
    }

    override fun onDestroy() {
        // Keep the worker's final channel reply even if the service has ended.
        main.removeCallbacks(timeout)
        wakeLock?.let { if (it.isHeld) it.release() }
        controller.expired(this)
        super.onDestroy()
    }

    private fun notification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "Downloads", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 0, Intent(this, javaClass).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_minstrel)
            .setContentTitle("Downloading music for offline playback")
            .setContentIntent(open)
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Stop background downloads", stop)
            .build()
    }
}
