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

internal class ScreenKeepAwakeCounter(
    private val isCurrentlyAwake: () -> Boolean,
    private val setAwake: (Boolean) -> Unit,
) {
    private var activeCount = 0
    private var initiallyAwake = false

    fun acquire() {
        if (activeCount == 0) {
            initiallyAwake = isCurrentlyAwake()
            if (!initiallyAwake) setAwake(true)
        }
        activeCount++
    }

    fun release() {
        if (activeCount <= 0) return
        activeCount--
        if (activeCount == 0 && !initiallyAwake) {
            setAwake(false)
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

    private val keepAwake = ScreenKeepAwakeCounter(
        isCurrentlyAwake = {
            val window = activityRef.get()?.window
            window != null && (window.attributes.flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) != 0
        },
        setAwake = { awake ->
            val window = activityRef.get()?.window ?: return@ScreenKeepAwakeCounter
            if (awake) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        },
    )

    fun attach(messenger: BinaryMessenger) {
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
        models.setProgressHandler(null)
        channel?.setMethodCallHandler(null)
        channel = null
        workerExecutor.shutdown()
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
                keepAwake.acquire()
                workerExecutor.execute {
                    try {
                        models.prepare(pack)
                        mainHandler.post {
                            keepAwake.release()
                            result.success(null)
                        }
                    } catch (_: CancellationException) {
                        mainHandler.post {
                            keepAwake.release()
                            result.error("offline_model_cancelled", "offline_model_cancelled", null)
                        }
                    } catch (_: Exception) {
                        mainHandler.post {
                            keepAwake.release()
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
                workerExecutor.execute {
                    try {
                        val text = recognizer.transcribe(bytes, model)
                        mainHandler.post { result.success(text) }
                    } catch (_: OfflineSpeechRecognizer.InvalidAudioException) {
                        mainHandler.post { result.error("invalid_audio", "invalid_audio", null) }
                    } catch (_: Throwable) {
                        val code = if (model == OfflineSpeechRecognizer.Model.QWEN) {
                            "qwen_unavailable"
                        } else {
                            "sensevoice_unavailable"
                        }
                        mainHandler.post { result.error(code, code, null) }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }
}
