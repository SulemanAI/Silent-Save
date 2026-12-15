package com.silentsave.silentsave

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import android.util.Xml
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.io.FileInputStream

/**
 * Read-only cross-process reader for Flutter's `FlutterSharedPreferences.xml`.
 *
 * Why this exists:
 * Android's standard [SharedPreferences] caches values in-memory per process, so
 * `:bg` services do not see updates made by Flutter in the main process without
 * re-parsing the backing XML file. Using [XmlPullParser] keyed by `(lastModified, length)`
 * ensures `:bg` always observes the latest settings saved in Flutter without ever
 * writing to `FlutterSharedPreferences` from `:bg`.
 */
object CrossProcessFlutterPrefs {
    private const val TAG = "CrossProcessPrefs"
    private const val PREFS_NAME = "FlutterSharedPreferences"

    private val lock = Any()
    private var cachedModifiedMs: Long = -1L
    private var cachedLength: Long = -1L
    private var cachedValues: Map<String, Any?> = emptyMap()

    private fun prefsFile(context: Context): File =
        File(context.applicationContext.applicationInfo.dataDir, "shared_prefs/$PREFS_NAME.xml")

    private fun loadValues(context: Context): Map<String, Any?>? {
        val file = prefsFile(context)
        if (!file.exists() || !file.canRead()) return null

        val lastMod = file.lastModified()
        val length = file.length()
        synchronized(lock) {
            if (lastMod == cachedModifiedMs && length == cachedLength) {
                return cachedValues
            }
            val parsed = parseXmlFile(file) ?: return null
            cachedModifiedMs = lastMod
            cachedLength = length
            cachedValues = parsed
            return parsed
        }
    }

    private fun parseXmlFile(file: File): Map<String, Any?>? {
        return try {
            val map = HashMap<String, Any?>()
            FileInputStream(file).use { stream ->
                val parser = Xml.newPullParser()
                parser.setFeature(XmlPullParser.FEATURE_PROCESS_NAMESPACES, false)
                parser.setInput(stream, "UTF-8")

                var eventType = parser.eventType
                var currentSetName: String? = null
                var currentSet: MutableSet<String>? = null

                while (eventType != XmlPullParser.END_DOCUMENT) {
                    when (eventType) {
                        XmlPullParser.START_TAG -> {
                            val tag = parser.name
                            val nameAttr = parser.getAttributeValue(null, "name")
                            val valueAttr = parser.getAttributeValue(null, "value")
                            when (tag) {
                                "boolean" -> if (nameAttr != null) {
                                    map[nameAttr] = valueAttr?.toBooleanStrictOrNull() ?: false
                                }
                                "int" -> if (nameAttr != null) {
                                    map[nameAttr] = valueAttr?.toIntOrNull()
                                }
                                "long" -> if (nameAttr != null) {
                                    map[nameAttr] = valueAttr?.toLongOrNull()
                                }
                                "float" -> if (nameAttr != null) {
                                    map[nameAttr] = valueAttr?.toFloatOrNull()
                                }
                                "string" -> {
                                    if (currentSet != null) {
                                        currentSet.add(parser.nextText())
                                    } else if (nameAttr != null) {
                                        map[nameAttr] = parser.nextText()
                                    }
                                }
                                "set" -> if (nameAttr != null) {
                                    currentSetName = nameAttr
                                    currentSet = LinkedHashSet()
                                }
                            }
                        }
                        XmlPullParser.END_TAG -> {
                            if (parser.name == "set" && currentSetName != null) {
                                map[currentSetName] = currentSet ?: emptySet<String>()
                                currentSetName = null
                                currentSet = null
                            }
                        }
                    }
                    eventType = parser.next()
                }
            }
            map
        } catch (e: Exception) {
            Log.w(TAG, "XML parse failed, falling back to SharedPreferences: ${e.message}")
            null
        }
    }

    private fun fallbackPrefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun getBoolean(context: Context, key: String, default: Boolean): Boolean {
        val values = loadValues(context)
        if (values != null) {
            if (!values.containsKey(key)) return default
            return (values[key] as? Boolean) ?: default
        }
        return try {
            fallbackPrefs(context).getBoolean(key, default)
        } catch (_: Exception) {
            default
        }
    }

    fun getString(context: Context, key: String, default: String?): String? {
        val values = loadValues(context)
        if (values != null) {
            if (!values.containsKey(key)) return default
            return (values[key] as? String) ?: default
        }
        return try {
            fallbackPrefs(context).getString(key, default)
        } catch (_: Exception) {
            default
        }
    }

    fun getInt(context: Context, key: String, default: Int): Int {
        val values = loadValues(context)
        if (values != null) {
            if (!values.containsKey(key)) return default
            return when (val v = values[key]) {
                is Int -> v
                is Long -> v.toInt()
                is Number -> v.toInt()
                else -> default
            }
        }
        val prefs = fallbackPrefs(context)
        return try {
            prefs.getLong(key, default.toLong()).toInt()
        } catch (_: ClassCastException) {
            try {
                prefs.getInt(key, default)
            } catch (_: Exception) {
                default
            }
        } catch (_: Exception) {
            default
        }
    }

    fun getLong(context: Context, key: String, default: Long): Long {
        val values = loadValues(context)
        if (values != null) {
            if (!values.containsKey(key)) return default
            return when (val v = values[key]) {
                is Long -> v
                is Int -> v.toLong()
                is Number -> v.toLong()
                else -> default
            }
        }
        val prefs = fallbackPrefs(context)
        return try {
            prefs.getLong(key, default)
        } catch (_: ClassCastException) {
            try {
                prefs.getInt(key, default.toInt()).toLong()
            } catch (_: Exception) {
                default
            }
        } catch (_: Exception) {
            default
        }
    }
}
