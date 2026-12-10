package com.maxhall.ailink

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.Executors

class QuickRecordingStorage(val root: File) {
    data class PartManifest(
        val id: String,
        val index: Int,
        val createdAt: Long,
        val startedAt: Long,
        val durationMs: Int,
        val checksum: String,
    ) {
        val audioName: String get() = "part-$index.m4a"
        val manifestName: String get() = "part-$index.json"
        val isValid: Boolean
            get() = validId(id) &&
                index in 0 until 1_000_000 &&
                createdAt > 0L &&
                startedAt > 0L &&
                durationMs in 1..40_000 &&
                checksum.length == 64 &&
                checksum.all { it in '0'..'9' || it in 'a'..'f' }

        fun toJson(): JSONObject = JSONObject().apply {
            put("id", id)
            put("index", index)
            put("createdAt", createdAt)
            put("startedAt", startedAt)
            put("durationMs", durationMs)
            put("checksum", checksum)
        }

        companion object {
            fun parse(bytes: ByteArray): PartManifest? {
                if (bytes.size > 4096) return null
                return runCatching {
                    val obj = JSONObject(String(bytes, Charsets.UTF_8))
                    PartManifest(
                        id = obj.getString("id"),
                        index = obj.getInt("index"),
                        createdAt = obj.getLong("createdAt"),
                        startedAt = obj.getLong("startedAt"),
                        durationMs = obj.getInt("durationMs"),
                        checksum = obj.getString("checksum"),
                    )
                }.getOrNull()
            }
        }
    }

    data class StateManifest(
        val id: String,
        val createdAt: Long,
        val revision: Int,
        val phase: String,
        val partCount: Int,
        val recordedMs: Int,
    ) {
        val isValid: Boolean
            get() = validId(id) &&
                createdAt > 0L &&
                revision >= 0 &&
                phase in setOf("recording", "paused", "interrupted", "finished") &&
                partCount in 0..1_000_000 &&
                recordedMs >= 0

        fun toJson(): JSONObject = JSONObject().apply {
            put("id", id)
            put("createdAt", createdAt)
            put("revision", revision)
            put("phase", phase)
            put("partCount", partCount)
            put("recordedMs", recordedMs)
        }

        companion object {
            fun parse(bytes: ByteArray): StateManifest? {
                if (bytes.size > 4096) return null
                return runCatching {
                    val obj = JSONObject(String(bytes, Charsets.UTF_8))
                    StateManifest(
                        id = obj.getString("id"),
                        createdAt = obj.getLong("createdAt"),
                        revision = obj.getInt("revision"),
                        phase = obj.getString("phase"),
                        partCount = obj.getInt("partCount"),
                        recordedMs = obj.getInt("recordedMs"),
                    )
                }.getOrNull()
            }
        }
    }

    private val lock = Any()
    private val tombstones: File get() = File(root, "deleted")

    fun directory(id: String): File = File(root, id)

    fun audioMarker(id: String): File = File(directory(id), "audio-removed")

    private fun isDeleted(id: String): Boolean = File(tombstones, id).exists()

    fun persistPart(audioBytes: ByteArray, manifestBytes: ByteArray): Boolean {
        val part = PartManifest.parse(manifestBytes) ?: return false
        if (!part.isValid) return false
        synchronized(lock) {
            if (isDeleted(part.id) || audioMarker(part.id).exists()) return true
            if (audioBytes.isEmpty() || audioBytes.size > MAX_PART_BYTES) return false
            if (sha256(audioBytes) != part.checksum) return false
            val dir = directory(part.id)
            val manifestFile = File(dir, part.manifestName)
            val destination = File(dir, part.audioName)
            if (manifestFile.isFile) {
                val existing = PartManifest.parse(manifestFile.readBytes())
                if (existing != null) {
                    if (existing.checksum != part.checksum) return false
                    if (destination.isFile && sha256(destination.readBytes()) == existing.checksum) {
                        return true
                    }
                }
            }
            if (!dir.exists() && !dir.mkdirs()) return false
            writeAtomically(destination, audioBytes)
            writeAtomically(manifestFile, part.toJson().toString().toByteArray(Charsets.UTF_8))
            return true
        }
    }

