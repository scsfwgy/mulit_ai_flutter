package com.maxhall.ailink.wear

import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.UUID

object WatchQuickRecordingWire {
    const val PART_PREFIX = "/between-models/quick-recording/part"
    const val STATUS_PREFIX = "/between-models/quick-recording/status"
    const val RECEIPT_PATH = "/between-models/quick-recording/receipt"
    const val MAX_PART_BYTES = 4 * 1024 * 1024
    private val uuidRegex = Regex("^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")

    fun root(filesDir: File): File = File(filesDir, "quick_recordings")

    fun directory(root: File, id: String): File = File(root, id)

    fun newId(): String = UUID.randomUUID().toString().uppercase()

    fun validId(id: String?): Boolean = id != null && uuidRegex.matches(id)

    fun saveAtomically(file: File, bytes: ByteArray) {
        val parent = file.parentFile
        if (parent != null && !parent.exists()) parent.mkdirs()
        val temp = File(parent, "${file.name}.partial")
        temp.writeBytes(bytes)
        if (file.exists()) file.delete()
        check(temp.renameTo(file)) { "Failed to rename ${temp.name} to ${file.name}" }
    }

    fun sha256(file: File): String = sha256(file.readBytes())

    fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}

data class WatchQuickRecordingPart(
    val id: String,
    val index: Int,
    val createdAt: Long,
    val startedAt: Long,
    val durationMs: Int,
    val checksum: String,
) {
    val key: String get() = "$id:$index"
    val audioName: String get() = "part-$index.m4a"
    val manifestName: String get() = "part-$index.json"
    val isValid: Boolean
        get() = WatchQuickRecordingWire.validId(id) &&
            index in 0 until 1_000_000 &&
            createdAt > 0L &&
            startedAt > 0L &&
            durationMs in 1..40_000 &&
            checksum.length == 64 &&
            checksum.all { it in '0'..'9' || it in 'a'..'f' }

    fun toJsonBytes(): ByteArray = JSONObject().apply {
        put("id", id)
        put("index", index)
        put("createdAt", createdAt)
        put("startedAt", startedAt)
        put("durationMs", durationMs)
        put("checksum", checksum)
    }.toString().toByteArray(Charsets.UTF_8)

    companion object {
        fun read(file: File): WatchQuickRecordingPart? {
            if (!file.isFile) return null
            return parse(file.readBytes())
        }

        fun parse(bytes: ByteArray): WatchQuickRecordingPart? = runCatching {
            val obj = JSONObject(String(bytes, Charsets.UTF_8))
            WatchQuickRecordingPart(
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

data class WatchQuickRecordingState(
    val id: String,
    val createdAt: Long,
    val revision: Int,
    val phase: Phase,
    val partCount: Int,
    val recordedMs: Int,
    // Older sessions may already have published their status to the phone.
    val deferSyncUntilMinimumDuration: Boolean = false,
) {
    enum class Phase(val wire: String) {
        RECORDING("recording"),
        PAUSED("paused"),
        INTERRUPTED("interrupted"),
        FINISHED("finished");

        companion object {
            fun fromWire(value: String?): Phase? = entries.firstOrNull { it.wire == value }
        }
    }

    val isValid: Boolean
        get() = WatchQuickRecordingWire.validId(id) &&
            createdAt > 0L &&
            revision >= 0 &&
            partCount in 0..1_000_000 &&
            recordedMs >= 0

    val isBelowSyncMinimum: Boolean
        get() = deferSyncUntilMinimumDuration && recordedMs < 5_000

    fun toJsonBytes(): ByteArray = JSONObject().apply {
        put("id", id)
        put("createdAt", createdAt)
        put("revision", revision)
        put("phase", phase.wire)
        put("partCount", partCount)
        put("recordedMs", recordedMs)
        if (deferSyncUntilMinimumDuration) put("deferSyncUntilMinimumDuration", true)
    }.toString().toByteArray(Charsets.UTF_8)

    companion object {
        fun read(file: File): WatchQuickRecordingState? {
            if (!file.isFile) return null
            return runCatching { parse(file.readBytes()) }.getOrNull()
        }

        fun parse(bytes: ByteArray): WatchQuickRecordingState? = runCatching {
            val obj = JSONObject(String(bytes, Charsets.UTF_8))
            val phase = Phase.fromWire(obj.getString("phase")) ?: return null
            WatchQuickRecordingState(
                id = obj.getString("id"),
                createdAt = obj.getLong("createdAt"),
                revision = obj.getInt("revision"),
                phase = phase,
                partCount = obj.getInt("partCount"),
                recordedMs = obj.getInt("recordedMs"),
                deferSyncUntilMinimumDuration = obj.optBoolean("deferSyncUntilMinimumDuration"),
            )
        }.getOrNull()
    }
}

data class WatchQuickRecordingReceipt(
    val id: String,
    val index: Int,
    val checksum: String,
) {
    companion object {
        fun parse(bytes: ByteArray): WatchQuickRecordingReceipt? = runCatching {
            val obj = JSONObject(String(bytes, Charsets.UTF_8))
            WatchQuickRecordingReceipt(
                id = obj.getString("id"),
                index = obj.getInt("index"),
                checksum = obj.getString("checksum"),
            )
        }.getOrNull()
    }
}
