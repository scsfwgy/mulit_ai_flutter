package com.maxhall.ailink

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors
import java.util.concurrent.Future

internal class AppTaskScreenAwake(
    private val isCurrentlyAwake: () -> Boolean,
    private val setAwake: (Boolean) -> Unit,
) {
    private var initiallyAwake: Boolean? = null

    fun setEnabled(enabled: Boolean) {
        if (enabled) {
            val awake = isCurrentlyAwake()
            if (initiallyAwake == null) initiallyAwake = awake
            if (!awake) setAwake(true)
        } else {
            val previous = initiallyAwake ?: return
            initiallyAwake = null
            if (isCurrentlyAwake() != previous) setAwake(previous)
        }
    }
}

class SystemVoiceBridge(context: Context, activity: Activity?) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val activityRef = WeakReference(activity)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val workerExecutor = Executors.newCachedThreadPool()
    private val models = OfflineSpeechModels.get(appContext)
    private val recognizer = OfflineSpeechRecognizer.get(appContext)
    private var channel: MethodChannel? = null
    private var appTasksChannel: MethodChannel? = null
    private val localTranscriptions = mutableMapOf<String, Pair<Future<*>, MethodChannel.Result>>()

    private val keepAwake = AppTaskScreenAwake(
        isCurrentlyAwake = {
            val window = activityRef.get()?.window
            window != null && (window.attributes.flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) != 0
        },
        setAwake = { awake ->
            val window = activityRef.get()?.window ?: return@AppTaskScreenAwake
            if (awake) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        },
    )

    fun attach(messenger: BinaryMessenger) {
        appTasksChannel = MethodChannel(messenger, "between_models/app_tasks").also { channel ->
            channel.setMethodCallHandler { call, result ->
                val enabled = call.arguments as? Boolean
                when {
                    call.method != "setScreenAwake" -> result.notImplemented()
                    enabled == null -> result.error("invalid_screen_state", null, null)
                    else -> {
                        keepAwake.setEnabled(enabled)
                        result.success(null)
                    }
                }
            }
        }
        val ch = MethodChannel(messenger, "between_models/system_voice")
        channel = ch
        models.setProgressHandler { progress ->
            mainHandler.post {
                channel?.invokeMethod("offlineModelProgress", progress.toMap())
            }
        }
        ch.setMethodCallHandler(this)
    }

    fun detach() {
        keepAwake.setEnabled(false)
        localTranscriptions.keys.toList().forEach(::cancelLocalTranscription)
        appTasksChannel?.setMethodCallHandler(null)
        appTasksChannel = null
        models.setProgressHandler(null)
        channel?.setMethodCallHandler(null)
        channel = null
        workerExecutor.shutdown()
    }

    private fun cancelLocalTranscription(requestId: String) {
        val (work, reply) = localTranscriptions.remove(requestId) ?: return
        work.cancel(false)
        reply.error("cancelled", "cancelled", null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isQwenInstalled" -> {
                val installed = runCatching { models.installed(OfflineSpeechModels.Pack.QWEN) }.isSuccess
                result.success(installed)
            }

            "offlineModelStatuses" -> {
                workerExecutor.execute {
                    val senseVoice = models.status(OfflineSpeechModels.Pack.SENSE_VOICE)
                    val qwen = models.status(OfflineSpeechModels.Pack.QWEN)
                    val speakers = models.status(OfflineSpeechModels.Pack.SPEAKERS)
                    val payload = mapOf(
                        "sensevoice" to mapOf(
                            "installed" to senseVoice.installed,
                            "bytes" to senseVoice.bytes,
                            "partialBytes" to senseVoice.partialBytes,
                        ),
                        "qwen" to mapOf(
                            "installed" to qwen.installed,
                            "bytes" to qwen.bytes,
                            "partialBytes" to qwen.partialBytes,
                        ),
                        "speakers" to mapOf(
                            "installed" to speakers.installed,
                            "bytes" to speakers.bytes,
                            "partialBytes" to speakers.partialBytes,
                        ),
                    )
                    mainHandler.post { result.success(payload) }
                }
            }

            "deleteOfflineModel" -> {
                val pack = OfflineSpeechModels.Pack.fromId(call.argument<String>("pack"))
                if (pack == null) {
                    result.error("offline_model_delete", "offline_model_delete", null)
                    return
                }
                if (pack == OfflineSpeechModels.Pack.SENSE_VOICE) {
                    recognizer.unloadIfLoaded(OfflineSpeechRecognizer.Model.SENSE_VOICE)
                } else if (pack == OfflineSpeechModels.Pack.QWEN) {
                    recognizer.unloadIfLoaded(OfflineSpeechRecognizer.Model.QWEN)
                }
                workerExecutor.execute {
                    try {
                        models.remove(pack)
                        mainHandler.post { result.success(null) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("offline_model_delete", "offline_model_delete", null) }
                    }
                }
            }

            "cancelOfflineModelDownload" -> {
                val pack = OfflineSpeechModels.Pack.fromId(call.argument<String>("pack"))
                if (pack == null) {
                    result.success(null)
                    return
                }
                workerExecutor.execute {
                    models.cancelDownload(pack)
                    mainHandler.post { result.success(null) }
                }
            }

            "prepareSenseVoice", "prepareQwen", "prepareSpeakerModels" -> {
                val pack = when (call.method) {
                    "prepareSenseVoice" -> OfflineSpeechModels.Pack.SENSE_VOICE
                    "prepareQwen" -> OfflineSpeechModels.Pack.QWEN
                    else -> OfflineSpeechModels.Pack.SPEAKERS
                }
                workerExecutor.execute {
                    try {
                        models.prepare(pack)
                        mainHandler.post { result.success(null) }
                    } catch (_: CancellationException) {
                        mainHandler.post {
                            result.error("offline_model_cancelled", "offline_model_cancelled", null)
                        }
                    } catch (_: Exception) {
                        mainHandler.post {
                            result.error("offline_model_download", "offline_model_download", null)
                        }
                    }
                }
            }

            "transcribeWithSenseVoice", "transcribeWithQwen" -> {
                val model = if (call.method == "transcribeWithQwen") {
                    OfflineSpeechRecognizer.Model.QWEN
                } else {
                    OfflineSpeechRecognizer.Model.SENSE_VOICE
                }
                val bytes = call.argument<ByteArray>("audio")
                if (bytes == null) {
                    result.error("invalid_audio", "invalid_audio", null)
                    return
                }
                val requestId = call.argument<String>("requestId")
                val work = recognizer.transcribe(bytes, model, onStarted = {
                    mainHandler.post {
                        if (requestId != null && requestId in localTranscriptions) {
                            channel?.invokeMethod("localTranscriptionStarted", requestId)
                        }
                    }
                }) { outcome ->
                    mainHandler.post {
                        if (requestId != null && localTranscriptions.remove(requestId) == null) return@post
                        outcome.fold(result::success) { failure ->
                            val code = when {
                                failure is OfflineSpeechRecognizer.InvalidAudioException -> "invalid_audio"
                                model == OfflineSpeechRecognizer.Model.QWEN -> "qwen_unavailable"
                                else -> "sensevoice_unavailable"
                            }
                            result.error(code, code, null)
                        }
                    }
                }
                if (requestId != null) localTranscriptions[requestId] = work to result
            }

            "cancelLocalTranscription" -> {
                (call.arguments as? String)?.let(::cancelLocalTranscription)
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }
}
