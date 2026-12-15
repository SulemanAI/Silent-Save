package com.silentsave.silentsave

import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.util.Log
import com.silentsave.silentsave.callrecorder.CallRecorderService

/**
 * Typed, exception-safe client helpers used by the main (Flutter UI) process
 * to invoke RPC methods in the `:bg` process via [BackgroundBridgeProvider],
 * plus shared cross-process broadcast action/extra constants.
 */
object BackgroundBridge {
    private const val TAG = "BackgroundBridge"

    const val ACTION_DB_UPDATED = "com.silentsave.ACTION_DB_UPDATED"
    const val ACTION_CALL_RECORDER_EVENT = "com.silentsave.ACTION_CALL_RECORDER_EVENT"
    const val EXTRA_SENDER_PID = "extra_sender_pid"
    const val EXTRA_PAYLOAD_JSON = "extra_payload_json"

    const val METHOD_IS_NLS_CONNECTED = "isNlsConnected"
    const val METHOD_CAN_GHOST_REPLY = "canGhostReply"
    const val METHOD_SEND_GHOST_REPLY = "sendGhostReply"
    const val METHOD_GET_CAPTURE_STATUS = "getCaptureStatus"
    const val METHOD_TRIGGER_STEALTH_TEST = "triggerStealthTest"
    const val METHOD_SET_SAF_URI = "setSafUri"
    const val METHOD_HAS_SAF_PERMISSION = "hasSafPermission"
    const val METHOD_DRAIN_KEYWORD_ALERT_HITS = "drainKeywordAlertHits"
    const val METHOD_GET_CALL_RECORDING_STATE = "getCallRecordingState"
    const val METHOD_STOP_CALL_RECORDING = "stopCallRecording"
    const val METHOD_RECOVER_INTERRUPTED_RECORDINGS = "recoverInterruptedRecordings"

    fun authority(context: Context): String = "${context.packageName}.bg_bridge"

    fun providerUri(context: Context): Uri = Uri.parse("content://${authority(context)}")

    private fun callProvider(
        context: Context,
        method: String,
        arg: String? = null,
        extras: Bundle? = null
    ): Bundle? {
        return try {
            context.applicationContext.contentResolver.call(
                providerUri(context),
                method,
                arg,
                extras
            )
        } catch (e: Exception) {
            Log.w(TAG, "Bridge call '$method' failed: ${e.message}")
            null
        }
    }

    fun isNlsConnected(context: Context): Boolean {
        val result = callProvider(context, METHOD_IS_NLS_CONNECTED)
        return result?.getBoolean("connected", false) ?: NotificationListener.isConnected
    }

    fun canGhostReply(context: Context, app: String, sender: String): Map<String, Any?> {
        val extras = Bundle().apply {
            putString("app", app)
            putString("sender", sender)
        }
        val result = callProvider(context, METHOD_CAN_GHOST_REPLY, extras = extras)
            ?: return mapOf("available" to false, "capturedAtMs" to null)
        val capturedAtMs = result.getLong("capturedAtMs", -1L)
        return mapOf(
            "available" to result.getBoolean("available", false),
            "capturedAtMs" to if (capturedAtMs >= 0L) capturedAtMs else null
        )
    }

    fun sendGhostReply(
        context: Context,
        app: String,
        sender: String,
        message: String
    ): Map<String, Any?> {
        val extras = Bundle().apply {
            putString("app", app)
            putString("sender", sender)
            putString("message", message)
        }
        val result = callProvider(context, METHOD_SEND_GHOST_REPLY, extras = extras)
            ?: return mapOf(
                "success" to false,
                "status" to "error",
                "message" to "Background service bridge unavailable"
            )
        val map = mutableMapOf<String, Any?>(
            "success" to result.getBoolean("success", false),
            "status" to (result.getString("status") ?: "error")
        )
        val errMsg = result.getString("message")
        if (errMsg != null) {
            map["message"] = errMsg
        }
        return map
    }

    fun getCaptureStatus(context: Context): Map<String, Boolean> {
        val result = callProvider(context, METHOD_GET_CAPTURE_STATUS)
        return mapOf(
            "isRecordingVideo" to (result?.getBoolean("isRecordingVideo", false) ?: false),
            "isRecordingAudio" to (result?.getBoolean("isRecordingAudio", false) ?: false),
            "isCapturingPhoto" to (result?.getBoolean("isCapturingPhoto", false) ?: false)
        )
    }

    fun triggerStealthTest(context: Context, mode: String): Boolean {
        val extras = Bundle().apply { putString("mode", mode) }
        val result = callProvider(context, METHOD_TRIGGER_STEALTH_TEST, extras = extras)
        return result?.getBoolean("ok", false) ?: false
    }

    fun setSafUri(context: Context, uriString: String): Boolean {
        val extras = Bundle().apply { putString("uri", uriString) }
        val result = callProvider(context, METHOD_SET_SAF_URI, extras = extras)
        return result?.getBoolean("ok", false) ?: false
    }

    fun hasSafPermission(context: Context): Boolean {
        val result = callProvider(context, METHOD_HAS_SAF_PERMISSION)
        return result?.getBoolean("granted", false)
            ?: MediaWatcherService.hasSafPermission(context)
    }

    fun drainKeywordAlertHits(context: Context): String {
        val result = callProvider(context, METHOD_DRAIN_KEYWORD_ALERT_HITS)
        return result?.getString("hitsJson") ?: "[]"
    }

    fun getCallRecordingState(context: Context): Map<String, Any?> {
        val result = callProvider(context, METHOD_GET_CALL_RECORDING_STATE)
        if (result == null) {
            val active = CallRecorderService.isActivelyRecording
            return mapOf(
                "isRecording" to active,
                "state" to if (active) "recording" else "idle",
                "mode" to CallRecorderService.activeMode?.wireValue,
                "audioSource" to CallRecorderService.activeAudioSource?.wireValue,
                "elapsedMs" to CallRecorderService.currentElapsedMs(),
                "fileName" to CallRecorderService.activeFileName
            )
        }
        return mapOf(
            "isRecording" to result.getBoolean("isRecording", false),
            "state" to (result.getString("state") ?: "idle"),
            "mode" to result.getString("mode"),
            "audioSource" to result.getString("audioSource"),
            "elapsedMs" to result.getLong("elapsedMs", 0L),
            "fileName" to result.getString("fileName")
        )
    }

    fun stopCallRecording(context: Context): Boolean {
        val result = callProvider(context, METHOD_STOP_CALL_RECORDING)
        return result?.getBoolean("ok", false) ?: false
    }

    fun recoverInterruptedRecordings(context: Context): Boolean {
        val result = callProvider(context, METHOD_RECOVER_INTERRUPTED_RECORDINGS)
        return result?.getBoolean("ok", false) ?: false
    }
}