    fun persistState(stateBytes: ByteArray): Boolean {
        val state = StateManifest.parse(stateBytes) ?: return false
        if (!state.isValid) return false
        synchronized(lock) {
            if (isDeleted(state.id)) return true
            val dir = directory(state.id)
            val file = File(dir, "state.json")
            val old = if (file.isFile) StateManifest.parse(file.readBytes()) else null
            if (old != null && state.revision <= old.revision) return false
            if (!dir.exists() && !dir.mkdirs()) return false
            writeAtomically(file, state.toJson().toString().toByteArray(Charsets.UTF_8))
            return true
        }
    }

    fun delete(id: String) {
        if (!validId(id)) throw IllegalArgumentException("Invalid recording id")
        synchronized(lock) {
            if (!tombstones.exists() && !tombstones.mkdirs()) {
                throw IllegalStateException("Cannot create deleted tombstones")
            }
            writeAtomically(File(tombstones, id), ByteArray(0))
            val dir = directory(id)
            if (dir.exists() && !dir.deleteRecursively()) {
                throw IOException("Cannot delete recording directory")
            }
        }
    }

    fun clear() {
        synchronized(lock) {
            if (!root.exists()) return
            val entries = root.listFiles() ?: return
            for (entry in entries) {
                if (entry.isDirectory && validId(entry.name)) {
                    delete(entry.name)
                }
            }
        }
    }

    fun deleteAudio(id: String) {
        if (!validId(id)) throw IllegalArgumentException("Invalid recording id")
        synchronized(lock) {
            val dir = directory(id)
            val stateFile = File(dir, "state.json")
            val state = if (stateFile.isFile) StateManifest.parse(stateFile.readBytes()) else null
            check(state != null && state.isValid && state.phase == "finished") {
                "Recording is not finished"
            }
            val files = audioFiles(id)
            val marker = audioMarker(id)
            if (!marker.exists()) {
                check(
                    files.size == state.partCount &&
                        files.withIndex().all { (idx, file) -> file.name == "part-$idx.m4a" },
                ) { "Incomplete audio clips" }
                writeAtomically(marker, ByteArray(0))
            }
            for (file in files) {
                if (file.exists()) file.delete()
            }
        }
    }

    fun readPartAudioFile(id: String, index: Int): File {
        if (!validId(id) || index !in 0 until 1_000_000) {
            throw IllegalArgumentException("Invalid recording part")
        }
        val dir = directory(id)
        val manifestFile = File(dir, "part-$index.json")
        val part = if (manifestFile.isFile) PartManifest.parse(manifestFile.readBytes()) else null
        check(part != null && part.isValid && part.id == id && part.index == index) {
            "Invalid recording manifest"
        }
        val audio = File(dir, part.audioName)
        check(audio.isFile) { "Missing recording clip" }
        return audio
    }

    fun recordingClips(id: String): List<OfflineSpeechRecognizer.RecordingClip> {
        if (!validId(id)) throw IllegalArgumentException("Invalid recording id")
        val dir = directory(id)
        val stateFile = File(dir, "state.json")
        val state = if (stateFile.isFile) StateManifest.parse(stateFile.readBytes()) else null
        check(
            state != null &&
                state.isValid &&
                state.id == id &&
                state.phase == "finished" &&
                state.partCount > 0 &&
                !audioMarker(id).exists(),
        ) { "Speaker processing requires finished recording with intact audio" }
        val files = audioFiles(id)
        check(files.size == state.partCount) { "Missing clips" }
        return files.mapIndexed { index, file ->
            val manifestFile = File(dir, "part-$index.json")
            val part = if (manifestFile.isFile) PartManifest.parse(manifestFile.readBytes()) else null
            check(
                part != null &&
                    part.isValid &&
                    part.id == id &&
                    part.index == index &&
                    part.audioName == file.name,
            ) { "Corrupt part manifest" }
            OfflineSpeechRecognizer.RecordingClip(
                file = file,
                offsetMs = maxOf(0L, part.startedAt - part.createdAt),
            )
        }
    }

    fun audioFiles(id: String): List<File> {
        val dir = directory(id)
        if (!dir.isDirectory) return emptyList()
        return (dir.listFiles() ?: emptyArray())
            .mapNotNull { file ->
                if (!file.isFile || file.extension != "m4a") return@mapNotNull null
                val stem = file.nameWithoutExtension
                if (!stem.startsWith("part-")) return@mapNotNull null
                val idx = stem.substring(5).toIntOrNull() ?: return@mapNotNull null
                if (idx < 0) return@mapNotNull null
                idx to file
            }
            .sortedBy { it.first }
            .map { it.second }
    }

