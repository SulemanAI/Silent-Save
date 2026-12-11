import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../call_recorder/repositories/call_recording_repository.dart';
import '../models/stealth_trigger_config.dart';
import '../services/notification_service.dart';

class StealthTriggerViewState {
  final StealthTriggerConfig config;
  final bool hasCameraPermission;
  final bool hasAudioPermission;
  final bool accessibilityEnabled;
  final bool supportsOneTapTileAdd;
  final bool supportsPinShortcut;

  const StealthTriggerViewState({
    required this.config,
    required this.hasCameraPermission,
    required this.hasAudioPermission,
    required this.accessibilityEnabled,
    required this.supportsOneTapTileAdd,
    required this.supportsPinShortcut,
  });

  StealthTriggerViewState copyWith({
    StealthTriggerConfig? config,
    bool? hasCameraPermission,
    bool? hasAudioPermission,
    bool? accessibilityEnabled,
    bool? supportsOneTapTileAdd,
    bool? supportsPinShortcut,
  }) {
    return StealthTriggerViewState(
      config: config ?? this.config,
      hasCameraPermission: hasCameraPermission ?? this.hasCameraPermission,
      hasAudioPermission: hasAudioPermission ?? this.hasAudioPermission,
      accessibilityEnabled: accessibilityEnabled ?? this.accessibilityEnabled,
      supportsOneTapTileAdd:
          supportsOneTapTileAdd ?? this.supportsOneTapTileAdd,
      supportsPinShortcut: supportsPinShortcut ?? this.supportsPinShortcut,
    );
  }
}

/// Setup hub for Quick Settings Tile, home-screen pinned shortcuts,
/// and hardware volume-button quick capture triggers.
class StealthTriggersScreen extends StatefulWidget {
  final Future<StealthTriggerViewState> Function()? loadStateOverride;
  final Future<void> Function(StealthTriggerConfig config)?
  onSaveConfigOverride;
  final Future<String> Function()? onAddTileOverride;
  final Future<bool> Function(String mode, String? label)?
  onPinShortcutOverride;
  final Future<void> Function()? onOpenAccessibilityOverride;
  final Future<bool> Function(String mode)? onTestTriggerOverride;

  const StealthTriggersScreen({
    super.key,
    this.loadStateOverride,
    this.onSaveConfigOverride,
    this.onAddTileOverride,
    this.onPinShortcutOverride,
    this.onOpenAccessibilityOverride,
    this.onTestTriggerOverride,
  });

  @override
  State<StealthTriggersScreen> createState() => _StealthTriggersScreenState();
}

