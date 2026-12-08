package com.maxhall.ailink

import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.CancellationException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorCompletionService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

class OfflineSpeechModels(private val rootDir: File) {
    enum class Pack(val id: String) {
        SENSE_VOICE("sensevoice"),
        QWEN("qwen"),
        SPEAKERS("speakers");

        val assets: List<Asset>
            get() = when (this) {
                SENSE_VOICE -> {
                    val bases = listOf(
                        "https://oss.tools24.uk/ai-link/models/sensevoice-small-int8-2024-07-17/",
                        "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/2365baeacb507f821a0c8120fcee3d484dba7a07/",
                    )
                    listOf(
                        Asset(
                            "model.int8.onnx",
                            bases,
                            "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
                            239_233_841L,
                            parallel = true,
                        ),
                        Asset(
                            "tokens.txt",
                            bases,
                            "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
                            315_894L,
                        ),
                    )
                }

                QWEN -> {
                    val bases = listOf(
                        "https://oss.tools24.uk/ai-link/models/qwen3-asr-0.6b-int8-2026-03-25/",
                        "https://huggingface.co/csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25/resolve/68818b2313fe77bd06f6a7c5068ff3ef59d02b8a/",
                    )
                    listOf(
                        Asset(
                            "conv_frontend.onnx",
                            bases,
                            "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e",
                            44_148_281L,
                        ),
                        Asset(
                            "encoder.int8.onnx",
                            bases,
                            "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9",
                            182_491_662L,
                            parallel = true,
                        ),
                        Asset(
                            "decoder.int8.onnx",
                            bases,
                            "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771",
                            755_914_231L,
                            parallel = true,
                        ),
                        Asset(
                            "tokenizer/merges.txt",
                            bases,
                            "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
                            1_671_853L,
                        ),
                        Asset(
                            "tokenizer/tokenizer_config.json",
                            bases,
                            "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
                            12_487L,
                        ),
                        Asset(
                            "tokenizer/vocab.json",
                            bases,
                            "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
                            2_776_833L,
                        ),
                    )
                }

                SPEAKERS -> {
                    val cdn = "https://oss.tools24.uk/ai-link/models/speakers-v1/"
                    listOf(
                        Asset(
                            "model.onnx",
                            listOf(
                                cdn,
                                "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0/resolve/9403a6902bb58e3d5ae8c7e77c3422de279db2e0/",
                            ),
                            "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079",
                            5_992_913L,
                        ),
                        Asset(
                            "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx",
                            listOf(
                                cdn,
                                "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/",
                            ),
                            "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25",
                            28_281_139L,
                        ),
                    )
                }
            }

        companion object {
            fun fromId(id: String?): Pack? = entries.firstOrNull { it.id == id }
        }
    }

    data class Asset(
        val name: String,
        val bases: List<String>,
        val sha256: String,
        val bytes: Long,
        val parallel: Boolean = false,
    ) {
        val sources: List<String> = bases.map { it + name }
        val parallelBytes: Long? = if (parallel) bytes else null
    }

    data class DownloadProgress(
        val pack: Pack,
        val fileIndex: Int,
        val totalFiles: Int,
        val bytesWritten: Long,
        val bytesExpected: Long,
        val packBytesWritten: Long,
        val packBytesExpected: Long,
        val receivedBytes: Long,
        val verifying: Boolean,
    ) {
        fun toMap(): Map<String, Any> = mapOf(
            "pack" to pack.id,
            "fileIndex" to fileIndex,
            "totalFiles" to totalFiles,
            "bytesWritten" to bytesWritten,
            "bytesExpected" to bytesExpected,
            "packBytesWritten" to packBytesWritten,
            "packBytesExpected" to packBytesExpected,
            "receivedBytes" to receivedBytes,
            "verifying" to verifying,
        )
    }

    data class PackStatus(
        val installed: Boolean,
        val bytes: Long,
        val partialBytes: Long,
    )

    private class DownloadJob {
        val cancelled = AtomicBoolean(false)
        val connections = CopyOnWriteArrayList<HttpURLConnection>()
        @Volatile var future: Future<Unit>? = null

        fun cancel() {
            cancelled.set(true)
            for (connection in connections) {
                try {
                    connection.disconnect()
                } catch (_: Exception) {
                }
            }
        }
    }

