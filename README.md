# SilentSave — Personal Message, Media & Call Archive

**SilentSave** (`v3.4.0+`) is an offline-first Android application built with Flutter and native Kotlin that captures and preserves notifications, messages, media attachments, and WhatsApp calls in private local storage. All processing, encryption, and archival happen completely on-device with zero cloud sync or telemetry.

---

## Key Features

### Message Archiving, Anti-Delete & Ghost Reply
- **Real-Time Notification Capture**: Intercepts incoming messages, sender names, group metadata, and timestamps from **WhatsApp**, **WhatsApp Business**, and **Instagram Direct** directly in native Kotlin (`NotificationListener`).
- **Anti-Delete Preservation**: Saves incoming messages and media before senders use *"Delete for Everyone"* (WhatsApp) or unsend (Instagram).
- **Group Chat Intelligence**: Isolates individual senders inside groups while stripping dynamic unread suffixes (`(5 messages)`).
- **Ghost Reply (Stealth Quick Reply)**: Reply directly from inside SilentSave using cached Android `RemoteInput` notification actions (`GhostReplyCache`) without opening WhatsApp or Instagram's chat UI. Outgoing replies are stored with `isOutgoing = 1`.
- **Chat Export**: Export conversation timelines cleanly (`ChatExportService`).

### Global Media & Links Hub + Zero-Touch Media Engine
- **Global Media & Links Hub**: Unified Settings hub browsing archived **Photos**, **Videos**, **Voice Notes**, **Documents**, and **Extracted URLs** across every conversation, with search, app/date-range filters, **Saved-Only** filtering, and **15-day retention countdown badges** (`Xd Yh left`).
- **Zero-Touch Background SAF Observer**: Monitors WhatsApp media directories via Storage Access Framework (`MediaWatcherService`) with wake-locked burst scans, plus direct notification byte streaming for inline images.
- **1-to-1 Media Matching & Saved Exemption**: Links media files safely via `media_attachments` and timestamp heuristics, while pinning messages/media (`isSaved = 1`) exempts them from the 15-day auto-cleanup.
- **Native Clipboard Copy & Sharing**: Copies images, videos, audio, and documents via `FileProvider` content URIs (`ClipboardManager`) and exports files via `SharePlus`, `Gal`, or public `/Download/SilentSave`.
- **Rich Media Viewer & Document Launcher**: Zoomable image viewer (`ZoomableImage`), integrated video/audio playback, LRU video thumbnails (`VideoThumbnailWidget`), and default system document viewing.

### Biometric-Locked 24h Notification History
- **All-App 24h Audit Log**: Captures transient system notifications across installed apps with app icons, sender avatars, inline picture previews, package filtering, detail sheets, and automatic 24-hour expiration.
- **Biometric Gate**: Requires device biometrics / credentials (`local_auth`) to unlock and browse the 24h log.

### WhatsApp Call Recorder
- **Zero-Tap Voice & 1-Tap Video Recording**: Detects active WhatsApp / WhatsApp Business calls via `CallAutoRecordCoordinator` and records voice calls automatically via `CallRecorderService` + `CallRecorderAccessibilityService`, or launches a 1-tap `MediaProjection` confirmation (`CallRecordPromptActivity`) for video calls.
- **Audio Source Selection & Recovery**: Supports `VOICE_RECOGNITION`, `MIC`, and `VOICE_COMMUNICATION`, recovers interrupted staging recordings on startup, tracks storage meters, and includes a **24-hour Call Recordings Trash Bin** with notes and rename support.

### Silent Capture Suite & Quick-Access Stealth Triggers
- **Background Capture (`SilentCaptureService`)**: Headless photo, video (720p/1080p), and audio capture via Android **Camera2 API** and `MediaRecorder`, backed by a 24-hour Recycle Bin (`TrashScreen`).
- **Quick Settings Tile & Home Shortcuts**: 1-tap OS Quick Settings Tile (`StealthCaptureTileService`), dynamic launcher/pinned shortcuts (`StealthShortcutManager`), and a zero-flash translucent trampoline (`StealthTriggerActivity`).
- **Hardware Volume Triggers**: Configurable triple-press / up-down-up hardware volume button patterns (`VolumeButtonTriggerDetector` inside `CallRecorderAccessibilityService`) with subtle haptic confirmation (`StealthHaptics`).

