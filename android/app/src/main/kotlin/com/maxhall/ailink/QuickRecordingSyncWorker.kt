package com.maxhall.ailink

import android.content.Context
import android.net.Uri
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.google.android.gms.tasks.Tasks
import com.google.android.gms.wearable.DataMapItem
import com.google.android.gms.wearable.PutDataMapRequest
import com.google.android.gms.wearable.Wearable
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream

class QuickRecordingSyncWorker(
    context: Context,
    params: WorkerParameters,
) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val uri = inputData.getString("uri")?.let(Uri::parse) ?: return Result.failure()
        val kind = inputData.getString("kind") ?: return Result.failure()
        return withContext(Dispatchers.IO) {
            val client = Wearable.getDataClient(applicationContext)
            val storage = QuickRecordingInbox.storage(applicationContext)
            try {
                val item = Tasks.await(client.getDataItem(uri)) ?: return@withContext Result.success()
                val data = DataMapItem.fromDataItem(item).dataMap
                when (kind) {
                    "part" -> {
                        val manifestBytes = data.getByteArray("recording") ?: return@withContext Result.failure()
                        val asset = data.getAsset("audio") ?: return@withContext Result.failure()
                        val stream = Tasks.await(client.getFdForAsset(asset)).inputStream
                            ?: return@withContext Result.retry()
                        val audioBytes = stream.use { readLimited(it, QuickRecordingStorage.MAX_PART_BYTES) }
                        if (storage.persistPart(audioBytes, manifestBytes)) {
                            val manifest = QuickRecordingStorage.PartManifest.parse(manifestBytes)
                            if (manifest != null && manifest.isValid) {
                                sendReceipt(uri.host, manifest)
                            }
                            QuickRecordingInbox.notifyChanged()
                        }
                        Tasks.await(client.deleteDataItems(uri))
                    }

                    "status" -> {
                        val stateBytes = data.getByteArray("recording") ?: return@withContext Result.failure()
                        if (storage.persistState(stateBytes)) {
                            QuickRecordingInbox.notifyChanged()
                        }
                        Tasks.await(client.deleteDataItems(uri))
                    }

                    else -> return@withContext Result.failure()
                }
                Result.success()
            } catch (_: Exception) {
                Result.retry()
            }
        }
    }

    private fun sendReceipt(nodeId: String?, manifest: QuickRecordingStorage.PartManifest) {
        val payload = JSONObject().apply {
            put("id", manifest.id)
            put("index", manifest.index)
            put("checksum", manifest.checksum)
        }.toString().toByteArray(Charsets.UTF_8)
        if (!nodeId.isNullOrBlank()) {
            runCatching {
                Tasks.await(
                    Wearable.getMessageClient(applicationContext)
                        .sendMessage(nodeId, "/between-models/quick-recording/receipt", payload),
                )
            }
        }
        runCatching {
            val receipt = PutDataMapRequest.create(
                "/between-models/quick-recording/receipt/${manifest.id}/${manifest.index}",
            )
            receipt.dataMap.putByteArray("receipt", payload)
            receipt.dataMap.putLong("updated", System.currentTimeMillis())
            Tasks.await(
                Wearable.getDataClient(applicationContext)
                    .putDataItem(receipt.asPutDataRequest().setUrgent()),
            )
        }
    }

    private fun readLimited(input: InputStream, maxBytes: Int): ByteArray {
        val output = ByteArrayOutputStream()
        val chunk = ByteArray(8192)
        while (true) {
            val count = input.read(chunk)
            if (count < 0) break
            if (output.size() + count > maxBytes) error("Quick recording part too large")
            output.write(chunk, 0, count)
        }
        return output.toByteArray()
    }
}