    private class RangeUnsupportedException : Exception()
    private class RangeNotSatisfiableException : Exception()

    private sealed interface DownloadOutcome {
        data class Downloaded(val bytesWritten: Long, val bytesExpected: Long) : DownloadOutcome
        data object RangeNotSatisfiable : DownloadOutcome
    }

    @Volatile private var progressHandler: ((DownloadProgress) -> Unit)? = null
    private val jobs = ConcurrentHashMap<Pack, DownloadJob>()
    private val coordinatorExecutor = Executors.newCachedThreadPool()

    fun setProgressHandler(handler: ((DownloadProgress) -> Unit)?) {
        progressHandler = handler
    }

    fun location(pack: Pack): File = File(rootDir, "${pack.id}-1")

    fun stagingLocation(pack: Pack): File = File(rootDir, "${pack.id}.partial")

    fun installed(pack: Pack): File {
        val folder = location(pack)
        val complete = pack.assets.all { File(folder, it.name).isFile }
        if (!complete) throw IllegalStateException("Offline model ${pack.id} is not installed")
        return folder
    }

    fun status(pack: Pack): PackStatus {
        val installedFolder = runCatching { installed(pack) }.getOrNull()
        if (installedFolder != null) {
            return PackStatus(installed = true, bytes = directoryBytes(installedFolder), partialBytes = 0L)
        }
        return PackStatus(installed = false, bytes = 0L, partialBytes = directoryBytes(stagingLocation(pack)))
    }

    fun prepare(pack: Pack) {
        if (runCatching { installed(pack) }.isSuccess) return
        val created = DownloadJob()
        val existing = jobs.putIfAbsent(pack, created)
        val job = existing ?: created
        if (existing == null) {
            job.future = coordinatorExecutor.submit<Unit> {
                try {
                    downloadPack(pack, job)
                } finally {
                    jobs.remove(pack, job)
                }
            }
        }
        try {
            job.future?.get()
        } catch (error: java.util.concurrent.ExecutionException) {
            throw (error.cause ?: error)
        }
    }

    fun cancelDownload(pack: Pack) {
        val job = jobs[pack] ?: return
        job.cancel()
        try {
            job.future?.get()
        } catch (_: Exception) {
        }
        jobs.remove(pack, job)
    }

    fun remove(pack: Pack) {
        cancelDownload(pack)
        location(pack).deleteRecursively()
        stagingLocation(pack).deleteRecursively()
    }

    private fun downloadPack(pack: Pack, job: DownloadJob) {
        if (!rootDir.exists() && !rootDir.mkdirs()) {
            throw IllegalStateException("Cannot create OfflineSpeechModels root")
        }
        val folder = location(pack)
        val staging = stagingLocation(pack)
        if (!staging.exists() && !staging.mkdirs()) {
            throw IllegalStateException("Cannot create staging directory")
        }
        val assets = pack.assets
        val totalFiles = assets.size
        val packBytesExpected = assets.sumOf { it.bytes }
        var completedBytes = 0L

        for ((offset, asset) in assets.withIndex()) {
            checkCancelled(job)
            val fileIndex = offset + 1
            val bytesBeforeFile = completedBytes
            val report: (Long, Long, Long, Boolean) -> Unit = { written, expected, received, verifying ->
                progressHandler?.invoke(
                    DownloadProgress(
                        pack = pack,
                        fileIndex = fileIndex,
                        totalFiles = totalFiles,
                        bytesWritten = written,
                        bytesExpected = expected,
                        packBytesWritten = bytesBeforeFile + minOf(written, asset.bytes),
                        packBytesExpected = packBytesExpected,
                        receivedBytes = received,
                        verifying = verifying,
                    ),
                )
            }
            val target = File(staging, asset.name)
            if (target.isFile) {
                completedBytes += asset.bytes
                continue
            }
            val partFile = File(staging, "${asset.name}.part")
            partFile.parentFile?.mkdirs()

            var lastError: Throwable = IllegalStateException("Download failed")
            var completed = false
            for (source in asset.sources) {
                checkCancelled(job)
                var attempt = 0
                while (attempt < 2) {
                    attempt++
                    checkCancelled(job)
                    val existing = if (partFile.isFile) partFile.length() else 0L
                    report(existing, -1L, 0L, false)
                    try {
                        val outcome = downloadAsset(
                            url = source,
                            partFile = partFile,
                            parallelBytes = asset.parallelBytes,
                            job = job,
                        ) { written, expected, received ->
                            report(written, expected, received, false)
                        }
                        val written: Long
                        val expected: Long
                        val retryAfterReset: Boolean
                        when (outcome) {
                            is DownloadOutcome.Downloaded -> {
                                written = outcome.bytesWritten
                                expected = outcome.bytesExpected
                                retryAfterReset = false
                            }

                            DownloadOutcome.RangeNotSatisfiable -> {
                                written = if (partFile.isFile) partFile.length() else existing
                                expected = written
                                retryAfterReset = true
                            }
                        }
                        report(written, expected, 0L, true)
                        if (sha256(partFile, job) == asset.sha256) {
                            checkCancelled(job)
                            if (target.exists()) target.delete()
                            check(partFile.renameTo(target)) { "Failed to move verified model file" }
                            completed = true
                            break
                        }
                        partFile.delete()
                        if (retryAfterReset && attempt < 2) {
                            continue
                        }
                        throw IllegalStateException("Checksum mismatch for ${asset.name}")
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Throwable) {
                        lastError = error
                        break
                    }
                }
                if (completed) break
            }
            if (!completed) throw lastError
            completedBytes += asset.bytes
        }

        checkCancelled(job)
        if (folder.exists()) {
            folder.deleteRecursively()
        }
        check(staging.renameTo(folder)) { "Failed to activate downloaded model pack ${pack.id}" }
    }