### Keyword Alerts, Statistics & On-Device Security
- **Keyword & Contact Alerts**: Configure watch rules matching keywords or contacts (`KeywordAlertService` + `NativeKeywordAlertStore`) to trigger high-priority local alert notifications and log hit history.
- **Analytics & Chat Info**: Message activity charts, per-member stats, and chat media galleries (`StatsScreen`, `ChatInfoScreen`).
- **AES Encryption & OEM Resilience**: Optional on-device AES encryption (`EncryptionService` + `flutter_secure_storage`), multi-process isolation, `KeepAliveService` foreground watchdog, `NlsHealthWorker`, and daily `CleanupWorker` maintenance.

---

## Multi-Process Architecture

To keep background capture lightweight (~20–35 MB) and prevent aggressive OEM memory managers (such as Infinix/Transsion XOS, MIUI, ColorOS, and OneUI) from terminating background services when Flutter's UI/GPU caches grow, SilentSave separates execution into **two Android processes**:

```
┌──────────────────────────────────────────────────────────────────────────────┐
│                 Default UI Process (com.silentsave.silentsave)               │
├──────────────────────────────────────────────────────────────────────────────┤
│ • MainActivity (FlutterFragmentActivity + MethodChannel + FileProvider)      │
│ • Flutter UI & Services (Home, Conversation, MediaHub, CallRecorder, Stats)  │
│ • WorkManager InitializationProvider, NlsHealthWorker, CleanupWorker         │
│ • BootReceiver (boot & package-update recovery)                              │
└───────────────┬──────────────────────────────────────────▲───────────────────┘
                │ ContentProvider.call()                   │ Scoped Broadcasts
                │ (BackgroundBridge / :bg_bridge)          │ (RECEIVER_NOT_EXPORTED)
                ▼                                          │
┌──────────────────────────────────────────────────────────┴───────────────────┐
│              Isolated Background Process (com.silentsave.silentsave:bg)      │
├──────────────────────────────────────────────────────────────────────────────┤
│ • NotificationListener (message, GhostReplyCache, keyword alerts, 24h log)   │
│ • KeepAliveService (foreground watchdog + 10m self-ping alarm)               │
│ • MediaWatcherService (SAF ContentObserver + burst scanner)                  │
│ • SilentCaptureService & Stealth* (Camera2, MediaRecorder, QS Tile)          │
│ • CallRecorderService, CallRecorderAccessibilityService, CallAutoRecord      │
│ • NativeDatabaseHelper (WAL SQLite writes) & CrossProcessFlutterPrefs (XML)  │
└──────────────────────────────────────────────────────────────────────────────┘
```

---

## Database Schema (SQLite v13, WAL Mode)

1. **`messages`**
   - Columns: `id`, `sender`, `message`, `app`, `timestamp`, `isDeleted`, `isRead`, `senderName`, `isGroupChat`, `avatarPath`, `mediaPath`, `isSaved`, `isOutgoing`
   - Indexes: `idx_dedup`, `idx_sender`, `idx_conversations_base`, `idx_conversations_unread`, `idx_saved_messages`
2. **`media_attachments`**
   - Columns: `id`, `notification_id`, `candidate_notification_ids`, `media_type`, `file_path`, `original_uri`, `sender_name`, `captured_at`, `matched`
   - Indexes: `idx_media_notification`, `idx_media_captured`
3. **`call_recordings`**
   - Columns: `id`, `media_store_id`, `media_uri`, `file_path`, `display_name`, `mode`, `audio_source`, `mime_type`, `duration_ms`, `size_bytes`, `created_at`, `is_partial`, `backup_synced`, `note`, `is_trashed`, `trashed_at`
   - Indexes: `idx_call_recordings_uri` (unique), `idx_call_recordings_created`
