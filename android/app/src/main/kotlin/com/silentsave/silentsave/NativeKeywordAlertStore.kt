package com.silentsave.silentsave

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile

/**
 * File-locked cross-process store for native keyword alert hits captured in `:bg`.
 *
 * Avoids writing `flutter.keyword_alert_hits_v1` directly into `FlutterSharedPreferences`
 * from `:bg`, which would risk overwriting user preferences edited in the main process.
 * Flutter drains these queued hits into its own SharedPreferences whenever viewing alerts.
 */
object NativeKeywordAlertStore {
    private const val TAG = "NativeKeywordAlertStore"
    private const val FILE_NAME = "native_keyword_alert_hits.json"
    private const val MAX_HITS = 100

    private fun storeFile(context: Context): File =
        File(context.applicationContext.filesDir, FILE_NAME)

    private fun lockFile(file: File): File =
        File(file.absolutePath + ".lock")

    fun appendHit(context: Context, hitJson: JSONObject) {
        val file = storeFile(context)
        val lock = lockFile(file)
        try {
            lock.createNewFile()
            RandomAccessFile(lock, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val existing = readArrayUnlocked(file)
                    val merged = JSONArray().apply {
                        put(hitJson)
                        val limit = minOf(existing.length(), MAX_HITS - 1)
                        for (i in 0 until limit) {
                            put(existing.get(i))
                        }
                    }
                    writeAtomicUnlocked(file, merged.toString())
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "appendHit error: ${e.message}")
        }
    }

    fun drainHitsJson(context: Context): String {
        val file = storeFile(context)
        if (!file.exists() || file.length() <= 2L) return "[]"
        val lock = lockFile(file)
        return try {
            lock.createNewFile()
            RandomAccessFile(lock, "rw").use { raf ->
                raf.channel.lock().use { _ ->
                    val existing = readArrayUnlocked(file)
                    if (existing.length() == 0) {
                        "[]"
                    } else {
                        val payload = existing.toString()
                        writeAtomicUnlocked(file, "[]")
                        payload
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "drainHitsJson error: ${e.message}")
            "[]"
        }
    }

    private fun readArrayUnlocked(file: File): JSONArray {
        if (!file.exists()) return JSONArray()
        return try {
            val raw = file.readText().trim()
            if (raw.isEmpty() || raw == "[]") JSONArray() else JSONArray(raw)
        } catch (_: Exception) {
            JSONArray()
        }
    }

    private fun writeAtomicUnlocked(file: File, json: String) {
        val tmp = File(file.absolutePath + ".tmp")
        tmp.writeText(json)
        if (!tmp.renameTo(file)) {
            file.delete()
            if (!tmp.renameTo(file)) {
                file.writeText(json)
                tmp.delete()
            }
        }
    }
}
