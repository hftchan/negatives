package local.lrhost.negatives.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import local.lrhost.negatives.MainActivity
import local.lrhost.negatives.NegativesApplication

/**
 * Android 17 compliant foregroundServiceType="dataSync" service.
 * Keeps large RAW downloads & multi-lane 24MP batch exports running at full speed in the background
 * and while the screen is locked — with a live progress notification and Pause/Stop action.
 */
class TransferService : Service() {
    companion object {
        const val CHANNEL_ID = "negatives_transfers"
        const val NOTIF_ID = 3201
        const val ACTION_UPDATE = "local.lrhost.negatives.TRANSFER_UPDATE"
        const val ACTION_STOP = "local.lrhost.negatives.TRANSFER_STOP"
        const val ACTION_PAUSE_USER = "local.lrhost.negatives.TRANSFER_PAUSE_USER"
        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        const val EXTRA_DONE = "done"
        const val EXTRA_TOTAL = "total"

        fun update(context: Context, title: String, text: String, done: Int, total: Int) {
            val intent = Intent(context, TransferService::class.java).apply {
                action = ACTION_UPDATE
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_DONE, done)
                putExtra(EXTRA_TOTAL, total)
            }
            runCatching { context.startForegroundService(intent) }
        }

        fun stop(context: Context) {
            runCatching {
                context.startService(Intent(context, TransferService::class.java).apply { action = ACTION_STOP })
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        val mgr = getSystemService(NotificationManager::class.java)
        val ch = NotificationChannel(CHANNEL_ID, "Film Transfers & Exports", NotificationManager.IMPORTANCE_LOW).apply {
            description = "Live progress for RAW film downloads and batch exports"
            setShowBadge(false)
        }
        mgr.createNotificationChannel(ch)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_PAUSE_USER -> {
                (application as? NegativesApplication)?.appState?.pauseAllBackgroundWork()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val title = intent?.getStringExtra(EXTRA_TITLE) ?: "Negatives"
                val text = intent?.getStringExtra(EXTRA_TEXT) ?: "Working in background…"
                val done = intent?.getIntExtra(EXTRA_DONE, 0) ?: 0
                val total = intent?.getIntExtra(EXTRA_TOTAL, 0) ?: 0
                val notif = buildNotification(title, text, done, total)
                if (Build.VERSION.SDK_INT >= 34) {
                    startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
                } else {
                    startForeground(NOTIF_ID, notif)
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun buildNotification(title: String, text: String, done: Int, total: Int): Notification {
        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val pauseIntent = PendingIntent.getService(
            this, 1,
            Intent(this, TransferService::class.java).apply { action = ACTION_PAUSE_USER },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openIntent)
            .setProgress(total.coerceAtLeast(1), done.coerceIn(0, total.coerceAtLeast(1)), total <= 0)
            .addAction(android.R.drawable.ic_media_pause, "Pause", pauseIntent)
            .build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