    private fun downloadAsset(
        url: String,
        partFile: File,
        parallelBytes: Long?,
        job: DownloadJob,
        onProgress: (Long, Long, Long) -> Unit,
    ): DownloadOutcome {
        if (parallelBytes != null) {
            val rangesDir = File(partFile.parentFile, "${partFile.name}.ranges")
            val prefix = if (partFile.isFile) partFile.length() else 0L
            if (prefix == parallelBytes) {
                rangesDir.deleteRecursively()
                return DownloadOutcome.Downloaded(parallelBytes, parallelBytes)
            }
            if (parallelBytes - prefix >= 16L * 1024L * 1024L || rangesDir.exists()) {
                try {
                    downloadSlices(url, partFile, rangesDir, prefix, parallelBytes, job, onProgress)
                    return DownloadOutcome.Downloaded(parallelBytes, parallelBytes)
                } catch (_: RangeUnsupportedException) {
                    checkCancelled(job)
                    rangesDir.deleteRecursively()
                }
            }
        }
        return downloadSingle(url, partFile, sliceRange = null, total = -1L, job = job, onProgress = onProgress)
    }

    private fun downloadSlices(
        url: String,
        partFile: File,
        rangesDir: File,
        prefix: Long,
        total: Long,
        job: DownloadJob,
        onProgress: (Long, Long, Long) -> Unit,
    ) {
        if (prefix >= total) throw RangeUnsupportedException()
        val plan = File(rangesDir, "start")
        val restored = runCatching { plan.readText().trim().toLong() }.getOrNull()
        val start = if (restored != null && restored in 0L..prefix) {
            restored
        } else {
            rangesDir.deleteRecursively()
            if (!rangesDir.mkdirs()) throw IllegalStateException("Cannot create ranges dir")
            plan.writeText(prefix.toString())
            prefix
        }

        val count = 4
        val remaining = total - start
        data class SliceSpec(val lower: Long, val upper: Long, val file: File) {
            val length: Long get() = upper - lower
            fun alreadyAssembled(prefixLen: Long): Long = maxOf(0L, minOf(prefixLen, upper) - lower)
        }

        val parts = (0 until count).mapNotNull { index ->
            val lower = start + remaining * index / count
            val upper = start + remaining * (index + 1) / count
            if (upper > maxOf(lower, prefix)) {
                SliceSpec(lower, upper, File(rangesDir, "slice-$index"))
            } else {
                null
            }
        }
        val written = LongArray(parts.size) { index ->
            val spec = parts[index]
            val saved = if (spec.file.isFile) spec.file.length() else 0L
            maxOf(0L, minOf(saved, spec.length) - spec.alreadyAssembled(prefix))
        }
        val progressLock = Any()
        onProgress(prefix + written.sum(), total, 0L)

        val pool = Executors.newFixedThreadPool(maxOf(1, parts.size))
        val completion = ExecutorCompletionService<Unit>(pool)
        try {
            val futures = parts.mapIndexed { index, spec ->
                completion.submit {
                    checkCancelled(job)
                    val len = spec.length
                    val saved = if (spec.file.isFile) spec.file.length() else 0L
                    if (saved == len) return@submit
                    if (saved > len) spec.file.delete()
                    val outcome = downloadSingle(
                        url = url,
                        partFile = spec.file,
                        sliceRange = spec.lower until spec.upper,
                        total = total,
                        job = job,
                    ) { partWritten, _, received ->
                        synchronized(progressLock) {
                            written[index] = maxOf(0L, partWritten - spec.alreadyAssembled(prefix))
                            onProgress(prefix + written.sum(), total, received)
                        }
                    }
                    val downloaded = outcome as? DownloadOutcome.Downloaded
                    if (downloaded == null || downloaded.bytesWritten != len) {
                        throw IllegalStateException("Slice incomplete")
                    }
                }
            }
            for (i in futures.indices) {
                try {
                    completion.take().get()
                } catch (error: java.util.concurrent.ExecutionException) {
                    for (other in futures) other.cancel(true)
                    throw (error.cause ?: error)
                }
            }
        } finally {
            pool.shutdownNow()
        }

        checkCancelled(job)
        RandomAccessFile(partFile, "rw").use { output ->
            if (output.length() != prefix) throw IllegalStateException("Unexpected prefix size")
            output.seek(prefix)
            val buffer = ByteArray(1024 * 1024)
            for (spec in parts) {
                checkCancelled(job)
                RandomAccessFile(spec.file, "r").use { input ->
                    input.seek(spec.alreadyAssembled(prefix))
                    while (true) {
                        checkCancelled(job)
                        val read = input.read(buffer)
                        if (read <= 0) break
                        output.write(buffer, 0, read)
                    }
                }
                output.fd.sync()
                spec.file.delete()
            }
        }
        if (partFile.length() != total) throw IllegalStateException("Merged file size mismatch")
        rangesDir.deleteRecursively()
    }

