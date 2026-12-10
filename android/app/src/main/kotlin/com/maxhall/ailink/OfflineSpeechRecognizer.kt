package com.maxhall.ailink

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import com.k2fsa.sherpa.onnx.FastClusteringConfig
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineQwen3AsrModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.OfflineSenseVoiceModelConfig
import com.k2fsa.sherpa.onnx.OfflineSpeakerDiarization
import com.k2fsa.sherpa.onnx.OfflineSpeakerDiarizationConfig
import com.k2fsa.sherpa.onnx.OfflineSpeakerSegmentationModelConfig
import com.k2fsa.sherpa.onnx.OfflineSpeakerSegmentationPyannoteModelConfig
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractorConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig
import java.io.File
import java.nio.ByteOrder
import java.util.TreeMap
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.Future
import kotlin.math.abs
import kotlin.math.ceil

class OfflineSpeechRecognizer private constructor(context: Context) {
    enum class Model(val id: String) {
        SENSE_VOICE("sensevoice-small"),
        QWEN("qwen3-asr-0.6b");

        companion object {
            fun fromId(id: String?): Model? = entries.firstOrNull { it.id == id }
        }
    }

    data class RecordingClip(val file: File, val offsetMs: Long)

    data class SpeakerSegment(
        val part: Int,
        val startMs: Int,
        val endMs: Int,
        val globalStartMs: Long,
        val speakers: List<Int>,
    )

    data class ClipSegment(
        val startMs: Int,
        val endMs: Int,
        val globalStartMs: Long,
        val speakers: List<Int>,
    )

    data class ClipRange(val samples: IntRange, val offsetMs: Long)

    class InvalidAudioException(message: String) : IllegalArgumentException(message)