class _StealthTriggersScreenState extends State<StealthTriggersScreen>
    with WidgetsBindingObserver {
  bool _isLoading = true;
  StealthTriggerViewState _state = const StealthTriggerViewState(
    config: StealthTriggerConfig(),
    hasCameraPermission: false,
    hasAudioPermission: false,
    accessibilityEnabled: false,
    supportsOneTapTileAdd: false,
    supportsPinShortcut: true,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadState();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadState();
    }
  }

  Future<void> _loadState() async {
    try {
      final StealthTriggerViewState loaded;
      if (widget.loadStateOverride != null) {
        loaded = await widget.loadStateOverride!();
      } else {
        final results = await Future.wait([
          StealthTriggerConfig.load(),
          NotificationService.instance.hasCameraPermission(),
          NotificationService.instance.hasAudioPermission(),
          NotificationService.instance.getStealthTriggerCapabilities(),
        ]);
        final config = results[0] as StealthTriggerConfig;
        final hasCamera = results[1] as bool;
        final hasAudio = results[2] as bool;
        final caps = results[3] as Map<String, dynamic>;

        loaded = StealthTriggerViewState(
          config: config,
          hasCameraPermission: hasCamera,
          hasAudioPermission: hasAudio,
          accessibilityEnabled: caps['accessibilityEnabled'] == true,
          supportsOneTapTileAdd: caps['supportsOneTapTileAdd'] == true,
          supportsPinShortcut: caps['supportsPinShortcut'] == true,
        );
      }
      if (!mounted) return;
      setState(() {
        _state = loaded;
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('[StealthTriggersScreen] Error loading state: $e');
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _updateConfig(StealthTriggerConfig nextConfig) async {
    setState(() {
      _state = _state.copyWith(config: nextConfig);
    });
    if (widget.onSaveConfigOverride != null) {
      await widget.onSaveConfigOverride!(nextConfig);
    } else {
      await nextConfig.save();
      await NotificationService.instance.refreshQuickSettingsTile();
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _requestCameraPermission() async {
    final status = await Permission.camera.request();
    if (!mounted) return;
    setState(() {
      _state = _state.copyWith(hasCameraPermission: status.isGranted);
    });
    if (!status.isGranted && status.isPermanentlyDenied) {
      openAppSettings();
    }
  }

  Future<void> _requestAudioPermission() async {
    final status = await Permission.microphone.request();
    if (!mounted) return;
    setState(() {
      _state = _state.copyWith(hasAudioPermission: status.isGranted);
    });
    if (!status.isGranted && status.isPermanentlyDenied) {
      openAppSettings();
    }
  }

  Future<void> _openAccessibilitySettings() async {
    if (widget.onOpenAccessibilityOverride != null) {
      await widget.onOpenAccessibilityOverride!();
    } else {
      await CallRecordingRepository.instance.openAccessibilitySettings();
    }
  }

  Future<void> _handleAddQuickSettingsTile() async {
    final result = widget.onAddTileOverride != null
        ? await widget.onAddTileOverride!()
        : await NotificationService.instance.requestAddQuickSettingsTile();
    if (!mounted) return;

    switch (result) {
      case 'added':
        _showSnack('Quick Capture tile added to Quick Settings');
        break;
      case 'already_added':
        _showSnack('Quick Capture tile is already in Quick Settings');
        break;
      case 'denied':
        _showSnack('Tile request cancelled');
        break;
      case 'manual_required':
        await _showManualTileDialog();
        break;
      default:
        await _showManualTileDialog();
    }
  }

  Future<void> _showManualTileDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey.shade900,
        title: const Row(
          children: [
            Icon(Icons.tune_rounded, color: Colors.amberAccent),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Add Quick Settings Tile',
                style: TextStyle(color: Colors.white),
              ),
            ),
          ],
        ),
        content: const Text(
          '1. Swipe down twice from the top of your screen to open Quick Settings.\n\n'
          '2. Tap the Edit (pencil) icon and drag "Quick Capture" into your active tiles.',
          style: TextStyle(color: Colors.white70, height: 1.4),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Got It'),
          ),
        ],
      ),
    );
  }

  Future<void> _handlePinShortcut(StealthCaptureAction action) async {
    final labelController = TextEditingController(
      text: action.defaultShortcutLabel,
    );
    const discreetPresets = ['Notes', 'Flash', 'Memo'];

    final chosenLabel = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey.shade900,
        title: Text(
          'Pin ${action.label}',
          style: const TextStyle(color: Colors.white),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Choose a home-screen label (or pick a discreet name):',
              style: TextStyle(color: Colors.grey.shade300, fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: labelController,
              maxLength: 24,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                labelText: 'Shortcut Label',
                labelStyle: TextStyle(color: Colors.grey.shade400),
                filled: true,
                fillColor: Colors.grey.shade800,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ActionChip(
                  label: Text(action.defaultShortcutLabel),
                  onPressed: () =>
                      labelController.text = action.defaultShortcutLabel,
                ),
                for (final preset in discreetPresets)
                  ActionChip(
                    label: Text(preset),
                    onPressed: () => labelController.text = preset,
                  ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.push_pin_rounded, size: 18),
            label: const Text('Add to Home Screen'),
            onPressed: () => Navigator.pop(ctx, labelController.text.trim()),
          ),
        ],
      ),
    );
    labelController.dispose();

    if (chosenLabel == null) return;
    final effectiveLabel = chosenLabel.isEmpty
        ? action.defaultShortcutLabel
        : chosenLabel;

    final ok = widget.onPinShortcutOverride != null
        ? await widget.onPinShortcutOverride!(action.wireValue, effectiveLabel)
        : await NotificationService.instance.pinStealthShortcut(
            mode: action.wireValue,
            label: effectiveLabel,
          );

    if (!mounted) return;
    _showSnack(
      ok
          ? 'Requested "$effectiveLabel" shortcut on home screen'
          : 'Your launcher does not support pinned shortcuts',
    );
  }

  Future<void> _handleTestTrigger() async {
    final mode = _state.config.tileMode;
    if (mode == StealthCaptureAction.photo && !_state.hasCameraPermission) {
      await _requestCameraPermission();
      if (!_state.hasCameraPermission) return;
    } else if (mode == StealthCaptureAction.video &&
        (!_state.hasCameraPermission || !_state.hasAudioPermission)) {
      if (!_state.hasCameraPermission) await _requestCameraPermission();
      if (!_state.hasAudioPermission) await _requestAudioPermission();
      if (!_state.hasCameraPermission || !_state.hasAudioPermission) return;
    } else if (mode == StealthCaptureAction.audio &&
        !_state.hasAudioPermission) {
      await _requestAudioPermission();
      if (!_state.hasAudioPermission) return;
    }

    final ok = widget.onTestTriggerOverride != null
        ? await widget.onTestTriggerOverride!(mode.wireValue)
        : await NotificationService.instance.triggerStealthTest(mode.wireValue);
    _showSnack(
      ok
          ? 'Triggered ${mode.label} test'
          : 'Could not start ${mode.label} (camera/mic busy or permission missing)',
    );
  }

  IconData _actionIcon(StealthCaptureAction action) {
    switch (action) {
      case StealthCaptureAction.photo:
        return Icons.photo_camera_rounded;
      case StealthCaptureAction.video:
        return Icons.videocam_rounded;
      case StealthCaptureAction.audio:
        return Icons.mic_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = _state.config;
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Quick-Access Stealth Triggers',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.deepPurple.shade800,
        elevation: 0,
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
            ? const Center(
                child: CircularProgressIndicator(
                  color: Colors.deepPurpleAccent,
                ),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _buildReadinessCard(),
                  const SizedBox(height: 14),
                  _buildQuickSettingsTileCard(config),
                  const SizedBox(height: 14),
                  _buildShortcutsCard(),
                  const SizedBox(height: 14),
                  _buildVolumeTriggerCard(config),
                  const SizedBox(height: 14),
                  _buildFeedbackAndTestCard(config),
                  const SizedBox(height: 24),
                ],
              ),
      ),
    );
  }

  Widget _buildReadinessCard() {
    return _sectionCard(
      icon: Icons.verified_user_rounded,
      iconColor: Colors.tealAccent,
      title: 'Trigger Readiness',
      subtitle: 'Silent triggers run directly without opening the app',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _statusPill(
            icon: Icons.photo_camera_rounded,
            label: _state.hasCameraPermission
                ? 'Camera Ready'
                : 'Grant Camera',
            ready: _state.hasCameraPermission,
            onTap: _state.hasCameraPermission ? null : _requestCameraPermission,
          ),
          _statusPill(
            icon: Icons.mic_rounded,
            label: _state.hasAudioPermission ? 'Mic Ready' : 'Grant Mic',
            ready: _state.hasAudioPermission,
            onTap: _state.hasAudioPermission ? null : _requestAudioPermission,
          ),
          _statusPill(
            icon: Icons.accessibility_new_rounded,
            label: _state.accessibilityEnabled
                ? 'Volume Listener Active'
                : 'Accessibility Off',
            ready: _state.accessibilityEnabled,
            onTap: _openAccessibilitySettings,
          ),
        ],
      ),
    );
  }

  Widget _statusPill({
    required IconData icon,
    required String label,
    required bool ready,
    VoidCallback? onTap,
  }) {
    final color = ready ? Colors.greenAccent : Colors.amberAccent;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: 0.5)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickSettingsTileCard(StealthTriggerConfig config) {
    return _sectionCard(
      icon: Icons.grid_view_rounded,
      iconColor: Colors.amberAccent,
      title: 'Android Quick Settings Tile',
      subtitle: 'Tap once from the notification shade to start, tap again to stop',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: StealthCaptureAction.values.map((action) {
              final selected = config.tileMode == action;
              return ChoiceChip(
                avatar: Icon(
                  _actionIcon(action),
                  size: 16,
                  color: selected ? Colors.white : Colors.grey.shade400,
                ),
                label: Text(action.shortLabel),
                selected: selected,
                showCheckmark: false,
                selectedColor: Colors.deepPurpleAccent,
                backgroundColor: Colors.grey.shade900,
                labelStyle: TextStyle(
                  color: selected ? Colors.white : Colors.white70,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
                side: BorderSide(
                  color: selected
                      ? Colors.deepPurpleAccent
                      : Colors.grey.shade700,
                ),
                onSelected: (_) {
                  _updateConfig(config.copyWith(tileMode: action));
                },
              );
            }).toList(),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _handleAddQuickSettingsTile,
            icon: const Icon(Icons.add_box_rounded),
            label: Text(
              _state.supportsOneTapTileAdd
                  ? 'Add Tile to Quick Settings'
                  : 'How to Add Tile to Quick Settings',
            ),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.deepPurpleAccent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildShortcutsCard() {
    return _sectionCard(
      icon: Icons.push_pin_rounded,
      iconColor: Colors.cyanAccent,
      title: 'Home-Screen & App-Icon Shortcuts',
      subtitle: 'Pin 1-tap icons with optional discreet labels (e.g. Notes, Flash)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final action in StealthCaptureAction.values) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.grey.shade900.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(_actionIcon(action), color: Colors.cyanAccent, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          action.label,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                          ),
                        ),
                        Text(
                          action.description,
                          style: TextStyle(
                            color: Colors.grey.shade400,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: () => _handlePinShortcut(action),
                    icon: const Icon(Icons.push_pin_outlined, size: 16),
                    label: const Text('Pin'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.cyanAccent,
                      side: BorderSide(
                        color: Colors.cyanAccent.withValues(alpha: 0.5),
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            'Tip: Long-pressing the SilentSave app icon also shows Quick Photo, Video, and Audio shortcuts.',
            style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildVolumeTriggerCard(StealthTriggerConfig config) {
    return _sectionCard(
      icon: Icons.volume_down_rounded,
      iconColor: Colors.deepPurpleAccent,
      title: 'Hardware Volume-Button Shortcut',
      subtitle: 'Trigger stealth capture with a quick volume-key sequence',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Enable Volume-Button Shortcut',
              style: TextStyle(color: Colors.white, fontSize: 15),
            ),
            subtitle: Text(
              'Works from any app or lock screen while the screen is awake. Normal volume presses continue to work.',
              style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
            ),
            value: config.volumeEnabled,
            activeThumbColor: Colors.tealAccent,
            onChanged: (enabled) {
              _updateConfig(config.copyWith(volumeEnabled: enabled));
            },
          ),
          if (config.volumeEnabled) ...[
            if (!_state.accessibilityEnabled) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.amber.shade900.withValues(alpha: 0.28),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Colors.amberAccent.withValues(alpha: 0.6),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(
                          Icons.warning_amber_rounded,
                          color: Colors.amberAccent,
                          size: 20,
                        ),
                        SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Accessibility Service Required',
                            style: TextStyle(
                              color: Colors.amberAccent,
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Enable "SilentSave Auto Call & Volume Trigger" in Android Accessibility Settings so volume button patterns are detected.',
                      style: TextStyle(
                        color: Colors.grey.shade200,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: _openAccessibilitySettings,
                      icon: const Icon(Icons.accessibility_new, size: 18),
                      label: const Text('Enable Accessibility'),
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.amberAccent,
                        foregroundColor: Colors.black,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            const Text(
              'Capture Action',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: StealthCaptureAction.values.map((action) {
                final selected = config.volumeAction == action;
                return ChoiceChip(
                  avatar: Icon(
                    _actionIcon(action),
                    size: 16,
                    color: selected ? Colors.white : Colors.grey.shade400,
                  ),
                  label: Text(action.shortLabel),
                  selected: selected,
                  showCheckmark: false,
                  selectedColor: Colors.teal.shade700,
                  backgroundColor: Colors.grey.shade900,
                  labelStyle: TextStyle(
                    color: selected ? Colors.white : Colors.white70,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                  side: BorderSide(
                    color: selected ? Colors.tealAccent : Colors.grey.shade700,
                  ),
                  onSelected: (_) {
                    _updateConfig(config.copyWith(volumeAction: action));
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            const Text(
              'Button Pattern',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            for (final pattern in VolumeTriggerPattern.values) ...[
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  _updateConfig(config.copyWith(volumePattern: pattern));
                },
                child: Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: config.volumePattern == pattern
                        ? Colors.deepPurple.shade900.withValues(alpha: 0.45)
                        : Colors.grey.shade900.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: config.volumePattern == pattern
                          ? Colors.deepPurpleAccent
                          : Colors.grey.shade800,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        config.volumePattern == pattern
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        color: config.volumePattern == pattern
                            ? Colors.deepPurpleAccent
                            : Colors.grey.shade500,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              pattern.label,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                            Text(
                              pattern.description,
                              style: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildFeedbackAndTestCard(StealthTriggerConfig config) {
    return _sectionCard(
      icon: Icons.vibration_rounded,
      iconColor: Colors.purpleAccent,
      title: 'Feedback & Quick Test',
      subtitle: 'Discreet haptic confirmation without screen popups',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Subtle Haptic Confirmation',
              style: TextStyle(color: Colors.white, fontSize: 15),
            ),
            subtitle: Text(
              'Short vibrate on start, double vibrate when saved or stopped',
              style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
            ),
            value: config.hapticEnabled,
            activeThumbColor: Colors.deepPurpleAccent,
            onChanged: (enabled) {
              _updateConfig(config.copyWith(hapticEnabled: enabled));
            },
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _handleTestTrigger,
            icon: Icon(_actionIcon(config.tileMode)),
            label: Text('Test Quick Capture Now (${config.tileMode.shortLabel})'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.amberAccent,
              side: BorderSide(
                color: Colors.amberAccent.withValues(alpha: 0.6),
              ),
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionCard({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    return Material(
      color: Colors.grey.shade800.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Colors.grey.shade800),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: iconColor, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        subtitle,
                        style: TextStyle(
                          color: Colors.grey.shade400,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}
