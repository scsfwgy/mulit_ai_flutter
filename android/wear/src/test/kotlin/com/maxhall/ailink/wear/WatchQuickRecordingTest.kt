package com.maxhall.ailink.wear

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class WatchQuickRecordingTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun wireModelsRoundTripAndValidate() {
        val id = "7BD5B0EB-587A-4485-B4BD-87D971B0F915"
        val checksum = "a".repeat(64)
        val part = WatchQuickRecordingPart(
            id = id,
            index = 2,
            createdAt = 1_796_690_000_000L,
            startedAt = 1_796_690_050_000L,
            durationMs = 25_000,
            checksum = checksum,
        )
        assertTrue(part.isValid)
        val parsedPart = WatchQuickRecordingPart.parse(part.toJsonBytes())
        assertEquals(part, parsedPart)

        val invalidPart = part.copy(checksum = "short")
        assertFalse(invalidPart.isValid)

        val state = WatchQuickRecordingState(
            id = id,
            createdAt = 1_796_690_000_000L,
            revision = 3,
            phase = WatchQuickRecordingState.Phase.PAUSED,
            partCount = 2,
            recordedMs = 50_000,
        )
        assertTrue(state.isValid)
        val parsedState = WatchQuickRecordingState.parse(state.toJsonBytes())
        assertEquals(state, parsedState)

        val receiptBytes = JSONObject().apply {
            put("id", id)
            put("index", 2)
            put("checksum", checksum)
        }.toString().toByteArray(Charsets.UTF_8)
        val receipt = WatchQuickRecordingReceipt.parse(receiptBytes)
        assertEquals(WatchQuickRecordingReceipt(id, 2, checksum), receipt)
    }

    @Test
    fun recoverSessionsMarksActiveRecordingInterruptedAndRestoresPartCount() {
        val root = tempFolder.newFolder("quick_recordings")
        val id = "7BD5B0EB-587A-4485-B4BD-87D971B0F915"
        val dir = WatchQuickRecordingWire.directory(root, id).apply { mkdirs() }
        val createdAt = 1_796_690_000_000L

        val initialState = WatchQuickRecordingState(
            id = id,
            createdAt = createdAt,
            revision = 1,
            phase = WatchQuickRecordingState.Phase.RECORDING,
            partCount = 0,
            recordedMs = 0,
        )
        WatchQuickRecordingWire.saveAtomically(File(dir, "state.json"), initialState.toJsonBytes())

        val audio0 = byteArrayOf(1, 2, 3, 4)
        WatchQuickRecordingWire.saveAtomically(File(dir, "part-0.m4a"), audio0)
        val part0 = WatchQuickRecordingPart(
            id = id,
            index = 0,
            createdAt = createdAt,
            startedAt = createdAt,
            durationMs = 15_000,
            checksum = WatchQuickRecordingWire.sha256(audio0),
        )
        WatchQuickRecordingWire.saveAtomically(File(dir, "part-0.json"), part0.toJsonBytes())

        val recorder = WatchQuickRecording(root = root, transport = null)
        try {
            val recovered = WatchQuickRecordingState.read(File(dir, "state.json"))
            assertNotNull(recovered)
            assertEquals(WatchQuickRecordingState.Phase.INTERRUPTED, recovered!!.phase)
            assertEquals(1, recovered.partCount)
            assertEquals(15_000, recovered.recordedMs)
            assertEquals(2, recovered.revision)
        } finally {
            recorder.shutdown()
        }
    }

    @Test
    fun shortNewRecordingsStayOnWatchAndAreDeletedOnFinish() {
        val root = tempFolder.newFolder("quick_recordings")
        val id = "7BD5B0EB-587A-4485-B4BD-87D971B0F915"
        val dir = WatchQuickRecordingWire.directory(root, id).apply { mkdirs() }
        val startedAt = 1_796_690_000_000L
        val paused = WatchQuickRecordingState(
            id, startedAt, 2, WatchQuickRecordingState.Phase.PAUSED, 1, 4_999,
            deferSyncUntilMinimumDuration = true,
        )
        WatchQuickRecordingWire.saveAtomically(File(dir, "state.json"), paused.toJsonBytes())
        val audio = byteArrayOf(1, 2, 3)
        val part = WatchQuickRecordingPart(id, 0, startedAt, startedAt, 4_999, WatchQuickRecordingWire.sha256(audio))
        WatchQuickRecordingWire.saveAtomically(File(dir, part.audioName), audio)
        WatchQuickRecordingWire.saveAtomically(File(dir, part.manifestName), part.toJsonBytes())

        val synced = CountDownLatch(1)
        var syncAttempts = 0
        val transport = object : WatchQuickRecording.SyncTransport {
            override fun sendStatus(state: WatchQuickRecordingState): Boolean {
                syncAttempts++
                return true
            }

            override fun sendPart(audio: File, part: WatchQuickRecordingPart): Boolean {
                syncAttempts++
                return true
            }
        }
        val recorder = WatchQuickRecording(root, transport) { synced.countDown() }
        try {
            assertFalse(paused.copy(recordedMs = 5_000).isBelowSyncMinimum)
            assertFalse(paused.copy(deferSyncUntilMinimumDuration = false).isBelowSyncMinimum)
            recorder.sync()
            assertTrue(synced.await(5, TimeUnit.SECONDS))
            assertEquals(0, syncAttempts)
            assertEquals(paused, recorder.state)
            assertTrue(dir.isDirectory)

            recorder.finish()
            assertFalse(recorder.isActive)
            assertFalse(dir.exists())
        } finally {
            recorder.shutdown()
        }
    }

    @Test
    fun applyReceiptRemovesMatchedPartOnly() {
        val root = tempFolder.newFolder("quick_recordings")
        val id = "7BD5B0EB-587A-4485-B4BD-87D971B0F915"
        val dir = WatchQuickRecordingWire.directory(root, id).apply { mkdirs() }
        val createdAt = 1_796_690_000_000L

        val audio0 = byteArrayOf(1, 2, 3, 4)
        val checksum0 = WatchQuickRecordingWire.sha256(audio0)
        WatchQuickRecordingWire.saveAtomically(File(dir, "part-0.m4a"), audio0)
        WatchQuickRecordingWire.saveAtomically(
            File(dir, "part-0.json"),
            WatchQuickRecordingPart(id, 0, createdAt, createdAt, 25_000, checksum0).toJsonBytes(),
        )
        WatchQuickRecordingWire.saveAtomically(
            File(dir, "state.json"),
            WatchQuickRecordingState(
                id = id,
                createdAt = createdAt,
                revision = 2,
                phase = WatchQuickRecordingState.Phase.FINISHED,
                partCount = 1,
                recordedMs = 25_000,
            ).toJsonBytes(),
        )

        val mismatchReceipt = JSONObject().apply {
            put("id", id)
            put("index", 0)
            put("checksum", "b".repeat(64))
        }.toString().toByteArray(Charsets.UTF_8)
        assertFalse(WatchQuickRecording.applyReceipt(root, mismatchReceipt))
        assertTrue(File(dir, "part-0.m4a").exists())

        val removedKeys = mutableListOf<String>()
        val validReceipt = JSONObject().apply {
            put("id", id)
            put("index", 0)
            put("checksum", checksum0)
        }.toString().toByteArray(Charsets.UTF_8)
        assertTrue(
            WatchQuickRecording.applyReceipt(root, validReceipt) { key ->
                removedKeys.add(key)
            },
        )
        assertFalse(File(dir, "part-0.m4a").exists())
        assertFalse(File(dir, "part-0.json").exists())
        assertEquals(listOf("$id:0"), removedKeys)
    }
}