    private val appContext = context.applicationContext
    private val models = OfflineSpeechModels.get(appContext)
    private val queue = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "ailink-sherpa-onnx")
    }
    private var recognizer: OfflineRecognizer? = null
    private var loadedModel: Model? = null
    private var voiceDetector: Vad? = null

    init {
        appContext.registerComponentCallbacks(object : ComponentCallbacks2 {
            override fun onTrimMemory(level: Int) {
                if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) {
                    releaseAll()
                }
            }

            override fun onConfigurationChanged(newConfig: Configuration) {}

            @Deprecated("Deprecated in Java")
            override fun onLowMemory() {
                releaseAll()
            }
        })
    }

    private fun releaseAll() {
        queue.execute {
            recognizer?.release()
            recognizer = null
            loadedModel = null
            voiceDetector?.release()
            voiceDetector = null
        }
    }

    fun unloadIfLoaded(model: Model) {
        queue.execute {
            if (loadedModel == model) {
                recognizer?.release()
                recognizer = null
                loadedModel = null
            }
        }
    }

    fun transcribe(
        audio: ByteArray,
        model: Model,
        onStarted: () -> Unit,
        complete: (Result<String>) -> Unit,
    ): Future<*> = queue.submit {
        onStarted()
        complete(runCatching { decodePcm16(audio, model) })
    }

    fun transcribeFile(file: File, model: Model = Model.SENSE_VOICE): String =
        runOnQueue { decode(readClip(file), model) }

    fun waveformFile(file: File): ByteArray {
        val samples = readClip(file)
        val count = minOf(128, samples.size)
        return ByteArray(count) { index ->
            val start = index * samples.size / count
            val end = (index + 1) * samples.size / count
            var peak = 0f
            for (position in start until end) {
                val sample = samples[position]
                if (sample.isFinite()) peak = maxOf(peak, kotlin.math.abs(sample))
            }
            kotlin.math.round(minOf(1f, peak) * 255).toInt().toByte()
        }
    }

    fun pcmFile(file: File): ByteArray =
        runOnQueue {
            val samples = readClip(file)
            val pcm = ByteArray(samples.size * 2)
            for (i in samples.indices) {
                val clamped = maxOf(-1f, minOf(1f, samples[i]))
                val value = kotlin.math.round(clamped * 32_767f).toInt().coerceIn(-32_768, 32_767)
                pcm[i * 2] = (value and 0xFF).toByte()
                pcm[i * 2 + 1] = ((value ushr 8) and 0xFF).toByte()
            }
            pcm
        }

    fun analyzeFile(file: File, transcribe: Boolean): Map<String, Any> =
        runOnQueue { analyze(readClip(file), transcribe) }

    fun diarizeClips(clips: List<RecordingClip>): List<Map<String, Any>> =
        runOnQueue {
            withConcatenatedPcm(clips) { audio, ranges ->
                recognizer?.release()
                recognizer = null
                loadedModel = null
                val turns = speakerTurns(audio)
                sliceSpeakerTurns(turns, ranges).map { segment ->
                    mapOf(
                        "part" to segment.part,
                        "start" to segment.startMs,
                        "end" to segment.endMs,
                        "globalStart" to segment.globalStartMs,
                        "speakers" to segment.speakers,
                    )
                }
            }
        }

    fun transcribeSegments(file: File, segments: List<ClipSegment>, model: Model): List<Map<String, Any>> =
        runOnQueue {
            val samples = readClip(file)
            val transcript = mutableListOf<Map<String, Any>>()
            for (seg in segments) {
                val startSample = (seg.startMs.toLong() * 16L).toInt().coerceIn(0, samples.size)
                val endSample = (seg.endMs.toLong() * 16L).toInt().coerceIn(startSample, samples.size)
                if (endSample - startSample < 1_600 || seg.speakers.isEmpty()) continue
                val text = decode(samples.copyOfRange(startSample, endSample), model).trim()
                if (text.isNotEmpty()) {
                    transcript.add(
                        mapOf(
                            "start" to seg.globalStartMs,
                            "speakers" to seg.speakers,
                            "text" to text,
                        ),
                    )
                }
            }
            transcript
        }

    fun transcribeSpeakers(clips: List<RecordingClip>, model: Model): List<Map<String, Any>> =
        runOnQueue {
            withConcatenatedPcm(clips) { audio, ranges ->
                recognizer?.release()
                recognizer = null
                loadedModel = null
                val turns = speakerTurns(audio)
                val transcript = mutableListOf<Map<String, Any>>()
                var firstClip = 0
                for ((turnRange, speakers) in turns) {
                    while (firstClip < ranges.size && ranges[firstClip].samples.last < turnRange.first) {
                        firstClip++
                    }
                    var groupStart: Int? = null
                    var groupEnd = 0
                    var groupOriginClip: ClipRange? = null
                    var previousClipUpper: Int? = null

                    fun flushGroup() {
                        val start = groupStart ?: return
                        val origin = groupOriginClip ?: return
                        if (groupEnd <= start) return
                        val text = decode(audio.copyOfRange(start, groupEnd), model).trim()
                        if (text.isNotEmpty()) {
                            transcript.add(
                                mapOf(
                                    "start" to origin.offsetMs + (start - origin.samples.first) / 16L,
                                    "speakers" to speakers,
                                    "text" to text,
                                ),
                            )
                        }
                        groupStart = null
                        groupOriginClip = null
                    }

                    for (index in firstClip until ranges.size) {
                        val clip = ranges[index]
                        if (clip.samples.first > turnRange.last) break
                        val start = maxOf(clip.samples.first, turnRange.first)
                        val end = minOf(clip.samples.last + 1, turnRange.last + 1)
                        if (previousClipUpper != null && previousClipUpper == clip.samples.first && groupStart != null) {
                            groupEnd = maxOf(groupEnd, end)
                        } else {
                            flushGroup()
                            groupStart = start
                            groupEnd = end
                            groupOriginClip = clip
                        }
                        previousClipUpper = clip.samples.last + 1
                    }
                    flushGroup()
                }
                transcript
            }
        }

    private fun <T> runOnQueue(block: () -> T): T {
        try {
            return queue.submit(Callable { block() }).get()
        } catch (error: java.util.concurrent.ExecutionException) {
            throw (error.cause ?: error)
        }
    }

    private fun analyze(samples: FloatArray, transcribe: Boolean): Map<String, Any> {
        val frame = 1_600
        val labels = Array((samples.size + frame - 1) / frame) { "ambient" }
        val detector = loadVoiceDetector()
        detector.reset()
        detector.acceptWaveform(samples)
        detector.flush()
        while (!detector.empty()) {
            val segment = detector.front()
            val first = maxOf(0, (segment.start / frame).toInt() - 4)
            val end = minOf(labels.size, ((segment.start + segment.samples.size + frame - 1) / frame).toInt() + 4)
            for (index in first until end) {
                labels[index] = "speech"
            }
            detector.pop()
        }
        for (index in labels.indices) {
            if (labels[index] != "ambient") continue
            val start = index * frame
            val end = minOf(start + frame, samples.size)
            var squareSum = 0f
            var peak = 0f
            for (i in start until end) {
                val value = samples[i]
                squareSum += value * value
                peak = maxOf(peak, abs(value))
            }
            if (peak < 0.012f && squareSum < (end - start) * 0.00000625f) {
                labels[index] = "silence"
            }
        }
        val spans = mutableListOf<MutableMap<String, Any>>()
        val kept = FloatBuilder()
        var offset = 0
        while (offset < labels.size) {
            var end = offset + 1
            while (end < labels.size && labels[end] == labels[offset]) end++
            val lastSample = minOf(end * frame, samples.size)
            val kind = if (labels[offset] == "silence" && end - offset < 15) "ambient" else labels[offset]
            val startMs = offset * 100
            val endMs = ceil(lastSample / 16.0).toInt()
            if (spans.isNotEmpty() && spans.last()["kind"] == kind) {
                spans.last()["end"] = endMs
            } else {
                spans.add(mutableMapOf("start" to startMs, "end" to endMs, "kind" to kind))
            }
            if (transcribe && kind != "silence") {
                kept.append(samples, offset * frame, lastSample)
            }
            offset = end
        }
        val result = mutableMapOf<String, Any>("spans" to spans)
        if (transcribe) {
            result["text"] = if (kept.size == 0) "" else decode(kept.toFloatArray(), Model.SENSE_VOICE)
        }
        return result
    }

    private fun speakerTurns(audio: FloatArray): List<Pair<IntRange, List<Int>>> {
        val folder = models.installed(ModelPackNames.SPEAKERS)
        val diarizer = OfflineSpeakerDiarization(
            assetManager = null,
            config = OfflineSpeakerDiarizationConfig(
                segmentation = OfflineSpeakerSegmentationModelConfig(
                    pyannote = OfflineSpeakerSegmentationPyannoteModelConfig(
                        model = File(folder, "model.onnx").absolutePath,
                    ),
                    numThreads = 2,
                ),
                embedding = SpeakerEmbeddingExtractorConfig(
                    model = File(folder, "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx").absolutePath,
                    numThreads = 2,
                ),
                clustering = FastClusteringConfig(numClusters = -1, threshold = 0.5f),
                minDurationOn = 0.25f,
                minDurationOff = 0.3f,
            ),
        )
        try {
            val segments = diarizer.process(audio)
            if (segments.isEmpty()) return emptyList()
            val sorted = segments.sortedBy { it.start }
            val ids = HashMap<Int, Int>()
            val changes = TreeMap<Int, MutableMap<Int, Int>>()
            for (segment in sorted) {
                if (!segment.start.isFinite() || !segment.end.isFinite()) continue
                val start = (segment.start * 16_000.0).toInt().coerceIn(0, audio.size)
                val end = (segment.end * 16_000.0).toInt().coerceIn(0, audio.size)
                if (end <= start) continue
                val id = ids.getOrPut(segment.speaker) { ids.size + 1 }
                val startMap = changes.getOrPut(start) { HashMap() }
                startMap[id] = (startMap[id] ?: 0) + 1
                val endMap = changes.getOrPut(end) { HashMap() }
                endMap[id] = (endMap[id] ?: 0) - 1
            }
            val active = HashMap<Int, Int>()
            var previous = 0
            val turns = mutableListOf<Pair<IntRange, List<Int>>>()
            for ((position, deltas) in changes) {
                val speakers = active.keys.sorted()
                if (speakers.isNotEmpty() && position > previous) {
                    val last = turns.lastOrNull()
                    if (last != null && last.first.last + 1 == previous && last.second == speakers) {
                        turns[turns.lastIndex] = (last.first.first until position) to speakers
                    } else {
                        turns.add((previous until position) to speakers)
                    }
                }
                for ((id, delta) in deltas) {
                    val value = (active[id] ?: 0) + delta
                    if (value > 0) active[id] = value else active.remove(id)
                }
                previous = position
            }
            return turns
        } finally {
            diarizer.release()
        }
    }

    private fun <T> withConcatenatedPcm(
        clips: List<RecordingClip>,
        body: (FloatArray, List<ClipRange>) -> T,
    ): T {
        val builder = FloatBuilder()
        val ranges = mutableListOf<ClipRange>()
        var previousEnd: Long? = null
        for (clip in clips) {
            val samples = readClip(clip.file)
            if (previousEnd != null && clip.offsetMs > previousEnd) {
                val paddingSamples = (minOf(500L, clip.offsetMs - previousEnd) * 16L).toInt()
                if (paddingSamples > 0) builder.appendZeros(paddingSamples)
            }
            val start = builder.size
            builder.append(samples, 0, samples.size)
            val end = builder.size
            ranges.add(ClipRange(start until end, clip.offsetMs))
            previousEnd = clip.offsetMs + samples.size / 16L
        }
        if (builder.size <= 0) throw InvalidAudioException("Empty audio")
        return body(builder.toFloatArray(), ranges)
    }

    private fun loadVoiceDetector(): Vad {
        voiceDetector?.let { return it }
        val loaded = Vad(
            assetManager = appContext.assets,
            config = VadModelConfig(
                sileroVadModelConfig = SileroVadModelConfig(
                    model = "silero_vad.onnx",
                    threshold = 0.35f,
                    minSilenceDuration = 0.35f,
                    minSpeechDuration = 0.15f,
                    maxSpeechDuration = 30f,
                    windowSize = 512,
                ),
                sampleRate = 16_000,
                numThreads = 1,
            ),
        )
        voiceDetector = loaded
        return loaded
    }

    private fun readClip(file: File): FloatArray {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(file.absolutePath)
            var trackIndex = -1
            var trackFormat: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    trackIndex = i
                    trackFormat = format
                    break
                }
            }
            val format = trackFormat ?: throw InvalidAudioException("No audio track")
            val mime = format.getString(MediaFormat.KEY_MIME) ?: throw InvalidAudioException("Missing mime")
            extractor.selectTrack(trackIndex)

            var sampleRate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            if (sampleRate <= 0 || sampleRate > 96_000 || channels <= 0 || channels > 2) {
                throw InvalidAudioException("Unsupported audio format")
            }
            var pcmEncoding = if (format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                format.getInteger(MediaFormat.KEY_PCM_ENCODING)
            } else {
                AudioFormat.ENCODING_PCM_16BIT
            }

            codec = MediaCodec.createDecoderByType(mime).apply {
                configure(format, null, null, 0)
                start()
            }

            val monoBuilder = FloatBuilder()
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            while (!outputDone) {
                if (!inputDone) {
                    val inputIndex = codec.dequeueInputBuffer(10_000)
                    if (inputIndex >= 0) {
                        val buffer = codec.getInputBuffer(inputIndex)
                        if (buffer != null) {
                            val sampleSize = extractor.readSampleData(buffer, 0)
                            if (sampleSize < 0) {
                                codec.queueInputBuffer(
                                    inputIndex,
                                    0,
                                    0,
                                    0L,
                                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                inputDone = true
                            } else {
                                codec.queueInputBuffer(inputIndex, 0, sampleSize, extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }
                }
                val outputIndex = codec.dequeueOutputBuffer(info, 10_000)
                when {
                    outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFormat = codec.outputFormat
                        if (outFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            sampleRate = outFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (outFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            channels = outFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (outFormat.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                            pcmEncoding = outFormat.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                        if (sampleRate <= 0 || sampleRate > 96_000 || channels <= 0 || channels > 2) {
                            throw InvalidAudioException("Unsupported decoded audio format")
                        }
                    }

                    outputIndex >= 0 -> {
                        val outBuffer = codec.getOutputBuffer(outputIndex)
                        if (outBuffer != null && info.size > 0) {
                            outBuffer.position(info.offset)
                            outBuffer.limit(info.offset + info.size)
                            outBuffer.order(ByteOrder.LITTLE_ENDIAN)
                            if (pcmEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                                val floats = outBuffer.asFloatBuffer()
                                val frameCount = floats.remaining() / channels
                                for (f in 0 until frameCount) {
                                    var sum = 0f
                                    for (c in 0 until channels) sum += floats.get()
                                    monoBuilder.append(sum / channels)
                                }
                            } else {
                                val shorts = outBuffer.asShortBuffer()
                                val frameCount = shorts.remaining() / channels
                                for (f in 0 until frameCount) {
                                    var sum = 0f
                                    for (c in 0 until channels) sum += shorts.get() / 32_768f
                                    monoBuilder.append(sum / channels)
                                }
                            }
                            if (monoBuilder.size > sampleRate * 40) {
                                throw InvalidAudioException("Clip exceeds 40s limit")
                            }
                        }
                        codec.releaseOutputBuffer(outputIndex, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputDone = true
                        }
                    }
                }
            }
            val mono = monoBuilder.toFloatArray()
            if (mono.isEmpty()) throw InvalidAudioException("Decoded audio is empty")
            return if (sampleRate == 16_000) mono else resampleLinear(mono, sampleRate, 16_000)
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            try {
                codec?.release()
            } catch (_: Exception) {
            }
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun resampleLinear(input: FloatArray, fromRate: Int, toRate: Int): FloatArray {
        val outputLength = maxOf(1, (input.size.toLong() * toRate / fromRate).toInt())
        if (outputLength > 40 * toRate) throw InvalidAudioException("Resampled clip exceeds 40s limit")
        val ratio = fromRate.toDouble() / toRate.toDouble()
        return FloatArray(outputLength) { i ->
            val pos = i * ratio
            val index = pos.toInt()
            val frac = (pos - index).toFloat()
            val s0 = input[index.coerceIn(0, input.lastIndex)]
            val s1 = input[(index + 1).coerceIn(0, input.lastIndex)]
            s0 + (s1 - s0) * frac
        }
    }

    private fun decodePcm16(audio: ByteArray, model: Model): String {
        if (audio.isEmpty() || audio.size % 2 != 0 || audio.size > 2 * 1024 * 1024) {
            throw InvalidAudioException("Invalid PCM16 input")
        }
        val samples = FloatArray(audio.size / 2) { index ->
            val lo = audio[index * 2].toInt() and 0xFF
            val hi = audio[index * 2 + 1].toInt()
            val value = (hi shl 8) or lo
            value / 32_768f
        }
        return decode(samples, model)
    }

    private fun decode(samples: FloatArray, model: Model): String {
        if (samples.isEmpty()) return ""
        val maxLength = (if (model == Model.QWEN) 20 else 30) * 16_000
        if (samples.size > maxLength) {
            var start = 0
            val segments = mutableListOf<String>()
            while (start < samples.size) {
                val limit = minOf(start + maxLength, samples.size)
                var end = limit
                if (limit < samples.size) {
                    var quietest = Float.POSITIVE_INFINITY
                    var candidate = limit - 16_000
                    while (candidate <= limit) {
                        var energy = 0f
                        for (i in (candidate - 800) until candidate) {
                            val v = samples[i]
                            energy += v * v
                        }
                        if (energy < quietest) {
                            quietest = energy
                            end = candidate
                        }
                        candidate += 800
                    }
                }
                segments.add(decode(samples.copyOfRange(start, end), model))
                start = end
            }
            return segments.filter { it.isNotEmpty() }.joinToString("\n")
        }
        val activeRecognizer = loadRecognizer(model)
        val stream = activeRecognizer.createStream()
        return try {
            stream.acceptWaveform(samples, 16_000)
            activeRecognizer.decode(stream)
            activeRecognizer.getResult(stream).text
        } finally {
            stream.release()
        }
    }

    private fun loadRecognizer(model: Model): OfflineRecognizer {
        val current = recognizer
        if (current != null && loadedModel == model) return current
        current?.release()
        recognizer = null
        loadedModel = null
        val created = when (model) {
            Model.QWEN -> makeQwenRecognizer()
            Model.SENSE_VOICE -> makeSenseVoiceRecognizer()
        }
        recognizer = created
        loadedModel = model
        return created
    }

    private fun makeQwenRecognizer(): OfflineRecognizer {
        val folder = models.installed(OfflineSpeechModels.Pack.QWEN)
        return OfflineRecognizer(
            assetManager = null,
            config = OfflineRecognizerConfig(
                featConfig = FeatureConfig(sampleRate = 16_000, featureDim = 80),
                modelConfig = OfflineModelConfig(
                    qwen3Asr = OfflineQwen3AsrModelConfig(
                        convFrontend = File(folder, "conv_frontend.onnx").absolutePath,
                        encoder = File(folder, "encoder.int8.onnx").absolutePath,
                        decoder = File(folder, "decoder.int8.onnx").absolutePath,
                        tokenizer = File(folder, "tokenizer").absolutePath,
                        maxTotalLen = 512,
                        maxNewTokens = 256,
                        temperature = 1e-6f,
                        topP = 0.8f,
                        seed = 42,
                    ),
                    numThreads = 2,
                ),
            ),
        )
    }

    private fun makeSenseVoiceRecognizer(): OfflineRecognizer {
        val folder = models.installed(OfflineSpeechModels.Pack.SENSE_VOICE)
        return OfflineRecognizer(
            assetManager = null,
            config = OfflineRecognizerConfig(
                featConfig = FeatureConfig(sampleRate = 16_000, featureDim = 80),
                modelConfig = OfflineModelConfig(
                    senseVoice = OfflineSenseVoiceModelConfig(
                        model = File(folder, "model.int8.onnx").absolutePath,
                        language = "auto",
                        useInverseTextNormalization = true,
                    ),
                    tokens = File(folder, "tokens.txt").absolutePath,
                    numThreads = 2,
                ),
            ),
        )
    }

    private object ModelPackNames {
        val SPEAKERS = OfflineSpeechModels.Pack.SPEAKERS
    }

    private class FloatBuilder(initialCapacity: Int = 16_000) {
        private var data = FloatArray(initialCapacity)
        var size = 0
            private set

        fun append(value: Float) {
            ensure(size + 1)
            data[size++] = value
        }

        fun append(source: FloatArray, from: Int, to: Int) {
            val count = to - from
            if (count <= 0) return
            ensure(size + count)
            System.arraycopy(source, from, data, size, count)
            size += count
        }

        fun appendZeros(count: Int) {
            if (count <= 0) return
            ensure(size + count)
            java.util.Arrays.fill(data, size, size + count, 0f)
            size += count
        }

        fun toFloatArray(): FloatArray = data.copyOf(size)

        private fun ensure(needed: Int) {
            if (needed <= data.size) return
            var next = maxOf(1024, data.size)
            while (next < needed) {
                next = minOf(Int.MAX_VALUE / 2, next * 2)
                if (next == Int.MAX_VALUE / 2 && next < needed) {
                    next = needed
                    break
                }
            }
            data = data.copyOf(next)
        }
    }

    companion object {
        @Volatile private var instance: OfflineSpeechRecognizer? = null

        fun get(context: Context): OfflineSpeechRecognizer {
            val existing = instance
            if (existing != null) return existing
            return synchronized(this) {
                instance ?: OfflineSpeechRecognizer(context).also { instance = it }
            }
        }

        fun sliceSpeakerTurns(
            turns: List<Pair<IntRange, List<Int>>>,
            clipRanges: List<ClipRange>,
        ): List<SpeakerSegment> {
            val result = mutableListOf<SpeakerSegment>()
            var firstClip = 0
            for ((turnRange, speakers) in turns) {
                while (firstClip < clipRanges.size && clipRanges[firstClip].samples.last < turnRange.first) {
                    firstClip++
                }
                for (partIndex in firstClip until clipRanges.size) {
                    val clip = clipRanges[partIndex]
                    if (clip.samples.first > turnRange.last) break
                    val start = maxOf(clip.samples.first, turnRange.first)
                    val end = minOf(clip.samples.last + 1, turnRange.last + 1)
                    if (end - start < 4_000) continue
                    val localStartMs = (start - clip.samples.first) / 16
                    val localEndMs = (end - clip.samples.first) / 16
                    val globalStartMs = clip.offsetMs + localStartMs.toLong()
                    val last = result.lastOrNull()
                    if (last != null &&
                        last.part == partIndex &&
                        last.speakers == speakers &&
                        localStartMs - last.endMs <= 300
                    ) {
                        result[result.lastIndex] = last.copy(endMs = maxOf(last.endMs, localEndMs))
                    } else {
                        result.add(
                            SpeakerSegment(
                                part = partIndex,
                                startMs = localStartMs,
                                endMs = localEndMs,
                                globalStartMs = globalStartMs,
                                speakers = speakers,
                            ),
                        )
                    }
                }
            }
            return result
        }
    }
}
