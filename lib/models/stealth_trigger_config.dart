import 'package:shared_preferences/shared_preferences.dart';

enum StealthCaptureAction {
  photo('photo', 'Photo', 'Quick Photo', 'Capture 1 silent photo', 'Quick Photo'),
  video('video', 'Video', 'Video Toggle', 'Start or stop video recording', 'Quick Video'),
  audio('audio', 'Audio', 'Audio Toggle', 'Start or stop audio recording', 'Quick Audio');

  final String wireValue;
  final String shortLabel;
  final String label;
  final String description;
  final String defaultShortcutLabel;

  const StealthCaptureAction(
    this.wireValue,
    this.shortLabel,
    this.label,
    this.description,
    this.defaultShortcutLabel,
  );

  static StealthCaptureAction fromWire(String? raw) {
    switch (raw?.toLowerCase()) {
      case 'video':
        return StealthCaptureAction.video;
      case 'audio':
        return StealthCaptureAction.audio;
      default:
        return StealthCaptureAction.photo;
    }
  }
}

enum VolumeTriggerPattern {
  tripleVolDown(
    'triple_vol_down',
    '3× Vol Down (Recommended)',
    'Vol−  Vol−  Vol−',
    'Press Volume Down 3 times quickly (within 1.2s)',
  ),
  tripleVolUp(
    'triple_vol_up',
    '3× Vol Up',
    'Vol+  Vol+  Vol+',
    'Press Volume Up 3 times quickly (within 1.2s)',
  ),
  upDownUp(
    'up_down_up',
    'Vol Up → Down → Up',
    'Vol+  Vol−  Vol+',
    'Alternate Volume Up, Down, then Up (within 1.5s)',
  );

  final String wireValue;
  final String label;
  final String keysPreview;
  final String description;

  const VolumeTriggerPattern(
    this.wireValue,
    this.label,
    this.keysPreview,
    this.description,
  );

  static VolumeTriggerPattern fromWire(String? raw) {
    switch (raw) {
      case 'triple_vol_up':
        return VolumeTriggerPattern.tripleVolUp;
      case 'up_down_up':
        return VolumeTriggerPattern.upDownUp;
      default:
        return VolumeTriggerPattern.tripleVolDown;
    }
  }
}

class StealthTriggerConfig {
  static const String prefKeyTileMode = 'stealth_tile_mode';
  static const String prefKeyVolumeEnabled = 'stealth_volume_enabled';
  static const String prefKeyVolumeAction = 'stealth_volume_action';
  static const String prefKeyVolumePattern = 'stealth_volume_pattern';
  static const String prefKeyHapticEnabled = 'stealth_haptic_enabled';

  final StealthCaptureAction tileMode;
  final bool volumeEnabled;
  final StealthCaptureAction volumeAction;
  final VolumeTriggerPattern volumePattern;
  final bool hapticEnabled;

  const StealthTriggerConfig({
    this.tileMode = StealthCaptureAction.photo,
    this.volumeEnabled = false,
    this.volumeAction = StealthCaptureAction.photo,
    this.volumePattern = VolumeTriggerPattern.tripleVolDown,
    this.hapticEnabled = true,
  });

  StealthTriggerConfig copyWith({
    StealthCaptureAction? tileMode,
    bool? volumeEnabled,
    StealthCaptureAction? volumeAction,
    VolumeTriggerPattern? volumePattern,
    bool? hapticEnabled,
  }) {
    return StealthTriggerConfig(
      tileMode: tileMode ?? this.tileMode,
      volumeEnabled: volumeEnabled ?? this.volumeEnabled,
      volumeAction: volumeAction ?? this.volumeAction,
      volumePattern: volumePattern ?? this.volumePattern,
      hapticEnabled: hapticEnabled ?? this.hapticEnabled,
    );
  }

  static Future<StealthTriggerConfig> load([SharedPreferences? prefs]) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    return StealthTriggerConfig(
      tileMode: StealthCaptureAction.fromWire(store.getString(prefKeyTileMode)),
      volumeEnabled: store.getBool(prefKeyVolumeEnabled) ?? false,
      volumeAction: StealthCaptureAction.fromWire(
        store.getString(prefKeyVolumeAction),
      ),
      volumePattern: VolumeTriggerPattern.fromWire(
        store.getString(prefKeyVolumePattern),
      ),
      hapticEnabled: store.getBool(prefKeyHapticEnabled) ?? true,
    );
  }

  Future<void> save([SharedPreferences? prefs]) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    await store.setString(prefKeyTileMode, tileMode.wireValue);
    await store.setBool(prefKeyVolumeEnabled, volumeEnabled);
    await store.setString(prefKeyVolumeAction, volumeAction.wireValue);
    await store.setString(prefKeyVolumePattern, volumePattern.wireValue);
    await store.setBool(prefKeyHapticEnabled, hapticEnabled);
  }

  String get settingsSummary {
    if (volumeEnabled) {
      return 'QS Tile: ${tileMode.shortLabel} • Volume: ${volumePattern.keysPreview} (${volumeAction.shortLabel})';
    }
    return 'QS Tile: ${tileMode.shortLabel} • Shortcuts & Volume trigger';
  }
}
