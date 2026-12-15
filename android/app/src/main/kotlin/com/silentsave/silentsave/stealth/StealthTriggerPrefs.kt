package com.silentsave.silentsave.stealth

import android.content.Context
import com.silentsave.silentsave.CrossProcessFlutterPrefs

/**
 * Reads stealth-trigger and capture preferences from Flutter's SharedPreferences file
 * safely across the `:bg` and main processes via [CrossProcessFlutterPrefs].
 */
object StealthTriggerPrefs {
    const val KEY_TILE_MODE = "flutter.stealth_tile_mode"
    const val KEY_VOLUME_ENABLED = "flutter.stealth_volume_enabled"
    const val KEY_VOLUME_ACTION = "flutter.stealth_volume_action"
    const val KEY_VOLUME_PATTERN = "flutter.stealth_volume_pattern"
    const val KEY_HAPTIC_ENABLED = "flutter.stealth_haptic_enabled"

    private const val KEY_USE_FRONT_CAMERA = "flutter.capture_use_front_camera"
    private const val KEY_VIDEO_DURATION = "flutter.capture_video_duration"
    private const val KEY_AUDIO_DURATION = "flutter.capture_audio_duration"
    private const val KEY_VIDEO_QUALITY = "flutter.capture_video_quality"

    const val DEFAULT_MODE = "photo"
    const val DEFAULT_VOLUME_PATTERN = "triple_vol_down"

    fun getTileMode(context: Context): String {
        val raw = CrossProcessFlutterPrefs.getString(context, KEY_TILE_MODE, DEFAULT_MODE) ?: DEFAULT_MODE
        return normalizeMode(raw)
    }

    fun isVolumeTriggerEnabled(context: Context): Boolean =
        CrossProcessFlutterPrefs.getBoolean(context, KEY_VOLUME_ENABLED, false)

    fun getVolumeAction(context: Context): String {
        val raw = CrossProcessFlutterPrefs.getString(context, KEY_VOLUME_ACTION, DEFAULT_MODE) ?: DEFAULT_MODE
        return normalizeMode(raw)
    }

    fun getVolumePattern(context: Context): String {
        val raw = CrossProcessFlutterPrefs.getString(context, KEY_VOLUME_PATTERN, DEFAULT_VOLUME_PATTERN)
            ?: DEFAULT_VOLUME_PATTERN
        return when (raw) {
            "triple_vol_down", "triple_vol_up", "up_down_up" -> raw
            else -> DEFAULT_VOLUME_PATTERN
        }
    }

    fun isHapticEnabled(context: Context): Boolean =
        CrossProcessFlutterPrefs.getBoolean(context, KEY_HAPTIC_ENABLED, true)

    fun useFrontCamera(context: Context): Boolean =
        CrossProcessFlutterPrefs.getBoolean(context, KEY_USE_FRONT_CAMERA, false)

    fun getVideoDurationSec(context: Context): Int =
        CrossProcessFlutterPrefs.getInt(context, KEY_VIDEO_DURATION, 0)

    fun getAudioDurationSec(context: Context): Int =
        CrossProcessFlutterPrefs.getInt(context, KEY_AUDIO_DURATION, 0)

    fun getVideoQuality(context: Context): String =
        CrossProcessFlutterPrefs.getString(context, KEY_VIDEO_QUALITY, "720p") ?: "720p"

    private fun normalizeMode(raw: String): String = when (raw.lowercase()) {
        "photo", "video", "audio" -> raw.lowercase()
        else -> DEFAULT_MODE
    }
}
