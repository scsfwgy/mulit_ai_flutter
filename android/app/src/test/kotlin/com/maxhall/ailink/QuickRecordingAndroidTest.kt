package com.maxhall.ailink

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.MessageDigest

class QuickRecordingAndroidTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun validPartManifest(
        id: String,
        index: Int,
        createdAt: Long,
        startedAt: Long,
        durationMs: Int,
        checksum: String,
    ): ByteArray = JSONObject().apply {
        put("id", id)
        put("index", index)
        put("createdAt", createdAt)
        put("startedAt", startedAt)
        put("durationMs", durationMs)
        put("checksum", checksum)
    }.toString().toByteArray(Charsets.UTF_8)

    private fun validState(
        id: String,
        createdAt: Long,
        revision: Int,
        phase: String,
        partCount: Int,
        recordedMs: Int,
    ): ByteArray = JSONObject().apply {
        put("id", id)
        put("createdAt", createdAt)
        put("revision", revision)
        put("phase", phase)
        put("partCount", partCount)
        put("recordedMs", recordedMs)
    }.toString().toByteArray(Charsets.UTF_8)

    @Test
    fun sliceSpeakerTurnsClampsMergesAndOrdersSegments() {
        val clipRanges = listOf(
            OfflineSpeechRecognizer.ClipRange(samples = 0 until 400_000, offsetMs = 0L),
            OfflineSpeechRecognizer.ClipRange(samples = 400_000 until 800_000, offsetMs = 25_000L),
        )
        val turns = listOf(
            // Turn within clip 0 (0.5s to 2.0s) and adjacent same-speaker fragment 150ms later (should merge)
            (8_000 until 32_000) to listOf(1),
            (34_400 until 64_000) to listOf(1),
            // Short <4000-sample turn ignored
            (70_000 until 72_500) to listOf(2),
            // Turn crossing boundary between clip 0 and clip 1
            (384_000 until 432_000) to listOf(1, 2),
        )

        val segments = OfflineSpeechRecognizer.sliceSpeakerTurns(turns, clipRanges)
        assertEquals(3, segments.size)

        // Merged first segment in part 0
        assertEquals(0, segments[0].part)
        assertEquals(500, segments[0].startMs)
        assertEquals(4000, segments[0].endMs)
        assertEquals(500L, segments[0].globalStartMs)
        assertEquals(listOf(1), segments[0].speakers)

        // Part 0 slice of cross-boundary turn
        assertEquals(0, segments[1].part)
        assertEquals(24_000, segments[1].startMs)
        assertEquals(25_000, segments[1].endMs)
        assertEquals(24_000L, segments[1].globalStartMs)
        assertEquals(listOf(1, 2), segments[1].speakers)

        // Part 1 slice of cross-boundary turn
        assertEquals(1, segments[2].part)
        assertEquals(0, segments[2].startMs)
        assertEquals(2_000, segments[2].endMs)
        assertEquals(25_000L, segments[2].globalStartMs)
        assertEquals(listOf(1, 2), segments[2].speakers)
    }

    @Test
    fun quickRecordingStoragePersistsDedupsRejectsAndDeletesAudio() {
        val root = tempFolder.newFolder("quick_recordings")
        val storage = QuickRecordingStorage(root)
        val id = "7BD5B0EB-587A-4485-B4BD-87D971B0F915"
        val createdAt = 1_796_690_000_000L

        val audio0 = byteArrayOf(10, 20, 30, 40)
        val hash0 = sha256(audio0)
        val part0Manifest = validPartManifest(id, 0, createdAt, createdAt, 25_000, hash0)

        // Reject corrupt checksum
        assertFalse(storage.persistPart(byteArrayOf(99), part0Manifest))
        // Reject invalid id
        assertFalse(
            storage.persistPart(
                audio0,
                validPartManifest("not-a-uuid", 0, createdAt, createdAt, 25_000, hash0),
            ),
        )
        // Reject oversize
        assertFalse(
            storage.persistPart(
                ByteArray(4 * 1024 * 1024 + 1),
                part0Manifest,
            ),
        )

        // Persist valid part and verify dedup on identical replay
        assertTrue(storage.persistPart(audio0, part0Manifest))
        assertTrue(storage.persistPart(audio0, part0Manifest))
        // Reject conflicting checksum for same index
        val otherAudio = byteArrayOf(50, 60, 70)
        assertFalse(
            storage.persistPart(
                otherAudio,
                validPartManifest(id, 0, createdAt, createdAt, 25_000, sha256(otherAudio)),
            ),
        )

        // State revision monotonicity
        assertTrue(storage.persistState(validState(id, createdAt, 1, "recording", 1, 25_000)))
        assertFalse(storage.persistState(validState(id, createdAt, 1, "finished", 1, 25_000)))
        assertTrue(storage.persistState(validState(id, createdAt, 2, "finished", 1, 25_000)))

        val clips = storage.recordingClips(id)
        assertEquals(1, clips.size)
        assertEquals(0L, clips[0].offsetMs)
        assertEquals("part-0.m4a", clips[0].file.name)

        // Delete original audio while preserving metadata & transcript
        val dir = File(root, id)
        File(dir, "text-0.txt").writeText("Hello")
        storage.deleteAudio(id)
        assertFalse(File(dir, "part-0.m4a").exists())
        assertTrue(File(dir, "part-0.json").exists())
        assertTrue(File(dir, "text-0.txt").exists())

        // Tombstone prevents resurrected parts/states after delete()
        storage.delete(id)
        assertFalse(dir.exists())
        assertTrue(storage.persistPart(audio0, part0Manifest))
        assertTrue(storage.persistState(validState(id, createdAt, 3, "finished", 1, 25_000)))
        assertFalse(dir.exists())
    }

    @Test
    fun offlineSpeechModelsReportsNotInstalledPartialAndInstalledStatuses() {
        val root = tempFolder.newFolder("models")
        val models = OfflineSpeechModels(root)

        val initial = models.status(OfflineSpeechModels.Pack.SENSE_VOICE)
        assertFalse(initial.installed)
        assertEquals(0L, initial.bytes)
        assertEquals(0L, initial.partialBytes)

        // Staging file shows up in partialBytes
        val staging = models.stagingLocation(OfflineSpeechModels.Pack.SENSE_VOICE)
        staging.mkdirs()
        File(staging, "model.int8.onnx.partial").writeBytes(ByteArray(128))
        val downloading = models.status(OfflineSpeechModels.Pack.SENSE_VOICE)
        assertFalse(downloading.installed)
        assertEquals(128L, downloading.partialBytes)

        // Complete files with exact expected sizes report installed = true
        val installedDir = models.location(OfflineSpeechModels.Pack.SENSE_VOICE)
        installedDir.mkdirs()
        for (asset in OfflineSpeechModels.Pack.SENSE_VOICE.assets) {
            val file = File(installedDir, asset.name)
            file.parentFile?.mkdirs()
            file.randomAccessWriteSize(asset.bytes)
        }
        val ready = models.status(OfflineSpeechModels.Pack.SENSE_VOICE)
        assertTrue(ready.installed)
        assertEquals(
            OfflineSpeechModels.Pack.SENSE_VOICE.assets.sumOf { it.bytes },
            ready.bytes,
        )
    }

    @Test
    fun screenKeepAwakeCounterRefcountsCleanly() {
        var awake = false
        val transitions = mutableListOf<Boolean>()
        val counter = ScreenKeepAwakeCounter(
            isCurrentlyAwake = { awake },
            setAwake = { next ->
                awake = next
                transitions.add(next)
            },
        )

        counter.acquire()
        counter.acquire()
        assertEquals(listOf(true), transitions)

        counter.release()
        assertTrue(awake)
        assertEquals(listOf(true), transitions)

        counter.release()
        assertFalse(awake)
        assertEquals(listOf(true, false), transitions)

        // Extra release is a no-op
        counter.release()
        assertEquals(listOf(true, false), transitions)

        // Preserves pre-existing keep-awake flag set outside the downloader
        transitions.clear()
        awake = true
        counter.acquire()
        counter.release()
        assertTrue(awake)
        assertTrue(transitions.isEmpty())
    }

    private fun File.randomAccessWriteSize(size: Long) {
        java.io.RandomAccessFile(this, "rw").use { raf ->
            raf.setLength(size)
        }
    }
}