    private fun downloadSingle(
        url: String,
        partFile: File,
        sliceRange: LongRange?,
        total: Long,
        job: DownloadJob,
        onProgress: (Long, Long, Long) -> Unit,
    ): DownloadOutcome {
        checkCancelled(job)
        val offset = if (partFile.isFile) partFile.length() else 0L
        val rangeHeader = when {
            sliceRange != null -> "bytes=${sliceRange.first + offset}-${sliceRange.last}"
            offset > 0 -> "bytes=$offset-"
            else -> null
        }
        val connection = openFollowingRedirects(url, rangeHeader, job)
        try {
            val status = connection.responseCode
            val contentLength = connection.contentLengthLong
            val contentRange = parseContentRange(connection.getHeaderField("Content-Range"))
            if (sliceRange != null) {
                val sliceLength = sliceRange.last - sliceRange.first + 1L
                val valid = status == 206 &&
                    contentRange != null &&
                    contentRange.start == sliceRange.first + offset &&
                    contentRange.end == sliceRange.last &&
                    contentRange.total == total &&
                    (contentLength < 0 || contentLength == sliceLength - offset)
                if (!valid) {
                    if (status == 200 || status == 206 || status == 416) {
                        throw RangeUnsupportedException()
                    }
                    throw IllegalStateException("HTTP $status")
                }
                return streamBody(connection, partFile, offset, sliceLength, job, onProgress)
            }
            if (status == 206 && offset > 0) {
                if (contentRange == null || contentRange.start != offset) {
                    throw IllegalStateException("Invalid Content-Range")
                }
                val expected = contentRange.total
                    ?: if (contentLength > 0) offset + contentLength else -1L
                return streamBody(connection, partFile, offset, expected, job, onProgress)
            }
            if (status == 416 && offset > 0) {
                return DownloadOutcome.RangeNotSatisfiable
            }
            if (status != 200) {
                throw IllegalStateException("HTTP $status")
            }
            return streamBody(connection, partFile, 0L, contentLength, job, onProgress)
        } finally {
            job.connections.remove(connection)
            try {
                connection.disconnect()
            } catch (_: Exception) {
            }
        }
    }