4. **`notification_history`**
   - Columns: `id`, `package_name`, `app_name`, `title`, `text`, `timestamp`, `notification_key`, `app_icon_path`, `avatar_path`, `picture_path`
   - Indexes: `idx_notif_history_ts`, `idx_notif_history_pkg_ts`

---

## Setup Instructions

### Prerequisites
- **Flutter SDK** with Dart SDK `^3.9.2`
- **Android SDK**: `minSdk = 29` (Android 10+), `targetSdk = 34` (Android 14)
- Physical Android device (required for live `NotificationListenerService`, SAF, Camera2, and Call Recording)

### Installation & Verification

1. **Clone & install dependencies:**
   ```bash
   git clone https://github.com/your-username/silentsave.git
   cd silentsave
   flutter pub get
   ```

2. **Run tests & static analysis:**
   ```bash
   flutter analyze
   flutter test
   ```

3. **Run on your connected Android device (release recommended for low UI RAM):**
   ```bash
   flutter run --release
   ```

### First-Time Permission Setup

1. **Notification Access**: Enable *SilentSave Notification Listener* in Android Settings for message archiving, Ghost Reply, call detection, and 24h history.
2. **WhatsApp Media Folder (SAF)**: Grant folder access to `Android/media/com.whatsapp/WhatsApp/Media` in Settings for zero-touch photo, video, voice note, and document capture.
3. **Accessibility Service (Optional)**: Enable *SilentSave Auto Call Recorder* in Accessibility Settings for zero-tap voice call auto-recording and hardware volume stealth triggers.
4. **Battery Optimization Exemption**: Allow unrestricted background battery usage so Android and OEM task cleaners keep `:bg` services uninterrupted.

---

## Permissions Summary

| Permission | Purpose |
| :--- | :--- |
| `BIND_NOTIFICATION_LISTENER_SERVICE` | Archive chat notifications, extract inline media, power Ghost Reply & 24h log |
| `FOREGROUND_SERVICE` & `FOREGROUND_SERVICE_SPECIAL_USE` | Keep `:bg` monitoring active across OEM background cleaners |
| `FOREGROUND_SERVICE_CAMERA` / `_MICROPHONE` / `_MEDIA_PROJECTION` | Headless stealth photo/video/audio capture and WhatsApp call recording |
| `BIND_ACCESSIBILITY_SERVICE` | Background microphone eligibility for 0-tap voice call recording & volume triggers |
| `BIND_QUICK_SETTINGS_TILE` | Interactive Android Quick Settings Tile for 1-tap stealth capture |
| `RECEIVE_BOOT_COMPLETED` | Automatically restore `:bg` services and NLS bindings after reboot/update |
| `WAKE_LOCK` & `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` | Complete background SAF scans reliably in Doze/idle states |
| `CAMERA`, `RECORD_AUDIO`, `VIBRATE` | Optional Stealth Capture suite, Call Recorder, and stealth haptic feedback |
| `READ_MEDIA_IMAGES` / `_VIDEO` / `_AUDIO` (`READ_EXTERNAL_STORAGE` <=32) | Sync and inspect device media & call recordings under Scoped Storage |
| `POST_NOTIFICATIONS` & `USE_FULL_SCREEN_INTENT` | Foreground status notifications, keyword alerts, and call recording prompts |
| `USE_BIOMETRIC` | Biometric protection for Captures, 24h Notification History, and private views |
| `QUERY_ALL_PACKAGES` | Resolve human-readable app labels and icons for the 24h notification history (sideloaded personal build) |

---

## Project Structure

