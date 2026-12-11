import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:local_auth/local_auth.dart';
import '../call_recorder/models/call_recording.dart';
import '../call_recorder/repositories/call_recording_repository.dart';
import '../models/stealth_trigger_config.dart';
import '../services/database_helper.dart';
import 'keyword_alerts_screen.dart';
import 'media_hub_screen.dart';
import 'notification_history_screen.dart';
import 'stats_screen.dart';
import 'stealth_triggers_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  bool _isLoading = true;
  double _dbSizeMb = 0.0;
  double _avatarsSizeMb = 0.0;
  double _captureSizeMb = 0.0;
  double _callRecordingsSizeMb = 0.0;
  double _totalSizeMb = 0.0;

  // Capture settings
  bool _useFrontCamera = false;
  int _videoDurationSec = 0;
  int _audioDurationSec = 0;
  String _videoQuality = '720p';

  // Call Recorder settings
  CallAudioSource _callAudioSource = CallAudioSource.mic;
  bool _callAutoRecordEnabled = true;
  bool _callAutoDelete15Days = true;
  bool _callA11yEnabled = false;

  // All-notifications 24h history settings
  final LocalAuthentication _localAuth = LocalAuthentication();
  bool _allNotifHistoryEnabled = true;
  int _notifHistory24hCount = 0;
  int _mediaHubCount = 0;
  StealthTriggerConfig _stealthConfig = const StealthTriggerConfig();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadSettings();
    _calculateStorage();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadSettings();
    }
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final a11y = await CallRecordingRepository.instance.isAccessibilityServiceEnabled();
    final autoDelete15 = await CallRecordingRepository.instance.getAutoDeleteEnabled();
    int historyCount = 0;
    try {
      historyCount = await DatabaseHelper.instance.getNotificationHistoryCount24h();
    } catch (e) {
      debugPrint('Error loading 24h notification count: $e');
    }
    int mediaHubCount = 0;
    try {
      mediaHubCount = await DatabaseHelper.instance.getGlobalMediaCount();
    } catch (e) {
      debugPrint('Error loading global media count: $e');
    }
    final stealthConfig = await StealthTriggerConfig.load(prefs);
    if (!mounted) return;
    setState(() {
      _useFrontCamera = prefs.getBool('capture_use_front_camera') ?? false;
      _videoDurationSec = prefs.getInt('capture_video_duration') ?? 0;
      _audioDurationSec = prefs.getInt('capture_audio_duration') ?? 0;
      _videoQuality = prefs.getString('capture_video_quality') ?? '720p';
      _callAudioSource = CallAudioSource.fromWire(
        prefs.getString(CallRecordingRepository.prefKeyAudioSource),
      );
      _callAutoRecordEnabled =
          prefs.getBool(CallRecordingRepository.prefKeyAutoRecordEnabled) ?? true;
      _callAutoDelete15Days = autoDelete15;
      _callA11yEnabled = a11y;
      _allNotifHistoryEnabled =
          prefs.getBool('all_notifications_history_enabled') ?? true;
      _notifHistory24hCount = historyCount;
      _mediaHubCount = mediaHubCount;
      _stealthConfig = stealthConfig;
    });
  }

  Future<void> _openNotificationHistory() async {
    bool authenticated = false;
    try {
      final isAvailable =
          await _localAuth.canCheckBiometrics ||
          await _localAuth.isDeviceSupported();
      if (isAvailable) {
        authenticated = await _localAuth.authenticate(
          localizedReason: 'Authenticate to view 24-hour notification history',
          persistAcrossBackgrounding: true,
          biometricOnly: false,
        );
      } else {
        authenticated = true;
      }
    } catch (e) {
      debugPrint('Notification history auth error: $e');
    }

    if (!authenticated || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            const NotificationHistoryScreen(alreadyAuthenticated: true),
      ),
    );
    if (mounted) {
      _loadSettings();
    }
  }

  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('capture_use_front_camera', _useFrontCamera);
    await prefs.setInt('capture_video_duration', _videoDurationSec);
    await prefs.setInt('capture_audio_duration', _audioDurationSec);
    await prefs.setString('capture_video_quality', _videoQuality);
    await prefs.setString(
      CallRecordingRepository.prefKeyAudioSource,
      _callAudioSource.wireValue,
    );
    await prefs.setBool(
      CallRecordingRepository.prefKeyAutoRecordEnabled,
      _callAutoRecordEnabled,
    );
    await prefs.setBool(
      CallRecordingRepository.prefKeyAutoDelete15Days,
      _callAutoDelete15Days,
    );
  }

  Future<void> _calculateStorage() async {
    double dbSize = 0;
    double avatarsSize = 0;
    double captureSize = 0;
    double callRecSize = 0;

    try {
      // DB Size
      final dbPath = await getDatabasesPath();
      final dbFile = File(p.join(dbPath, 'silentsave.db'));
      if (dbFile.existsSync()) {
        dbSize = dbFile.lengthSync() / (1024 * 1024);
      }
    } catch (e) {
      debugPrint("Error calculating db size: $e");
    }

    try {
      // Avatars Size
      final supportDir = await getApplicationSupportDirectory();
      final avatarsDir = Directory('${supportDir.path}/avatars');
      if (avatarsDir.existsSync()) {
        int totalBytes = 0;
        await for (var entity in avatarsDir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            totalBytes += entity.lengthSync();
          }
        }
        avatarsSize = totalBytes / (1024 * 1024);
      }
    } catch (e) {
      debugPrint("Error calculating avatars size: $e");
    }

    try {
      // Capture folder size
      final externalDir = await getExternalStorageDirectory();
      if (externalDir != null) {
        final captureDir = Directory('${externalDir.path}/SilentCapture');
        if (captureDir.existsSync()) {
          int totalBytes = 0;
          await for (var entity in captureDir.list(recursive: true, followLinks: false)) {
            if (entity is File) {
              totalBytes += entity.lengthSync();
            }
          }
          captureSize = totalBytes / (1024 * 1024);
        }
      }
    } catch (e) {
      debugPrint("Error calculating capture size: $e");
    }

    try {
      final totalCallBytes =
          await DatabaseHelper.instance.getCallRecordingsTotalBytes();
      callRecSize = totalCallBytes / (1024 * 1024);
    } catch (e) {
      debugPrint("Error calculating call recordings size: $e");
    }

    setState(() {
      _dbSizeMb = dbSize;
      _avatarsSizeMb = avatarsSize;
      _captureSizeMb = captureSize;
      _callRecordingsSizeMb = callRecSize;
      _totalSizeMb = dbSize + avatarsSize + captureSize + callRecSize;
      _isLoading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        elevation: 0,
        backgroundColor: Colors.deepPurple.shade800,
        actions: [
          IconButton(
            icon: const Icon(Icons.bar_chart_rounded, color: Colors.tealAccent),
            tooltip: 'Stats Dashboard',
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (context) => const StatsScreen()),
              );
            },
          ),
        ],
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black87],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: _isLoading
            ? const Center(child: CircularProgressIndicator(color: Colors.deepPurple))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  // ── Analytics / Stats Dashboard ──────────────────────
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (context) => const StatsScreen()),
                      );
                    },
                    child: _buildSettingsTile(
                      icon: Icons.bar_chart_rounded,
                      title: 'Stats Dashboard',
                      subtitle: 'Messages per day, peak hours & top contacts',
                      trailing: const Icon(Icons.chevron_right, color: Colors.tealAccent),
                    ),
                  ),
                  const SizedBox(height: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(builder: (context) => const MediaHubScreen()),
                      );
                      if (mounted) {
                        _loadSettings();
                      }
                    },
                    child: _buildSettingsTile(
                      icon: Icons.perm_media_rounded,
                      title: 'Media & Links Hub',
                      subtitle: _mediaHubCount > 0
                          ? '$_mediaHubCount archived files • Photos, videos, audio, docs & links'
                          : 'Browse photos, videos, voice notes, docs & links',
                      trailing: const Icon(Icons.chevron_right, color: Colors.cyanAccent),
                    ),
                  ),
                  const SizedBox(height: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (context) => const KeywordAlertsScreen()),
                      );
                    },
                    child: _buildSettingsTile(
                      icon: Icons.notifications_active_outlined,
                      title: 'Keyword & Contact Alerts',
                      subtitle: 'Notify when watched words or contacts appear',
                      trailing: const Icon(Icons.chevron_right, color: Colors.amberAccent),
                    ),
                  ),
                  const SizedBox(height: 10),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: _openNotificationHistory,
                    child: _buildSettingsTile(
                      icon: Icons.history_rounded,
                      title: '24h Notification History',
                      subtitle: _allNotifHistoryEnabled
                          ? 'Locked • $_notifHistory24hCount notification(s) in last 24h'
                          : 'Paused • $_notifHistory24hCount saved in last 24h',
                      trailing: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.lock_outline, size: 18, color: Colors.deepPurpleAccent),
                          SizedBox(width: 4),
                          Icon(Icons.chevron_right, color: Colors.deepPurpleAccent),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildSettingsTile(
                    icon: Icons.notifications_paused_outlined,
                    title: 'Capture All Notifications (24h)',
                    subtitle: 'Auto-deletes after 24 hours • Low battery impact',
                    trailing: Switch(
                      value: _allNotifHistoryEnabled,
                      activeThumbColor: Colors.deepPurpleAccent,
                      onChanged: (value) async {
                        setState(() => _allNotifHistoryEnabled = value);
                        final prefs = await SharedPreferences.getInstance();
                        await prefs.setBool('all_notifications_history_enabled', value);
                      },
                    ),
                  ),
                  const SizedBox(height: 24),

                  // ── Capture Settings ─────────────────────────────────
                  const Text(
                    'Capture Settings',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                  const SizedBox(height: 16),

                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const StealthTriggersScreen(),
                        ),
                      );
                      if (mounted) {
                        _loadSettings();
                      }
                    },
                    child: _buildSettingsTile(
                      icon: Icons.bolt_rounded,
                      title: 'Quick-Access Stealth Triggers',
                      subtitle: _stealthConfig.settingsSummary,
                      trailing: const Icon(Icons.chevron_right, color: Colors.amberAccent),
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Camera selection
                  _buildSettingsTile(
                    icon: Icons.flip_camera_android,
                    title: 'Camera',
                    subtitle: _useFrontCamera ? 'Front camera' : 'Back camera',
                    trailing: Switch(
                      value: _useFrontCamera,
                      onChanged: (value) {
                        setState(() => _useFrontCamera = value);
                        _saveSettings();
                      },
                      activeThumbColor: Colors.deepPurpleAccent,
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Video duration
                  _buildSettingsTile(
                    icon: Icons.videocam,
                    title: 'Video Duration',
                    subtitle: _videoDurationSec == 0 ? 'Unlimited' : '${_videoDurationSec}s',
                    trailing: DropdownButton<int>(
                      value: _videoDurationSec,
                      dropdownColor: Colors.grey.shade800,
                      underline: const SizedBox(),
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('Unlimited', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 15, child: Text('15s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 30, child: Text('30s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 60, child: Text('60s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 120, child: Text('120s', style: TextStyle(color: Colors.white))),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          setState(() => _videoDurationSec = value);
                          _saveSettings();
                        }
                      },
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Audio duration
                  _buildSettingsTile(
                    icon: Icons.mic,
                    title: 'Audio Duration',
                    subtitle: _audioDurationSec == 0 ? 'Unlimited' : '${_audioDurationSec}s',
                    trailing: DropdownButton<int>(
                      value: _audioDurationSec,
                      dropdownColor: Colors.grey.shade800,
                      underline: const SizedBox(),
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('Unlimited', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 30, child: Text('30s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 60, child: Text('60s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 120, child: Text('120s', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: 300, child: Text('300s', style: TextStyle(color: Colors.white))),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          setState(() => _audioDurationSec = value);
                          _saveSettings();
                        }
                      },
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Video quality
                  _buildSettingsTile(
                    icon: Icons.high_quality,
                    title: 'Video Quality',
                    subtitle: _videoQuality,
                    trailing: DropdownButton<String>(
                      value: _videoQuality,
                      dropdownColor: Colors.grey.shade800,
                      underline: const SizedBox(),
                      items: const [
                        DropdownMenuItem(value: '720p', child: Text('720p', style: TextStyle(color: Colors.white))),
                        DropdownMenuItem(value: '1080p', child: Text('1080p', style: TextStyle(color: Colors.white))),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          setState(() => _videoQuality = value);
                          _saveSettings();
                        }
                      },
                    ),
                  ),
                  
                  const SizedBox(height: 32),

                  // ── Call Recorder Settings ───────────────────────────
                  const Text(
                    'Call Recorder Settings',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                  const SizedBox(height: 16),
                  _buildSettingsTile(
                    icon: Icons.autorenew,
                    title: 'Auto-Record WhatsApp Calls',
                    subtitle: '0-tap voice auto-start + 1-tap video prompt & auto-stop',
                    trailing: Switch(
                      value: _callAutoRecordEnabled,
                      activeThumbColor: Colors.tealAccent,
                      onChanged: (value) {
                        setState(() => _callAutoRecordEnabled = value);
                        _saveSettings();
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildSettingsTile(
                    icon: Icons.auto_delete_outlined,
                    title: 'Auto-Delete After 15 Days',
                    subtitle: 'Automatically remove call recordings older than 15 days',
                    trailing: Switch(
                      value: _callAutoDelete15Days,
                      activeThumbColor: Colors.tealAccent,
                      onChanged: (value) async {
                        setState(() => _callAutoDelete15Days = value);
                        await CallRecordingRepository.instance.setAutoDeleteEnabled(value);
                        if (value) {
                          final purged = await CallRecordingRepository.instance
                              .purgeExpiredRecordings();
                          if (purged > 0) _calculateStorage();
                        }
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildSettingsTile(
                    icon: Icons.accessibility_new,
                    title: 'Accessibility Auto-Start Service',
                    subtitle: _callA11yEnabled
                        ? 'Enabled — 0-tap background voice recording active'
                        : 'Disabled — tap to enable "SilentSave Auto Call Recorder"',
                    trailing: TextButton(
                      onPressed: () {
                        CallRecordingRepository.instance.openAccessibilitySettings();
                      },
                      child: Text(
                        _callA11yEnabled ? 'Settings' : 'Enable',
                        style: TextStyle(
                          color: _callA11yEnabled ? Colors.greenAccent : Colors.amberAccent,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _buildSettingsTile(
                    icon: Icons.settings_voice,
                    title: 'Call Audio Source',
                    subtitle: _callAudioSource.description,
                    trailing: DropdownButton<CallAudioSource>(
                      value: _callAudioSource,
                      dropdownColor: Colors.grey.shade800,
                      underline: const SizedBox(),
                      items: CallAudioSource.values.map((src) {
                        return DropdownMenuItem(
                          value: src,
                          child: Text(
                            src.wireValue,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                          ),
                        );
                      }).toList(),
                      onChanged: (value) {
                        if (value != null) {
                          setState(() => _callAudioSource = value);
                          _saveSettings();
                        }
                      },
                    ),
                  ),

                  const SizedBox(height: 32),
                  
                  // ── Storage Usage ─────────────────────────────────────
                  const Text(
                    'Storage Usage',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                  const SizedBox(height: 16),
                  _buildStorageItem(Icons.storage, 'Database (Messages)', _dbSizeMb),
                  const SizedBox(height: 12),
                  _buildStorageItem(Icons.image, 'Avatars & Media', _avatarsSizeMb),
                  const SizedBox(height: 12),
                  _buildStorageItem(Icons.camera_alt, 'Captures', _captureSizeMb),
                  const SizedBox(height: 12),
                  _buildStorageItem(Icons.phone_in_talk, 'Call Recordings', _callRecordingsSizeMb),
                  const Divider(color: Colors.grey, height: 32),
                  _buildStorageItem(Icons.data_usage, 'Total Usage', _totalSizeMb, isTotal: true),
                ],
              ),
      ),
    );
  }

  Widget _buildSettingsTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget trailing,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.grey.shade800.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, color: Colors.deepPurpleAccent, size: 24),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 15, color: Colors.white)),
                Text(subtitle, style: TextStyle(fontSize: 12, color: Colors.grey.shade400)),
              ],
            ),
          ),
          trailing,
        ],
      ),
    );
  }

  Widget _buildStorageItem(IconData icon, String title, double sizeMb, {bool isTotal = false}) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isTotal ? Colors.deepPurple.shade800.withValues(alpha: 0.3) : Colors.grey.shade800.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: isTotal ? Border.all(color: Colors.deepPurple.shade500) : null,
      ),
      child: Row(
        children: [
          Icon(icon, color: isTotal ? Colors.deepPurpleAccent : Colors.grey.shade400, size: 28),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 16,
                fontWeight: isTotal ? FontWeight.bold : FontWeight.normal,
                color: Colors.white,
              ),
            ),
          ),
          Text(
            '${sizeMb.toStringAsFixed(2)} MB',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: isTotal ? Colors.deepPurpleAccent : Colors.white70,
            ),
          ),
        ],
      ),
    );
  }
}
