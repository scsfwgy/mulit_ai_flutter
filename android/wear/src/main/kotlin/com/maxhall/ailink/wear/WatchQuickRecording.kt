package com.maxhall.ailink.wear

import android.content.Context
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import com.google.android.gms.tasks.Tasks
import com.google.android.gms.wearable.Asset
import com.google.android.gms.wearable.PutDataMapRequest
import com.google.android.gms.wearable.Wearable
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

class WatchQuickRecording(
    private val root: File,
    private val transport: SyncTransport? = null,
    private val onStateChanged: () -> Unit = {},
) {
    interface SyncTransport {
        fun sendStatus(state: WatchQuickRecordingState): Boolean
        fun sendPart(audio: File, part: WatchQuickRecordingPart): Boolean
    }

    constructor(context: Context, onStateChanged: () -> Unit = {}) : this(
        root = WatchQuickRecordingWire.root(context.applicationContext.filesDir),
        transport = WearableSyncTransport(context.applicationContext),
        onStateChanged = onStateChanged,
    )

    private class RotatingAacClipWriter(
        private val root: File,
        private val initialState: WatchQuickRecordingState,
        private val onPart: (Int, Int) -> Unit,
    ) {
        private var index = initialState.partCount
        private var recordedMs = initialState.recordedMs
        private var frames = 0L
        private var codec: MediaCodec? = null
        private var muxer: MediaMuxer? = null
        private var trackIndex = -1
        private var muxerStarted = false
        private var presentationUs = 0L

        private val directory: File get() = WatchQuickRecordingWire.directory(root, initialState.id)
        private val capturing: File get() = File(directory, "capturing.m4a")

        fun writePcm(pcm: ByteArray, length: Int) {
            if (length <= 0) return
            if (codec == null) openClip()
            val activeCodec = codec ?: return
            var offset = 0
            while (offset < length) {
                val inputIndex = activeCodec.dequeueInputBuffer(10_000)
                if (inputIndex >= 0) {
                    val inputBuffer = activeCodec.getInputBuffer(inputIndex) ?: break
                    inputBuffer.clear()
                    val toCopy = minOf(inputBuffer.remaining(), length - offset)
                    inputBuffer.put(pcm, offset, toCopy)
                    val ptsUs = presentationUs
                    val sampleFrames = toCopy / 2
                    presentationUs += sampleFrames * 1_000_000L / SAMPLE_RATE
                    frames += sampleFrames
                    activeCodec.queueInputBuffer(inputIndex, 0, toCopy, ptsUs, 0)
                    offset += toCopy
                }
                drainEncoder(endOfStream = false)
            }
            if (frames >= SAMPLE_RATE * 25L) {
                seal()
            }
        }

        fun finish(): Triple<Int, Int, Boolean> {
            var failed = false
            try {
                seal()
            } catch (_: Exception) {
                failed = true
            }
            return Triple(index, recordedMs, failed)
        }

        private fun openClip() {
            if (!directory.exists()) directory.mkdirs()
            if (capturing.exists()) capturing.delete()
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, 48_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
            }
            val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()
            codec = encoder
            muxer = MediaMuxer(capturing.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            trackIndex = -1
            muxerStarted = false
            frames = 0L
            presentationUs = 0L
        }

        private fun seal() {
            val activeCodec = codec ?: return
            try {
                while (true) {
                    val inputIndex = activeCodec.dequeueInputBuffer(10_000)
                    if (inputIndex >= 0) {
                        activeCodec.queueInputBuffer(
                            inputIndex,
                            0,
                            0,
                            presentationUs,
                            MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                        )
                        break
                    }
                    drainEncoder(endOfStream = false)
                }
                drainEncoder(endOfStream = true)
            } finally {
                codec = null
                try {
                    activeCodec.stop()
                } catch (_: Exception) {
                }
                try {
                    activeCodec.release()
                } catch (_: Exception) {
                }
                val activeMuxer = muxer
                muxer = null
                try {
                    if (muxerStarted) activeMuxer?.stop()
                } catch (_: Exception) {
                }
                try {
                    activeMuxer?.release()
                } catch (_: Exception) {
                }
            }

            if (frames <= 0L || !capturing.isFile || capturing.length() <= 0L) {
                capturing.delete()
                frames = 0L
                return
            }

            val durationMs = maxOf(1, (frames * 1_000L / SAMPLE_RATE).toInt())
            val checksum = WatchQuickRecordingWire.sha256(capturing)
            val part = WatchQuickRecordingPart(
                id = initialState.id,
                index = index,
                createdAt = initialState.createdAt,
                startedAt = initialState.createdAt + recordedMs.toLong(),
                durationMs = durationMs,
                checksum = checksum,
            )
            check(part.isValid) { "Invalid sealed recording part" }
            val destination = File(directory, part.audioName)
            if (destination.exists()) destination.delete()
            check(capturing.renameTo(destination)) { "Failed to finalize audio clip" }
            WatchQuickRecordingWire.saveAtomically(File(directory, part.manifestName), part.toJsonBytes())
            index += 1
            recordedMs += part.durationMs
            frames = 0L
            onPart(index, recordedMs)
        }

        private fun drainEncoder(endOfStream: Boolean) {
            val activeCodec = codec ?: return
            val activeMuxer = muxer ?: return
            val info = MediaCodec.BufferInfo()
            while (true) {
                val outputIndex = activeCodec.dequeueOutputBuffer(info, if (endOfStream) 10_000 else 0)
                when {
                    outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        if (!endOfStream) break
                    }

                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        if (!muxerStarted) {
                            trackIndex = activeMuxer.addTrack(activeCodec.outputFormat)
                            activeMuxer.start()
                            muxerStarted = true
                        }
                    }

                    outputIndex >= 0 -> {
                        val buffer = activeCodec.getOutputBuffer(outputIndex)
                        if (buffer != null &&
                            info.size > 0 &&
                            (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                            muxerStarted &&
                            trackIndex >= 0
                        ) {
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            activeMuxer.writeSampleData(trackIndex, buffer, info)
                        }
                        activeCodec.releaseOutputBuffer(outputIndex, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            break
                        }
                    }
                }
            }
        }
    }

    @Volatile var state: WatchQuickRecordingState? = null
        private set
    @Volatile var level = 0f
        private set
    @Volatile var discarded = false
        private set
    @Volatile var saved = false
        private set
    @Volatile var storageError = false
        private set

    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null
    @Volatile private var capturing = false
    private var startedAtMs = 0L
    private var elapsedBeforeStartMs = 0L
    private val syncExecutor = Executors.newSingleThreadScheduledExecutor()
    private var retryFuture: ScheduledFuture<*>? = null
    private val recentlySent = ConcurrentHashMap<String, Long>()
    private val lastSentStates = ConcurrentHashMap<String, Int>()
    private val stateLock = Any()

    val isRecording: Boolean get() = state?.phase == WatchQuickRecordingState.Phase.RECORDING && capturing
    val isActive: Boolean get() = state != null

    init {
        recoverSessions()
    }

    fun elapsedSeconds(): Int {
        val live = if (isRecording && startedAtMs > 0L) {
            maxOf(0L, System.currentTimeMillis() - startedAtMs)
        } else {
            0L
        }
        return ((elapsedBeforeStartMs + live) / 1000L).toInt()
    }

    fun pendingPartCount(): Int = folders().sumOf { parts(it).size }

    fun toggle() {
        if (isRecording) pause() else startOrResume()
    }

    fun startOrResume() {
        if (capturing || captureThread?.isAlive == true) return
        storageError = false
        val current = state ?: WatchQuickRecordingState(
            id = WatchQuickRecordingWire.newId(),
            createdAt = System.currentTimeMillis(),
            revision = 0,
            phase = WatchQuickRecordingState.Phase.PAUSED,
            partCount = 0,
            recordedMs = 0,
            deferSyncUntilMinimumDuration = true,
        )
        val minBuffer = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuffer <= 0) {
            storageError = true
            onStateChanged()
            return
        }
        val audio = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuffer * 2, 8192),
            )
        } catch (_: SecurityException) {
            storageError = true
            onStateChanged()
            return
        }
        if (audio.state != AudioRecord.STATE_INITIALIZED) {
            audio.release()
            storageError = true
            onStateChanged()
            return
        }
        try {
            val directory = WatchQuickRecordingWire.directory(root, current.id)
            if (!directory.exists()) directory.mkdirs()
            save(current, WatchQuickRecordingState.Phase.RECORDING)
            val writer = RotatingAacClipWriter(root, state!!) { count, duration ->
                partSaved(current.id, count, duration)
            }
            audio.startRecording()
            audioRecord = audio
            discarded = false
            saved = false
            level = 0f
            capturing = true
            startedAtMs = System.currentTimeMillis()
            val thread = Thread({
                val chunk = ByteArray(4096)
                var failed = false
                try {
                    while (capturing) {
                        val read = audio.read(chunk, 0, chunk.size)
                        if (read > 0) {
                            var peak = 0
                            for (i in 1 until read step 16) {
                                val pcm = (chunk[i].toInt() shl 8) or (chunk[i - 1].toInt() and 255)
                                peak = maxOf(peak, kotlin.math.abs(pcm))
                            }
                            level = kotlin.math.sqrt(peak / 16384f).coerceAtMost(1f)
                            writer.writePcm(chunk, read)
                        } else if (read < 0) {
                            failed = true
                            break
                        }
                    }
                } catch (_: Exception) {
                    failed = true
                } finally {
                    try {
                        audio.stop()
                    } catch (_: Exception) {
                    }
                    audio.release()
                    val (count, recordedMs, writerFailed) = writer.finish()
                    completeStop(current.id, count, recordedMs, interrupted = failed || writerFailed)
                }
            }, "wear-quick-recording")
            captureThread = thread
            thread.start()
            onStateChanged()
        } catch (_: Exception) {
            try {
                audio.release()
            } catch (_: Exception) {
            }
            storageError = true
            onStateChanged()
        }
        sync()
    }

    fun pause() {
        val thread = captureThread
        if (!capturing || thread == null) return
        capturing = false
        try {
            thread.join(5_000)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        if (!thread.isAlive) {
            captureThread = null
            audioRecord = null
        }
    }

    fun finish() {
        if (isRecording) pause()
        if (captureThread?.isAlive == true) return
        val current = state ?: return
        try {
            if (current.isBelowSyncMinimum) {
                val directory = WatchQuickRecordingWire.directory(root, current.id)
                if (!directory.deleteRecursively()) throw IOException("Cannot delete short recording")
            } else {
                save(current, WatchQuickRecordingState.Phase.FINISHED)
            }
            synchronized(stateLock) {
                discarded = current.isBelowSyncMinimum
                saved = !discarded
                state = null
                elapsedBeforeStartMs = 0L
                startedAtMs = 0L
                storageError = false
            }
            onStateChanged()
            sync()
        } catch (_: Exception) {
            storageError = true
            onStateChanged()
        }
    }

    fun receiveReceipt(bytes: ByteArray): Boolean {
        val handled = applyReceipt(root, bytes) { key -> recentlySent.remove(key) }
        if (handled) {
            onStateChanged()
            sync()
        }
        return handled
    }

    fun sync() {
        val activeTransport = transport ?: return
        syncExecutor.execute {
            var pending = false
            for (directory in folders()) {
                val saved = WatchQuickRecordingState.read(File(directory, "state.json")) ?: continue
                if (!saved.isValid || saved.isBelowSyncMinimum) continue
                val sealed = parts(directory)
                if ((lastSentStates[saved.id] ?: -1) < saved.revision) {
                    if (activeTransport.sendStatus(saved)) {
                        lastSentStates[saved.id] = maxOf(lastSentStates[saved.id] ?: -1, saved.revision)
                    } else {
                        pending = true
                    }
                }
                if (saved.phase == WatchQuickRecordingState.Phase.FINISHED &&
                    sealed.isEmpty() &&
                    lastSentStates[saved.id] == saved.revision
                ) {
                    directory.deleteRecursively()
                    lastSentStates.remove(saved.id)
                    continue
                }
                for (part in sealed) {
                    pending = true
                    val now = System.currentTimeMillis()
                    val lastSent = recentlySent[part.key] ?: 0L
                    if (now - lastSent < 60_000L) continue
                    val audio = File(directory, part.audioName)
                    if (!audio.isFile) continue
                    if (activeTransport.sendPart(audio, part)) {
                        recentlySent[part.key] = now
                    }
                }
            }
            if (pending) scheduleRetry()
            onStateChanged()
        }
    }

    fun shutdown() {
        if (isRecording) pause()
        retryFuture?.cancel(false)
        syncExecutor.shutdown()
    }

    private fun recoverSessions() {
        for (directory in folders()) {
            val file = File(directory, "state.json")
            var saved = WatchQuickRecordingState.read(file) ?: continue
            if (!saved.isValid) continue
            val existing = parts(directory)
            val maxIndex = (existing.maxOfOrNull { it.index } ?: -1) + 1
            val maxMs = existing.maxOfOrNull { (it.startedAt - saved.createdAt).toInt() + it.durationMs } ?: 0
            var changed = false
            if (maxIndex > saved.partCount || maxMs > saved.recordedMs) {
                saved = saved.copy(
                    partCount = maxOf(saved.partCount, maxIndex),
                    recordedMs = maxOf(saved.recordedMs, maxMs),
                )
                changed = true
            }
            if (saved.phase == WatchQuickRecordingState.Phase.RECORDING) {
                saved = saved.copy(
                    phase = WatchQuickRecordingState.Phase.INTERRUPTED,
                    revision = saved.revision + 1,
                )
                changed = true
            }
            if (changed) {
                runCatching { WatchQuickRecordingWire.saveAtomically(file, saved.toJsonBytes()) }
            }
            if (saved.phase != WatchQuickRecordingState.Phase.FINISHED &&
                saved.createdAt > (state?.createdAt ?: 0L)
            ) {
                state = saved
                elapsedBeforeStartMs = saved.recordedMs.toLong()
            }
        }
    }

    private fun save(old: WatchQuickRecordingState, phase: WatchQuickRecordingState.Phase) {
        synchronized(stateLock) {
            val updated = old.copy(phase = phase, revision = old.revision + 1)
            val file = File(WatchQuickRecordingWire.directory(root, updated.id), "state.json")
            WatchQuickRecordingWire.saveAtomically(file, updated.toJsonBytes())
            state = updated
        }
    }

    private fun partSaved(id: String, count: Int, duration: Int) {
        synchronized(stateLock) {
            val current = state
            if (current != null && current.id == id && count > current.partCount) {
                val updated = current.copy(partCount = count, recordedMs = duration)
                val file = File(WatchQuickRecordingWire.directory(root, id), "state.json")
                runCatching {
                    WatchQuickRecordingWire.saveAtomically(file, updated.toJsonBytes())
                    state = updated
                }
            }
        }
        onStateChanged()
        sync()
    }

    private fun completeStop(id: String, count: Int, recordedMs: Int, interrupted: Boolean) {
        synchronized(stateLock) {
            startedAtMs = 0L
            elapsedBeforeStartMs = recordedMs.toLong()
            val current = state
            if (current != null && current.id == id) {
                val nextPhase = if (interrupted) {
                    WatchQuickRecordingState.Phase.INTERRUPTED
                } else {
                    WatchQuickRecordingState.Phase.PAUSED
                }
                val updated = current.copy(
                    partCount = maxOf(current.partCount, count),
                    recordedMs = maxOf(current.recordedMs, recordedMs),
                    phase = nextPhase,
                    revision = current.revision + 1,
                )
                runCatching {
                    WatchQuickRecordingWire.saveAtomically(
                        File(WatchQuickRecordingWire.directory(root, id), "state.json"),
                        updated.toJsonBytes(),
                    )
                    state = updated
                }.onFailure {
                    state = updated.copy(phase = WatchQuickRecordingState.Phase.INTERRUPTED)
                    storageError = true
                }
                if (interrupted) storageError = true
            }
        }
        onStateChanged()
        sync()
    }

    private fun scheduleRetry() {
        val current = retryFuture
        if (current != null && !current.isDone) return
        retryFuture = syncExecutor.schedule({ sync() }, 65, TimeUnit.SECONDS)
    }

    private fun folders(): List<File> {
        if (!root.isDirectory) return emptyList()
        return (root.listFiles() ?: emptyArray()).filter {
            it.isDirectory && WatchQuickRecordingWire.validId(it.name)
        }
    }

    private fun parts(directory: File): List<WatchQuickRecordingPart> {
        return (directory.listFiles() ?: emptyArray())
            .filter { it.isFile && it.name.startsWith("part-") && it.extension == "json" }
            .mapNotNull { WatchQuickRecordingPart.read(it) }
            .filter { it.isValid && it.id == directory.name }
            .sortedBy { it.index }
    }

    private class WearableSyncTransport(context: Context) : SyncTransport {
        private val client = Wearable.getDataClient(context)

        override fun sendStatus(state: WatchQuickRecordingState): Boolean = runCatching {
            val request = PutDataMapRequest.create("${WatchQuickRecordingWire.STATUS_PREFIX}/${state.id}")
            request.dataMap.putByteArray("recording", state.toJsonBytes())
            Tasks.await(client.putDataItem(request.asPutDataRequest().setUrgent()), 15, TimeUnit.SECONDS)
            true
        }.getOrDefault(false)

        override fun sendPart(audio: File, part: WatchQuickRecordingPart): Boolean = runCatching {
            val bytes = audio.readBytes()
            if (bytes.isEmpty() || bytes.size > WatchQuickRecordingWire.MAX_PART_BYTES) return false
            val request = PutDataMapRequest.create("${WatchQuickRecordingWire.PART_PREFIX}/${part.id}/${part.index}")
            request.dataMap.putByteArray("recording", part.toJsonBytes())
            request.dataMap.putAsset("audio", Asset.createFromBytes(bytes))
            Tasks.await(client.putDataItem(request.asPutDataRequest().setUrgent()), 30, TimeUnit.SECONDS)
            true
        }.getOrDefault(false)
    }

    companion object {
        private const val SAMPLE_RATE = 16_000

        fun applyReceipt(
            root: File,
            bytes: ByteArray,
            onRemoved: (String) -> Unit = {},
        ): Boolean {
            val receipt = WatchQuickRecordingReceipt.parse(bytes) ?: return false
            if (!WatchQuickRecordingWire.validId(receipt.id) || receipt.index !in 0 until 1_000_000) {
                return false
            }
            val directory = WatchQuickRecordingWire.directory(root, receipt.id)
            val partFile = File(directory, "part-${receipt.index}.json")
            val part = WatchQuickRecordingPart.read(partFile) ?: return false
            val saved = WatchQuickRecordingState.read(File(directory, "state.json")) ?: return false
            if (part.id != receipt.id ||
                part.index != receipt.index ||
                part.checksum != receipt.checksum ||
                saved.partCount <= receipt.index
            ) {
                return false
            }
            File(directory, part.audioName).delete()
            partFile.delete()
            onRemoved(part.key)
            return true
        }
    }
}