```
silentsave/
├── android/
│   └── app/src/main/
│       ├── AndroidManifest.xml                      # Dual-process (:bg & default) components & permissions
│       ├── res/                                     # Drawables (QS tile/shortcuts), strings, accessibility & FileProvider XML
│       └── kotlin/com/silentsave/silentsave/
│           ├── MainActivity.kt                      # FlutterActivity, MethodChannel bridge, FileProvider, IPC receiver
│           ├── BackgroundBridge.kt                  # Typed main -> :bg ContentProvider IPC client & broadcast constants
│           ├── BackgroundBridgeProvider.kt          # Unexported :bg ContentProvider serving RPC calls
│           ├── CrossProcessFlutterPrefs.kt          # Read-only XML parser keeping :bg synced with FlutterSharedPreferences
│           ├── NativeKeywordAlertStore.kt           # File-locked keyword alert hit store drained cross-process
│           ├── GhostReplyCache.kt                   # RemoteInput PendingIntent cache & echo suppression
│           ├── NotificationListener.kt              # Notification archiving, Ghost Reply hook, 24h log, keyword alerts
│           ├── MediaWatcherService.kt               # SAF ContentObserver, burst scanner & media_attachments linker
│           ├── NativeDatabaseHelper.kt              # Direct WAL SQLite writer & retention pruning
│           ├── KeepAliveService.kt                  # Persistent :bg watchdog FGS & 10-min self-ping alarm
│           ├── SilentCaptureService.kt              # Camera2 & MediaRecorder headless capture service
│           ├── BootReceiver.kt                      # Rebinds NLS & restores services on boot / app update
│           ├── NlsHealthWorker.kt                   # Periodic WorkManager NLS & KeepAlive health check
│           ├── CleanupWorker.kt                     # Daily trash & 15-day retention maintenance worker
│           ├── callrecorder/
│           │   ├── CallRecorderChannelHandler.kt    # Flutter MethodChannel/EventChannel + :bg state sync
│           │   ├── CallRecorderService.kt           # Voice (mic) & video (MediaProjection) FGS + EventBus
│           │   ├── CallAutoRecordCoordinator.kt     # WhatsApp call phase detection & auto-start/stop
│           │   ├── CallRecorderAccessibilityService.kt # Background mic eligibility overlay & volume key hook
│           │   ├── CallMediaRecorderEngine.kt       # AudioRecord / MediaRecorder / VirtualDisplay pipeline
│           │   ├── CallRecordingRepository.kt       # MediaStore + SQLite sync, notes & 24h trash
│           │   ├── CallRecordPromptActivity.kt      # Transparent MediaProjection consent trampoline
│           │   └── CallRecordingModel.kt            # Recorder enums, state events & entities
│           └── stealth/
│               ├── StealthCaptureTileService.kt     # Quick Settings Tile
│               ├── StealthTriggerActivity.kt        # Zero-flash Android 14+ capture trampoline
│               ├── StealthTriggerDispatcher.kt      # Coordinates QS Tile, shortcuts & volume triggers
│               ├── StealthShortcutManager.kt        # Dynamic/pinned shortcuts & OS tile prompt
│               ├── StealthTriggerPrefs.kt           # Cross-process stealth & capture preference reader
│               ├── VolumeButtonTriggerDetector.kt   # Hardware key sequence detector
│               └── StealthHaptics.kt                # Subtle start/stop haptic pulses
├── lib/
│   ├── main.dart                                    # Entry point, theme & imageCache caps
│   ├── call_recorder/                               # Call Recorder models, repository, controller & screens
│   ├── models/                                      # MessageModel, MediaHubItem, NotificationHistoryItem, StealthTriggerConfig
│   ├── screens/                                     # Home, Conversation, MediaHub, ChatInfo, Capture, StealthTriggers,
│   │                                                # NotificationHistory, KeywordAlerts, Stats, Settings, Trash
│   ├── services/                                    # DatabaseHelper, NotificationService, EncryptionService,
│   │                                                # KeywordAlertService, ChatExportService
│   ├── utils/                                       # TextSanitizer, TimestampMatcher
│   └── widgets/                                     # FullScreenMediaViewer, VideoThumbnailWidget, ZoomableImage
└── test/                                            # Unit & widget tests (schema, dedup, Ghost Reply, Media Hub, Stealth, Trash, etc.)
```

---

## Security & Privacy Notice

- **Strictly On-Device**: SilentSave contains no cloud synchronization or analytics SDKs; all messages, captured media, and call recordings stay inside device-local storage.
- **Personal Archival Only**: Intended solely for personal message and media backup in accordance with local laws and platform terms of service.

---

## License

Distributed under the MIT License. See [LICENSE](LICENSE) for more information.
