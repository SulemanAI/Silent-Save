package com.silentsave.silentsave

import android.content.Context
import androidx.work.Worker
import androidx.work.WorkerParameters
import android.content.Intent

class CleanupWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    
    override fun doWork(): Result {
        return try {
            // Clean up 24-hour trash files from captures
            SilentCaptureService.cleanupTrash(applicationContext)

            // Auto-empty Call Recordings Trash entries older than 24 hours
            try {
                com.silentsave.silentsave.callrecorder.CallRecordingRepository
                    .getInstance(applicationContext)
                    .purgeExpiredTrash()
            } catch (e: Exception) {
                android.util.Log.w("CleanupWorker", "Call trash cleanup error: ${e.message}")
            }
            
            // Rolling cleanup of unlinked media attachments older than 7 days,
            // then 15-day retention for ALL captured media (except user-saved messages)
            try {
                val db = NativeDatabaseHelper.getInstance(applicationContext)
                db.pruneOrphanedMedia()
                db.pruneExpiredMedia()
                db.pruneExpiredNotificationHistory()
            } catch (e: Exception) {
                android.util.Log.w("CleanupWorker", "Media prune error: ${e.message}")
            }
            
            // Trigger Flutter cleanup via broadcast (for SQLite messages)
            val intent = Intent("com.silentsave.CLEANUP_EVENT")
            applicationContext.sendBroadcast(intent)
            
            // Also store a flag in shared preferences that Flutter can check
            val prefs = applicationContext.getSharedPreferences("notification_data", Context.MODE_PRIVATE)
            val editor = prefs.edit()
            editor.putBoolean("cleanup_requested", true)
            editor.putLong("cleanup_timestamp", System.currentTimeMillis())
            editor.apply()
            
            Result.success()
        } catch (e: Exception) {
            e.printStackTrace()
            Result.retry()
        }
    }
}
