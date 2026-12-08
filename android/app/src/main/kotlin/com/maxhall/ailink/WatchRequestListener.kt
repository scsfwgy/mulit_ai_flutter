package com.maxhall.ailink

import android.content.Context
import android.net.Uri
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import androidx.work.workDataOf
import com.google.android.gms.wearable.DataEvent
import com.google.android.gms.wearable.DataEventBuffer
import com.google.android.gms.wearable.WearableListenerService

class WatchRequestListener : WearableListenerService() {
    override fun onDataChanged(events: DataEventBuffer) {
        for (event in events) {
            if (event.type != DataEvent.TYPE_CHANGED) continue
            val uri = event.dataItem.uri
            val path = uri.path.orEmpty()
            when {
                path.startsWith("/between-models/quick-recording/part/") -> {
                    scheduleQuickRecording(applicationContext, uri, "part", ExistingWorkPolicy.KEEP)
                    continue
                }
                path.startsWith("/between-models/quick-recording/status/") -> {
                    scheduleQuickRecording(applicationContext, uri, "status", ExistingWorkPolicy.REPLACE)
                    continue
                }
            }
            val id = uri.lastPathSegment ?: continue
            val kind = when {
                path.startsWith("/between-models/request/") -> "audio"
                path.startsWith("/between-models/confirm/") -> "confirm"
                path.startsWith("/between-models/config-request/") -> "config"
                path.startsWith("/between-models/turn/") -> "turn"
                path.startsWith("/between-models/remote-asr/") -> "remote-asr"
                path.startsWith("/between-models/remote-chat/") -> "remote-chat"
                path.startsWith("/between-models/remote-tts/") -> "remote-tts"
                else -> continue
            }
            if (!id.matches(Regex("[a-f0-9-]{36}"))) continue
            schedule(applicationContext, uri, kind)
        }
    }

    companion object {
        private fun schedule(context: Context, uri: Uri, kind: String) {
            val id = uri.lastPathSegment ?: return
            val request = OneTimeWorkRequestBuilder<WatchRequestWorker>()
                .setInputData(workDataOf("uri" to uri.toString(), "id" to id, "kind" to kind))
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(
                "watch-$kind-$id", ExistingWorkPolicy.KEEP, request,
            )
        }

        private fun scheduleQuickRecording(
            context: Context,
            uri: Uri,
            kind: String,
            policy: ExistingWorkPolicy,
        ) {
            val request = OneTimeWorkRequestBuilder<QuickRecordingSyncWorker>()
                .setInputData(workDataOf("uri" to uri.toString(), "kind" to kind))
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(
                "watch-quick-$kind-${uri.path}", policy, request,
            )
        }
    }
}
