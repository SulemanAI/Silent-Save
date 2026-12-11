package com.silentsave.silentsave.stealth

import android.os.SystemClock
import android.view.KeyEvent

/**
 * Pure time-windowed detector for hardware volume-button trigger patterns.
 */
class VolumeButtonTriggerDetector(
    private val clockMs: () -> Long = { SystemClock.elapsedRealtime() },
    private val cooldownMs: Long = 1500L
) {
    private data class KeyPress(val keyCode: Int, val timeMs: Long)

    private val presses = ArrayList<KeyPress>(4)
    private var lastTriggerMs = Long.MIN_VALUE

    @Synchronized
    fun onKeyDown(keyCode: Int, pattern: String): Boolean {
        if (keyCode != KeyEvent.KEYCODE_VOLUME_UP && keyCode != KeyEvent.KEYCODE_VOLUME_DOWN) {
            presses.clear()
            return false
        }

        val now = clockMs()
        if (lastTriggerMs != Long.MIN_VALUE && now - lastTriggerMs < cooldownMs) {
            return false
        }

        val expected = expectedSequence(pattern)
        val windowMs = if (pattern == "up_down_up") 1500L else 1200L

        presses.removeAll { now - it.timeMs > windowMs }
        presses.add(KeyPress(keyCode, now))

        while (presses.size > expected.size) {
            presses.removeAt(0)
        }

        if (presses.size == expected.size &&
            presses.indices.all { idx -> presses[idx].keyCode == expected[idx] }
        ) {
            presses.clear()
            lastTriggerMs = now
            return true
        }

        return false
    }

    @Synchronized
    fun reset() {
        presses.clear()
    }

    private fun expectedSequence(pattern: String): IntArray = when (pattern) {
        "triple_vol_up" -> intArrayOf(
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_UP
        )
        "up_down_up" -> intArrayOf(
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_VOLUME_UP
        )
        else -> intArrayOf(
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_VOLUME_DOWN
        )
    }
}
