package com.silentsave.silentsave.stealth

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle

/**
 * Translucent zero-flash trampoline Activity used to start [SilentCaptureService]
 * from a foregrounded Activity state on Android 14+ so camera/microphone
 * foreground service permissions are satisfied without opening the Flutter UI.
 */
class StealthTriggerActivity : Activity() {

    companion object {
        const val EXTRA_TRIGGER_MODE = "trigger_mode"
        const val ACTION_PHOTO = "com.silentsave.STEALTH_PHOTO"
        const val ACTION_VIDEO = "com.silentsave.STEALTH_VIDEO"
        const val ACTION_AUDIO = "com.silentsave.STEALTH_AUDIO"
        const val ACTION_TILE = "com.silentsave.STEALTH_TILE"

        fun createIntent(context: Context, mode: String): Intent {
            return Intent(context, StealthTriggerActivity::class.java).apply {
                action = when (mode) {
                    StealthTriggerDispatcher.MODE_PHOTO -> ACTION_PHOTO
                    StealthTriggerDispatcher.MODE_VIDEO -> ACTION_VIDEO
                    StealthTriggerDispatcher.MODE_AUDIO -> ACTION_AUDIO
                    else -> ACTION_TILE
                }
                putExtra(EXTRA_TRIGGER_MODE, mode)
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_NO_ANIMATION or
                        Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
                )
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        disableTransitions()
        super.onCreate(savedInstanceState)

        val mode = intent?.getStringExtra(EXTRA_TRIGGER_MODE) ?: when (intent?.action) {
            ACTION_PHOTO -> StealthTriggerDispatcher.MODE_PHOTO
            ACTION_VIDEO -> StealthTriggerDispatcher.MODE_VIDEO
            ACTION_AUDIO -> StealthTriggerDispatcher.MODE_AUDIO
            else -> StealthTriggerDispatcher.MODE_TILE_DEFAULT
        }

        StealthTriggerDispatcher.execute(this, mode)
        finish()
        disableTransitions()
    }

    private fun disableTransitions() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }
}
