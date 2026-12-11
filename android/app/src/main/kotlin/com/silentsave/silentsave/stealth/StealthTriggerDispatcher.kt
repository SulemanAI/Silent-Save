package com.silentsave.silentsave.stealth

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.widget.Toast
import androidx.core.content.ContextCompat
import com.silentsave.silentsave.SilentCaptureService

/**
 * Coordinates Quick Settings Tile, pinned/dynamic shortcuts, and volume-button
 * capture triggers against [SilentCaptureService].
 */
object StealthTriggerDispatcher {
    private const val TAG = "StealthDispatcher"

    const val MODE_PHOTO = "photo"
    const val MODE_VIDEO = "video"
    const val MODE_AUDIO = "audio"
    const val MODE_STOP = "stop"
    const val MODE_TILE_DEFAULT = "tile_default"

    private val mainHandler = Handler(Looper.getMainLooper())

    fun execute(context: Context, requestedMode: String): Boolean {
        val appContext = context.applicationContext
        val resolvedMode = if (requestedMode == MODE_TILE_DEFAULT) {
            StealthTriggerPrefs.getTileMode(appContext)
        } else {
            requestedMode.lowercase()
        }

        if (resolvedMode == MODE_STOP ||
            (requestedMode == MODE_TILE_DEFAULT &&
                (SilentCaptureService.isRecordingVideo || SilentCaptureService.isRecordingAudio))
        ) {
            var stopped = false
            if (SilentCaptureService.isRecordingVideo) {
                SilentCaptureService.stopVideo(appContext)
                stopped = true
            }
            if (SilentCaptureService.isRecordingAudio) {
                SilentCaptureService.stopAudio(appContext)
                stopped = true
            }
            if (stopped) {
                StealthHaptics.pulseStop(appContext)
                StealthCaptureTileService.requestRefresh(appContext)
            }
            return stopped
        }

        if (resolvedMode == MODE_VIDEO && SilentCaptureService.isRecordingVideo) {
            SilentCaptureService.stopVideo(appContext)
            StealthHaptics.pulseStop(appContext)
            StealthCaptureTileService.requestRefresh(appContext)
            return true
        }

        if (resolvedMode == MODE_AUDIO && SilentCaptureService.isRecordingAudio) {
            SilentCaptureService.stopAudio(appContext)
            StealthHaptics.pulseStop(appContext)
            StealthCaptureTileService.requestRefresh(appContext)
            return true
        }

        if (!hasRequiredPermissions(appContext, resolvedMode)) {
            Log.w(TAG, "Missing runtime permissions for mode=$resolvedMode")
            showToast(appContext, "SilentSave: Grant Camera/Mic permission in app first")
            return false
        }

        val useFront = StealthTriggerPrefs.useFrontCamera(appContext)
        when (resolvedMode) {
            MODE_PHOTO -> {
                if (SilentCaptureService.isCapturingPhoto || SilentCaptureService.isRecordingVideo) {
                    Log.w(TAG, "Camera busy; ignoring photo trigger")
                    return false
                }
                SilentCaptureService.capturePhoto(appContext, useFront)
            }
            MODE_VIDEO -> {
                if (SilentCaptureService.isCapturingPhoto) {
                    Log.w(TAG, "Photo capture active; ignoring video trigger")
                    return false
                }
                val duration = StealthTriggerPrefs.getVideoDurationSec(appContext)
                val quality = StealthTriggerPrefs.getVideoQuality(appContext)
                SilentCaptureService.startVideo(appContext, useFront, duration, quality)
            }
            MODE_AUDIO -> {
                val duration = StealthTriggerPrefs.getAudioDurationSec(appContext)
                SilentCaptureService.startAudio(appContext, duration)
            }
            else -> {
                Log.w(TAG, "Unknown stealth mode: $resolvedMode")
                return false
            }
        }

        StealthHaptics.pulseStart(appContext)
        StealthCaptureTileService.requestRefresh(appContext)
        return true
    }

    private fun hasRequiredPermissions(context: Context, mode: String): Boolean {
        val hasCamera = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED
        val hasMic = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        return when (mode) {
            MODE_PHOTO -> hasCamera
            MODE_VIDEO -> hasCamera && hasMic
            MODE_AUDIO -> hasMic
            else -> false
        }
    }

    private fun showToast(context: Context, message: String) {
        mainHandler.post {
            try {
                Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
            } catch (_: Exception) {}
        }
    }
}