    private fun writeAtomically(destination: File, content: ByteArray) {
        val temp = File(destination.parentFile, "${destination.name}.partial")
        temp.writeBytes(content)
        if (destination.exists()) destination.delete()
        check(temp.renameTo(destination)) { "Atomic rename failed for ${destination.name}" }
    }

    companion object {
        const val MAX_PART_BYTES = 4 * 1024 * 1024
        private val uuidRegex = Regex("^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")

        fun validId(id: String?): Boolean = id != null && uuidRegex.matches(id)

        fun sha256(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}

class QuickRecordingInbox(context: Context) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val workerExecutor = Executors.newCachedThreadPool()
    private val storage = storage(appContext)
    private val recognizer = OfflineSpeechRecognizer.get(appContext)

    fun attach(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, "between_models/quick_recordings")
        activeChannel = ch
        ch.setMethodCallHandler(this)
    }

    fun detach() {
        activeChannel?.setMethodCallHandler(null)
        activeChannel = null
        workerExecutor.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "delete", "deleteAudio" -> {
                val id = call.argument<String>("id")
                if (!QuickRecordingStorage.validId(id)) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        if (call.method == "deleteAudio") storage.deleteAudio(id!!) else storage.delete(id!!)
                        notifyChanged()
                        mainHandler.post { result.success(null) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("recording_storage", null, null) }
                    }
                }
            }

            "clear" -> {
                workerExecutor.execute {
                    try {
                        storage.clear()
                        notifyChanged()
                        mainHandler.post { result.success(null) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("recording_storage", null, null) }
                    }
                }
            }

            "transcribe", "analyze", "pcm", "waveform" -> {
                val id = call.argument<String>("id")
                val index = call.argument<Int>("index")
                if (!QuickRecordingStorage.validId(id) || index == null || index !in 0 until 1_000_000) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        val audio = storage.readPartAudioFile(id!!, index)
                        when (call.method) {
                            "pcm" -> {
                                val pcm = recognizer.pcmFile(audio)
                                mainHandler.post { result.success(pcm) }
                            }

                            "waveform" -> {
                                val waveform = recognizer.waveformFile(audio)
                                mainHandler.post { result.success(waveform) }
                            }

                            "analyze" -> {
                                val transcribe = call.argument<Boolean>("transcribe") == true
                                val analysis = recognizer.analyzeFile(audio, transcribe)
                                mainHandler.post { result.success(analysis) }
                            }

                            else -> {
                                val rawModel = call.argument<String>("model")
                                val model = if (rawModel == null) {
                                    OfflineSpeechRecognizer.Model.SENSE_VOICE
                                } else {
                                    OfflineSpeechRecognizer.Model.fromId(rawModel)
                                        ?: throw IllegalArgumentException("Invalid model")
                                }
                                val text = recognizer.transcribeFile(audio, model)
                                mainHandler.post { result.success(text) }
                            }
                        }
                    } catch (_: IllegalArgumentException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: IllegalStateException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.error("transcription_failed", null, null) }
                    }
                }
            }

            "diarizeSpeakers" -> {
                val id = call.argument<String>("id")
                if (!QuickRecordingStorage.validId(id)) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        val clips = storage.recordingClips(id!!)
                        val segments = recognizer.diarizeClips(clips)
                        mainHandler.post { result.success(segments) }
                    } catch (_: IllegalArgumentException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: IllegalStateException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.error("transcription_failed", null, null) }
                    }
                }
            }

            "transcribeSegments" -> {
                val id = call.argument<String>("id")
                val index = call.argument<Int>("index")
                val model = OfflineSpeechRecognizer.Model.fromId(call.argument<String>("model"))
                val rawSegments = call.argument<List<Map<String, Any?>>>("segments")
                if (!QuickRecordingStorage.validId(id) ||
                    index == null ||
                    index !in 0 until 1_000_000 ||
                    model == null ||
                    rawSegments == null
                ) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        val audio = storage.readPartAudioFile(id!!, index)
                        val manifest = QuickRecordingStorage.PartManifest.parse(
                            File(storage.directory(id), "part-$index.json").readBytes(),
                        ) ?: throw IllegalStateException("Missing manifest")
                        val parsed = rawSegments.map { item ->
                            val start = (item["start"] as? Number)?.toInt()
                            val end = (item["end"] as? Number)?.toInt()
                            val speakers = (item["speakers"] as? List<*>)?.mapNotNull {
                                (it as? Number)?.toInt()
                            }
                            if (start == null ||
                                end == null ||
                                speakers == null ||
                                start < 0 ||
                                end <= start ||
                                speakers.isEmpty() ||
                                speakers.any { it <= 0 }
                            ) {
                                throw IllegalArgumentException("Invalid speaker segment")
                            }
                            val globalStart = (item["globalStart"] as? Number)?.toLong()
                                ?: (maxOf(0L, manifest.startedAt - manifest.createdAt) + start)
                            OfflineSpeechRecognizer.ClipSegment(
                                startMs = start,
                                endMs = end,
                                globalStartMs = globalStart,
                                speakers = speakers,
                            )
                        }
                        val turns = recognizer.transcribeSegments(audio, parsed, model)
                        mainHandler.post { result.success(turns) }
                    } catch (_: IllegalArgumentException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: IllegalStateException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.error("transcription_failed", null, null) }
                    }
                }
            }

            "transcribeSpeakers" -> {
                val id = call.argument<String>("id")
                val model = OfflineSpeechRecognizer.Model.fromId(call.argument<String>("model"))
                if (!QuickRecordingStorage.validId(id) || model == null) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        val clips = storage.recordingClips(id!!)
                        val turns = recognizer.transcribeSpeakers(clips, model)
                        mainHandler.post { result.success(turns) }
                    } catch (_: IllegalArgumentException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: IllegalStateException) {
                        mainHandler.post { result.error("invalid_recording", null, null) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.error("transcription_failed", null, null) }
                    }
                }
            }

            "export" -> {
                val id = call.argument<String>("id")
                if (!QuickRecordingStorage.validId(id)) {
                    result.error("invalid_recording", null, null)
                    return
                }
                workerExecutor.execute {
                    try {
                        val exported = exportRecording(id!!)
                        mainHandler.post { result.success(exported.absolutePath) }
                    } catch (_: Exception) {
                        mainHandler.post { result.error("recording_export", null, null) }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun exportRecording(id: String): File {
        val files = storage.audioFiles(id)
        if (files.isEmpty()) throw IllegalStateException("No audio clips")
        val destination = File.createTempFile("AILink-Recording-", ".m4a", appContext.cacheDir)
        var muxer: MediaMuxer? = null
        try {
            muxer = MediaMuxer(destination.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var muxerTrack = -1
            var timeOffsetUs = 0L
            val buffer = ByteBuffer.allocate(512 * 1024)
            val info = MediaCodec.BufferInfo()
            for (file in files) {
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(file.absolutePath)
                    var audioTrack = -1
                    var format: MediaFormat? = null
                    for (i in 0 until extractor.trackCount) {
                        val candidate = extractor.getTrackFormat(i)
                        val mime = candidate.getString(MediaFormat.KEY_MIME) ?: continue
                        if (mime.startsWith("audio/")) {
                            audioTrack = i
                            format = candidate
                            break
                        }
                    }
                    val trackFormat = format ?: throw IllegalStateException("Corrupt clip")
                    extractor.selectTrack(audioTrack)
                    if (muxerTrack < 0) {
                        muxerTrack = muxer.addTrack(trackFormat)
                        muxer.start()
                    }
                    val declaredDurationUs = if (trackFormat.containsKey(MediaFormat.KEY_DURATION)) {
                        trackFormat.getLong(MediaFormat.KEY_DURATION)
                    } else {
                        0L
                    }
                    var lastSampleUs = 0L
                    while (true) {
                        val sampleSize = extractor.readSampleData(buffer, 0)
                        if (sampleSize < 0) break
                        val sampleTime = maxOf(0L, extractor.sampleTime)
                        lastSampleUs = maxOf(lastSampleUs, sampleTime)
                        info.offset = 0
                        info.size = sampleSize
                        info.presentationTimeUs = timeOffsetUs + sampleTime
                        info.flags = extractor.sampleFlags
                        muxer.writeSampleData(muxerTrack, buffer, info)
                        extractor.advance()
                    }
                    timeOffsetUs += maxOf(declaredDurationUs, lastSampleUs + 64_000L)
                } finally {
                    extractor.release()
                }
            }
            muxer.stop()
            return destination
        } catch (error: Throwable) {
            destination.delete()
            throw error
        } finally {
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        @Volatile private var activeChannel: MethodChannel? = null

        fun storage(context: Context): QuickRecordingStorage =
            QuickRecordingStorage(File(context.applicationContext.filesDir, "quick_recordings"))

        fun notifyChanged() {
            Handler(Looper.getMainLooper()).post {
                activeChannel?.invokeMethod("changed", null)
            }
        }
    }
}
