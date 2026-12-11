package com.silentsave.silentsave.stealth

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log
import com.silentsave.silentsave.SilentCaptureService

/**
 * Android Quick Settings Tile that triggers the user's configured capture mode
 * or stops an active recording with 1 tap.
 */
class StealthCaptureTileService : TileService() {

    companion object {
        private const val TAG = "StealthQSTile"

        fun requestRefresh(context: Context) {
            try {
                requestListeningState(
                    context.applicationContext,
                    ComponentName(context.applicationContext, StealthCaptureTileService::class.java)
                )
            } catch (e: Exception) {
                Log.w(TAG, "requestListeningState failed: ${e.message}")
            }
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        updateTileState()
    }

    override fun onClick() {
        super.onClick()
        if (SilentCaptureService.isRecordingVideo || SilentCaptureService.isRecordingAudio) {
            StealthTriggerDispatcher.execute(this, StealthTriggerDispatcher.MODE_STOP)
            updateTileState()
            return
        }

        val triggerIntent = StealthTriggerActivity.createIntent(
            this,
            StealthTriggerDispatcher.MODE_TILE_DEFAULT
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pi = PendingIntent.getActivity(
                this,
                4041,
                triggerIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pi)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(triggerIntent)
        }
    }

    private fun updateTileState() {
        val tile = qsTile ?: return
        when {
            SilentCaptureService.isRecordingVideo -> {
                tile.state = Tile.STATE_ACTIVE
                setSubtitleCompat(tile, "Rec Video • Tap stop")
            }
            SilentCaptureService.isRecordingAudio -> {
                tile.state = Tile.STATE_ACTIVE
                setSubtitleCompat(tile, "Rec Audio • Tap stop")
            }
            SilentCaptureService.isCapturingPhoto -> {
                tile.state = Tile.STATE_ACTIVE
                setSubtitleCompat(tile, "Capturing photo...")
            }
            else -> {
                tile.state = Tile.STATE_INACTIVE
                val modeLabel = when (StealthTriggerPrefs.getTileMode(this)) {
                    StealthTriggerDispatcher.MODE_VIDEO -> "Video"
                    StealthTriggerDispatcher.MODE_AUDIO -> "Audio"
                    else -> "Photo"
                }
                setSubtitleCompat(tile, modeLabel)
            }
        }
        tile.updateTile()
    }

    private fun setSubtitleCompat(tile: Tile, subtitle: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle = subtitle
        }
    }
}
