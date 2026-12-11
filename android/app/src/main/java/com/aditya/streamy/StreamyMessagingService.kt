package com.aditya.streamy

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

class StreamyMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        (application as? StreamyApp)?.workspace?.setFcmToken(token)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        val playRequestId = message.data["playRequestId"]
        val url = message.data["url"] ?: return

        val app = application as? StreamyApp
        // When Streamy is open and synced, the live WebSocket subscription already opens the title.
        if (app != null && app.workspace.isSyncRunning.value && app.workspace.isAppInForeground) {
            app.workspace.handlePlayNotification(playRequestId, url)
            return
        }

        ensurePlayChannel(this)
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(EXTRA_PLAY_REQUEST_ID, playRequestId)
            putExtra(EXTRA_PLAY_URL, url)
        }
        val pending = PendingIntent.getActivity(
            this,
            (playRequestId ?: url).hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val title = message.notification?.title ?: "Play on this device"
        val body = message.notification?.body ?: "Tap to open in streaming app"

        val notification = NotificationCompat.Builder(this, CHANNEL_PLAY_ON_DEVICE)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()

        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify((playRequestId ?: url).hashCode(), notification)
    }

    companion object {
        const val CHANNEL_PLAY_ON_DEVICE = "play_on_device"
        const val EXTRA_PLAY_REQUEST_ID = "playRequestId"
        const val EXTRA_PLAY_URL = "url"

        fun ensurePlayChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_PLAY_ON_DEVICE) != null) return
            val channel = NotificationChannel(
                CHANNEL_PLAY_ON_DEVICE,
                "Play on This Device",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Notifications when another Streamy device sends a title to open here."
            }
            manager.createNotificationChannel(channel)
        }

        fun fetchTokenIfConfigured(context: Context, onToken: (String) -> Unit) {
            runCatching {
                if (FirebaseApp.getApps(context).isEmpty()) {
                    FirebaseApp.initializeApp(context) ?: return
                }
                FirebaseMessaging.getInstance().token.addOnSuccessListener { token ->
                    if (!token.isNullOrBlank()) onToken(token)
                }
            }
        }
    }
}
