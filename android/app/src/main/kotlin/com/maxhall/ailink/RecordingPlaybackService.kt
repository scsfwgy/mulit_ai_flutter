package com.maxhall.ailink

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel

/** Playback only. No microphone, filenames, or transcript content in the media notification. */
class RecordingPlaybackService : Service() {
    companion object {
        private const val CHANNEL = "recording_playback"
        private const val ID = 8431
        private var channel: MethodChannel? = null
        private var started = false

        fun attach(context: Context, bridge: MethodChannel) {
            channel = bridge
            bridge.setMethodCallHandler { call, result ->
                when (call.method) {
                    "playback" -> {
                        val speed = call.argument<Double>("speed") ?: 0.0
                        if (speed > 0 || started) {
                            val intent = Intent(context, RecordingPlaybackService::class.java)
                                .putExtra("label", call.argument<String>("label"))
                                .putExtra("position", call.argument<Number>("position")?.toLong() ?: 0L)
                                .putExtra("duration", call.argument<Number>("duration")?.toLong() ?: 0L)
                                .putExtra("speed", speed.toFloat())
                            try {
                                if (Build.VERSION.SDK_INT >= 26 && !started) {
                                    context.startForegroundService(intent)
                                } else {
                                    context.startService(intent)
                                }
                                started = true
                            } catch (_: RuntimeException) {
                                // OS background restrictions must not interrupt local playback.
                            }
                        }
                    }
                    "close" -> stop(context)
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            }
        }

        private fun stop(context: Context) {
            if (started) context.stopService(Intent(context, RecordingPlaybackService::class.java))
            started = false
        }

        fun detach(context: Context) {
            channel?.setMethodCallHandler(null)
            channel = null
            stop(context)
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val expire = Runnable { stopSelf() }
    private lateinit var session: MediaSession

    override fun onBind(intent: Intent?) = null

    override fun onCreate() {
        super.onCreate()
        session = MediaSession(this, CHANNEL)
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() { channel?.invokeMethod("play", null) }
            override fun onPause() { channel?.invokeMethod("pause", null) }
            override fun onFastForward() { channel?.invokeMethod("forward", null) }
            override fun onRewind() { channel?.invokeMethod("back", null) }
            override fun onSeekTo(pos: Long) { channel?.invokeMethod("seek", pos) }
        })
        session.isActive = true
    }

    private fun action(name: String, icon: Int): Notification.Action {
        val intent = Intent(this, RecordingPlaybackService::class.java).setAction(name)
        val pending = PendingIntent.getService(this, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        return Notification.Action.Builder(icon, name, pending).build()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) return START_NOT_STICKY
        intent.action?.let {
            channel?.invokeMethod(it, null)
            return START_NOT_STICKY
        }
        val label = intent.getStringExtra("label") ?: "AI Link"
        val speed = intent.getFloatExtra("speed", 0f)
        val playing = speed > 0
        val phase = if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED
        session.setMetadata(MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, label)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, intent.getLongExtra("duration", 0L)).build())
        session.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PLAY_PAUSE or
                PlaybackState.ACTION_SEEK_TO or PlaybackState.ACTION_FAST_FORWARD or PlaybackState.ACTION_REWIND)
            .setState(phase, intent.getLongExtra("position", 0L), speed).build())
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, label, NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val notification = builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(label).setContentIntent(open).setOnlyAlertOnce(true)
            .setStyle(Notification.MediaStyle().setMediaSession(session.sessionToken).setShowActionsInCompactView(0, 1, 2))
            .addAction(action("back", android.R.drawable.ic_media_rew))
            .addAction(if (playing) action("pause", android.R.drawable.ic_media_pause)
                else action("play", android.R.drawable.ic_media_play))
            .addAction(action("forward", android.R.drawable.ic_media_ff))
            .build()
        startForeground(ID, notification)
        handler.removeCallbacks(expire)
        if (!playing) handler.postDelayed(expire, 120_000)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        started = false
        handler.removeCallbacks(expire)
        session.release()
        super.onDestroy()
    }
}
