import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:silentsave/models/stealth_trigger_config.dart';
import 'package:silentsave/screens/stealth_triggers_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('StealthTriggerConfig unit tests', () {
    test('defaults, SharedPreferences round-trip, and settingsSummary', () async {
      SharedPreferences.setMockInitialValues({});
      final defaults = await StealthTriggerConfig.load();

      expect(defaults.tileMode, StealthCaptureAction.photo);
      expect(defaults.volumeEnabled, isFalse);
      expect(defaults.volumeAction, StealthCaptureAction.photo);
      expect(defaults.volumePattern, VolumeTriggerPattern.tripleVolDown);
      expect(defaults.hapticEnabled, isTrue);
      expect(
        defaults.settingsSummary,
        'QS Tile: Photo • Shortcuts & Volume trigger',
      );

      final updated = defaults.copyWith(
        tileMode: StealthCaptureAction.video,
        volumeEnabled: true,
        volumeAction: StealthCaptureAction.audio,
        volumePattern: VolumeTriggerPattern.upDownUp,
        hapticEnabled: false,
      );
      await updated.save();

      final reloaded = await StealthTriggerConfig.load();
      expect(reloaded.tileMode, StealthCaptureAction.video);
      expect(reloaded.volumeEnabled, isTrue);
      expect(reloaded.volumeAction, StealthCaptureAction.audio);
      expect(reloaded.volumePattern, VolumeTriggerPattern.upDownUp);
      expect(reloaded.hapticEnabled, isFalse);
      expect(
        reloaded.settingsSummary,
        'QS Tile: Video • Volume: Vol+  Vol−  Vol+ (Audio)',
      );

      expect(StealthCaptureAction.fromWire('invalid'), StealthCaptureAction.photo);
      expect(
        VolumeTriggerPattern.fromWire('invalid'),
        VolumeTriggerPattern.tripleVolDown,
      );
    });
  });

  group('StealthTriggersScreen widget tests', () {
    testWidgets(
      'renders cleanly at 360x800 with 1.2x text scale and handles all interactions',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        StealthTriggerConfig? savedConfig;
        String? pinnedMode;
        String? pinnedLabel;
        var addTileCalls = 0;

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.2)),
            child: MaterialApp(
              theme: ThemeData.dark(useMaterial3: true),
              home: StealthTriggersScreen(
                loadStateOverride: () async => const StealthTriggerViewState(
                  config: StealthTriggerConfig(),
                  hasCameraPermission: true,
                  hasAudioPermission: true,
                  accessibilityEnabled: false,
                  supportsOneTapTileAdd: true,
                  supportsPinShortcut: true,
                ),
                onSaveConfigOverride: (cfg) async {
                  savedConfig = cfg;
                },
                onAddTileOverride: () async {
                  addTileCalls++;
                  return 'added';
                },
                onPinShortcutOverride: (mode, label) async {
                  pinnedMode = mode;
                  pinnedLabel = label;
                  return true;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Quick-Access Stealth Triggers'), findsOneWidget);
        expect(find.text('Camera Ready'), findsOneWidget);
        expect(find.text('Mic Ready'), findsOneWidget);

        // Select Video mode for QS Tile
        await tester.ensureVisible(find.text('Video').first);
        await tester.tap(find.text('Video').first);
        await tester.pumpAndSettle();
        expect(savedConfig?.tileMode, StealthCaptureAction.video);

        // Tap Add Tile to Quick Settings
        await tester.ensureVisible(find.text('Add Tile to Quick Settings'));
        await tester.tap(find.text('Add Tile to Quick Settings'));
        await tester.pumpAndSettle();
        expect(addTileCalls, 1);
        expect(
          find.text('Quick Capture tile added to Quick Settings'),
          findsOneWidget,
        );

        // Pin Quick Photo with discreet custom preset label "Notes"
        await tester.ensureVisible(find.text('Pin').first);
        await tester.tap(find.text('Pin').first);
        await tester.pumpAndSettle();
        expect(find.text('Pin Quick Photo'), findsOneWidget);

        await tester.tap(find.text('Notes'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add to Home Screen'));
        await tester.pumpAndSettle();

        expect(pinnedMode, 'photo');
        expect(pinnedLabel, 'Notes');

        // Enable Volume-Button Shortcut -> reveals Accessibility warning banner
        final volumeSwitch = find.widgetWithText(
          SwitchListTile,
          'Enable Volume-Button Shortcut',
        );
        await tester.scrollUntilVisible(volumeSwitch, 200);
        await tester.pumpAndSettle();
        await tester.tap(volumeSwitch);
        await tester.pumpAndSettle();

        expect(savedConfig?.volumeEnabled, isTrue);
        expect(find.text('Accessibility Service Required'), findsOneWidget);
        expect(find.text('Enable Accessibility'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