    private fun openFollowingRedirects(
        initialUrl: String,
        rangeHeader: String?,
        job: DownloadJob,
    ): HttpURLConnection {
        var current = URI(initialUrl).toURL()
        repeat(6) {
            checkCancelled(job)
            val connection = (current.openConnection() as HttpURLConnection).apply {
                connectTimeout = 20_000
                readTimeout = 30_000
                instanceFollowRedirects = false
                useCaches = false
                setRequestProperty("Accept-Encoding", "identity")
                if (rangeHeader != null) setRequestProperty("Range", rangeHeader)
            }
            job.connections.add(connection)
            try {
                val code = connection.responseCode
                if (code in setOf(301, 302, 303, 307, 308)) {
                    val location = connection.getHeaderField("Location")
                        ?: throw IllegalStateException("Redirect missing Location")
                    job.connections.remove(connection)
                    connection.disconnect()
                    current = URI(current.toString()).resolve(location).toURL()
                } else {
                    return connection
                }
            } catch (error: Throwable) {
                job.connections.remove(connection)
                connection.disconnect()
                throw error
            }
        }
        throw IllegalStateException("Too many redirects")
    }

    private fun streamBody(
        connection: HttpURLConnection,
        partFile: File,
        offset: Long,
        expected: Long,
        job: DownloadJob,
        onProgress: (Long, Long, Long) -> Unit,
    ): DownloadOutcome {
        var written = offset
        var lastReported = offset
        var lastReportMs = System.currentTimeMillis()
        onProgress(offset, expected, 0L)
        RandomAccessFile(partFile, "rw").use { output ->
            if (offset == 0L) {
                output.setLength(0L)
            } else if (output.length() != offset) {
                throw IllegalStateException("Partial file size changed unexpectedly")
            } else {
                output.seek(offset)
            }
            val buffer = ByteArray(64 * 1024)
            connection.inputStream.use { input ->
                while (true) {
                    checkCancelled(job)
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (read == 0) continue
                    output.write(buffer, 0, read)
                    written += read
                    val now = System.currentTimeMillis()
                    val finished = expected > 0 && written >= expected
                    if (finished || now - lastReportMs >= 150L) {
                        val delta = written - lastReported
                        lastReported = written
                        lastReportMs = now
                        onProgress(written, expected, delta)
                    }
                }
            }
            output.fd.sync()
        }
        checkCancelled(job)
        val remaining = written - lastReported
        if (remaining > 0L) onProgress(written, expected, remaining)
        return DownloadOutcome.Downloaded(written, expected)
    }

    private fun sha256(file: File, job: DownloadJob): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(1024 * 1024)
        file.inputStream().use { input ->
            while (true) {
                checkCancelled(job)
                val read = input.read(buffer)
                if (read < 0) break
                if (read > 0) digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun checkCancelled(job: DownloadJob) {
        if (job.cancelled.get() || Thread.currentThread().isInterrupted) {
            throw CancellationException("Offline model download cancelled")
        }
    }

    private data class ContentRange(val start: Long, val end: Long, val total: Long?)

    private fun parseContentRange(header: String?): ContentRange? {
        if (header == null || !header.lowercase().startsWith("bytes ")) return null
        val body = header.substring(6).trim()
        val parts = body.split("/", limit = 2)
        if (parts.size != 2) return null
        val span = parts[0].split("-", limit = 2)
        if (span.size != 2) return null
        val start = span[0].toLongOrNull() ?: return null
        val end = span[1].toLongOrNull() ?: return null
        if (start < 0 || end < start) return null
        val total = parts[1].toLongOrNull()
        return ContentRange(start, end, total)
    }

    private fun directoryBytes(folder: File): Long {
        if (!folder.exists()) return 0L
        return folder.walkTopDown().filter { it.isFile }.sumOf { it.length() }
    }

    companion object {
        @Volatile private var instance: OfflineSpeechModels? = null

        fun get(context: Context): OfflineSpeechModels {
            val existing = instance
            if (existing != null) return existing
            return synchronized(this) {
                instance ?: OfflineSpeechModels(File(context.applicationContext.filesDir, "OfflineSpeechModels"))
                    .also { instance = it }
            }
        }
    }
}
