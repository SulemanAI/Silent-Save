package com.silentsave.silentsave

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.util.Log
import com.silentsave.silentsave.callrecorder.CallRecorderService
import com.silentsave.silentsave.callrecorder.CallRecordingRepository
import com.silentsave.silentsave.callrecorder.RecorderState
import com.silentsave.silentsave.stealth.StealthTriggerDispatcher

/**
 * Unexported ContentProvider running exclusively in the `:bg` process.
 *
 * Exposes synchronous IPC `call()` endpoints so the main Flutter UI process
 * can query `:bg` state and trigger actions (Ghost Reply, Stealth Capture,
 * Call Recorder status/stop, SAF URI activation, Keyword Hit drain) without
 * loading Flutter/Dart inside `:bg`.
 */
class BackgroundBridgeProvider : ContentProvider() {

    companion object {
        private const val TAG = "BackgroundBridgeProv"
    }

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        val appContext = context?.applicationContext ?: return null

        return when (method) {
            BackgroundBridge.METHOD_IS_NLS_CONNECTED -> Bundle().apply {
                putBoolean("connected", NotificationListener.isConnected)
            }

            BackgroundBridge.METHOD_CAN_GHOST_REPLY -> {
                val app = extras?.getString("app") ?: ""
                val sender = extras?.getString("sender") ?: ""
                var availability = GhostReplyCache.getAvailability(app, sender)
                if (availability["available"] != true) {
                    NotificationListener.refreshGhostReplyCacheFromActive()
                    availability = GhostReplyCache.getAvailability(app, sender)
                }
                val capturedAt = (availability["capturedAtMs"] as? Number)?.toLong() ?: -1L
                Bundle().apply {
                    putBoolean("available", availability["available"] == true)
                    putLong("capturedAtMs", capturedAt)
                }
            }

            BackgroundBridge.METHOD_SEND_GHOST_REPLY -> {
                val app = extras?.getString("app") ?: ""
                val sender = extras?.getString("sender") ?: ""
                val message = extras?.getString("message") ?: ""
                val resp = GhostReplyCache.sendReply(appContext, app, sender, message)
                Bundle().apply {
                    putBoolean("success", resp["success"] == true)
                    putString("status", (resp["status"] as? String) ?: "error")
                    (resp["message"] as? String)?.let { putString("message", it) }
                }
            }

            BackgroundBridge.METHOD_GET_CAPTURE_STATUS -> Bundle().apply {
                putBoolean("isRecordingVideo", SilentCaptureService.isRecordingVideo)
                putBoolean("isRecordingAudio", SilentCaptureService.isRecordingAudio)
                putBoolean("isCapturingPhoto", SilentCaptureService.isCapturingPhoto)
            }

            BackgroundBridge.METHOD_TRIGGER_STEALTH_TEST -> {
                val mode = extras?.getString("mode") ?: StealthTriggerDispatcher.MODE_PHOTO
                val ok = StealthTriggerDispatcher.execute(appContext, mode)
                Bundle().apply {
                    putBoolean("ok", ok)
                }
            }

            BackgroundBridge.METHOD_SET_SAF_URI -> {
                val uriStr = extras?.getString("uri")
                val ok = if (!uriStr.isNullOrBlank()) {
                    try {
                        MediaWatcherService.saveSafUriAndStart(appContext, Uri.parse(uriStr))
                        true
                    } catch (e: Exception) {
                        Log.w(TAG, "setSafUri failed: ${e.message}")
                        false
                    }
                } else {
                    false
                }
                Bundle().apply { putBoolean("ok", ok) }
            }

            BackgroundBridge.METHOD_HAS_SAF_PERMISSION -> Bundle().apply {
                putBoolean("granted", MediaWatcherService.hasSafPermission(appContext))
            }

            BackgroundBridge.METHOD_DRAIN_KEYWORD_ALERT_HITS -> Bundle().apply {
                putString("hitsJson", NativeKeywordAlertStore.drainHitsJson(appContext))
            }

            BackgroundBridge.METHOD_GET_CALL_RECORDING_STATE -> {
                val active = CallRecorderService.isActivelyRecording
                Bundle().apply {
                    putBoolean("isRecording", active)
                    putString(
                        "state",
                        if (active) RecorderState.RECORDING.wireValue else RecorderState.IDLE.wireValue
                    )
                    CallRecorderService.activeMode?.wireValue?.let { putString("mode", it) }
                    CallRecorderService.activeAudioSource?.wireValue?.let { putString("audioSource", it) }
                    putLong("elapsedMs", CallRecorderService.currentElapsedMs())
                    CallRecorderService.activeFileName?.let { putString("fileName", it) }
                }
            }

            BackgroundBridge.METHOD_STOP_CALL_RECORDING -> {
                CallRecorderService.requestStop(appContext)
                Bundle().apply { putBoolean("ok", true) }
            }

            BackgroundBridge.METHOD_RECOVER_INTERRUPTED_RECORDINGS -> {
                val ok = try {
                    CallRecordingRepository.getInstance(appContext).recoverInterruptedRecordings()
                    true
                } catch (e: Exception) {
                    Log.w(TAG, "recoverInterruptedRecordings error: ${e.message}")
                    false
                }
                Bundle().apply { putBoolean("ok", ok) }
            }

            else -> super.call(method, arg, extras)
        }
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?
    ): Int = 0
}
