package com.silentsave.silentsave.stealth

import android.content.Context
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Provides subtle haptic confirmation when stealth captures start or finish.
 */
object StealthHaptics {

    fun pulseStart(context: Context) {
        if (!StealthTriggerPrefs.isHapticEnabled(context)) return
        vibrate(context, VibrationEffect.createOneShot(45L, VibrationEffect.DEFAULT_AMPLITUDE))
    }

    fun pulseStop(context: Context) {
        if (!StealthTriggerPrefs.isHapticEnabled(context)) return
        vibrate(
            context,
            VibrationEffect.createWaveform(longArrayOf(0L, 40L, 70L, 40L), -1)
        )
    }

    private fun vibrate(context: Context, effect: VibrationEffect) {
        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val manager = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
                manager?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            }
            if (vibrator?.hasVibrator() == true) {
                vibrator.vibrate(effect)
            }
        } catch (_: Exception) {
            // Haptics are best-effort only
        }
    }
}
