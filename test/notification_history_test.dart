import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:silentsave/models/notification_history_item.dart';
import 'package:silentsave/screens/notification_history_screen.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const List<int> _kSamplePngBytes = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
];

File _writePngFile(Directory dir, String name) {
  final file = File(p.join(dir.path, name));
  file.writeAsBytesSync(_kSamplePngBytes, flush: true);
  return file;
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  const storageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final Map<String, String> secureStore = <String, String>{};
  late Directory tempDir;

  setUpAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      switch (call.method) {
        case 'read':
          return secureStore[args['key'] as String?];
        case 'write':
          final k = args['key'] as String?;
          final v = args['value'] as String?;
          if (k != null && v != null) secureStore[k] = v;
          return null;
        case 'delete':
          secureStore.remove(args['key'] as String?);
          return null;
        case 'deleteAll':
          secureStore.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(secureStore);
        case 'containsKey':
          return secureStore.containsKey(args['key'] as String?);
        default:
          return null;
      }
    });

    SharedPreferences.setMockInitialValues({
      'all_notifications_history_enabled': true,
    });
    tempDir = Directory.systemTemp.createTempSync('silentsave_notif_history_');
    await databaseFactory.setDatabasesPath(tempDir.path);
  });

  tearDownAll(() async {
    try {
      await DatabaseHelper.instance.close();
    } catch (_) {}
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, null);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  setUp(() async {
    await DatabaseHelper.instance.clearNotificationHistory();
  });

  test(
    'DatabaseHelper 24h notification history prunes >24h entries & media files, deduplicates/merges late pictures, filters, and deletes cleanly',
    () async {
      final now = DateTime.now();
      final old25h = now.subtract(const Duration(hours: 25));
      final recent2h = now.subtract(const Duration(hours: 2));
      final recent10m = now.subtract(const Duration(minutes: 10));

      final sharedGmailIcon = _writePngFile(tempDir, 'gmail_icon.png');
      final sharedYtIcon = _writePngFile(tempDir, 'yt_icon.png');
      final expiredAvatar = _writePngFile(tempDir, 'expired_av.png');
      final expiredPicture = _writePngFile(tempDir, 'expired_pic.png');
      final gmailAvatar = _writePngFile(tempDir, 'gmail_av.png');
      final gmailPicture = _writePngFile(tempDir, 'gmail_pic.png');
      final ytAvatar = _writePngFile(tempDir, 'yt_av.png');
      final ytPicture = _writePngFile(tempDir, 'yt_pic.png');

      final db = DatabaseHelper.instance;
      await db.insertNotificationHistory(
        NotificationHistoryItem(
          packageName: 'com.google.android.gm',
          appName: 'Gmail',
          title: 'Expired Mail',
          text: 'Should be pruned',
          timestamp: old25h,
          appIconPath: sharedGmailIcon.path,
          avatarPath: expiredAvatar.path,
          picturePath: expiredPicture.path,
        ),
      );
      final idGmail = await db.insertNotificationHistory(
        NotificationHistoryItem(
          packageName: 'com.google.android.gm',
          appName: 'Gmail',
          title: 'Invoice #104',
          text: 'Payment confirmed for October',
          timestamp: recent2h,
          appIconPath: sharedGmailIcon.path,
          avatarPath: gmailAvatar.path,
        ),
      );
      await db.insertNotificationHistory(
        NotificationHistoryItem(
          packageName: 'com.google.android.youtube',
          appName: 'YouTube',
          title: 'New upload',
          text: 'Check out the latest episode',
          timestamp: recent10m,
          appIconPath: sharedYtIcon.path,
          avatarPath: ytAvatar.path,
          picturePath: ytPicture.path,
        ),
      );

      // Same notification within ±5s should deduplicate and merge late picturePath
      final dupId = await db.insertNotificationHistory(
        NotificationHistoryItem(
          packageName: 'com.google.android.gm',
          appName: 'Gmail',
          title: 'Invoice #104',
          text: 'Payment confirmed for October',
          timestamp: recent2h.add(const Duration(seconds: 2)),
          appIconPath: sharedGmailIcon.path,
          picturePath: gmailPicture.path,
        ),
      );
      expect(dupId, idGmail);

      // Prunes 25h old row (+ its avatar/picture files, keeping shared appIcon), orders newest-first
      final allRecent = await db.getNotificationHistory24h(now: now);
      expect(allRecent.length, 2);
      expect(allRecent.first.appName, 'YouTube');
      expect(allRecent.last.appName, 'Gmail');
      expect(allRecent.last.appIconPath, sharedGmailIcon.path);
      expect(allRecent.last.avatarPath, gmailAvatar.path);
      expect(allRecent.last.picturePath, gmailPicture.path);
      expect(expiredAvatar.existsSync(), isFalse);
      expect(expiredPicture.existsSync(), isFalse);
      expect(sharedGmailIcon.existsSync(), isTrue);

      // Per-app summary includes appIconPath
      final apps = await db.getNotificationHistoryApps24h(now: now);
      expect(apps.length, 2);
      expect(
        apps.firstWhere((a) => a['packageName'] == 'com.google.android.gm')['appIconPath'],
        sharedGmailIcon.path,
      );
      expect(await db.getNotificationHistoryCount24h(now: now), 2);

      // Filter by packageName
      final gmailOnly = await db.getNotificationHistory24h(
        packageName: 'com.google.android.gm',
        now: now,
      );
      expect(gmailOnly.length, 1);
      expect(gmailOnly.first.title, 'Invoice #104');

      // Search query match
      final searched = await db.getNotificationHistory24h(
        searchQuery: 'invoice',
        now: now,
      );
      expect(searched.length, 1);
      expect(searched.first.packageName, 'com.google.android.gm');

      // Single delete removes item's avatar/picture files, preserves shared appIcon
      await db.deleteNotificationHistoryItem(idGmail);
      expect(await db.getNotificationHistoryCount24h(now: now), 1);
      expect(gmailAvatar.existsSync(), isFalse);
      expect(gmailPicture.existsSync(), isFalse);
      expect(sharedGmailIcon.existsSync(), isTrue);

      // Clear all removes remaining media files while preserving shared appIcon
      await db.clearNotificationHistory();
      expect(await db.getNotificationHistoryCount24h(now: now), 0);
      expect(ytAvatar.existsSync(), isFalse);
      expect(ytPicture.existsSync(), isFalse);
      expect(sharedYtIcon.existsSync(), isTrue);
    },
  );

  testWidgets(
    'NotificationHistoryScreen enforces lock, unlocks via override, renders app icons/avatars/pictures, filters, opens detail sheet, and has zero overflow at 360dp / 1.3x',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 744));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final capturedErrors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        capturedErrors.add(details);
        oldOnError?.call(details);
      };
      addTearDown(() {
        FlutterError.onError = oldOnError;
      });

      final ytIcon = _writePngFile(tempDir, 'w_yt_icon.png');
      final ytAvatar = _writePngFile(tempDir, 'w_yt_av.png');
      final ytPicture = _writePngFile(tempDir, 'w_yt_pic.png');

      await tester.runAsync(() async {
        final now = DateTime.now();
        await DatabaseHelper.instance.insertNotificationHistory(
          NotificationHistoryItem(
            packageName: 'com.google.android.gm',
            appName: 'Gmail',
            title: 'Bank Alert',
            text: 'Your statement for this month is ready to review in full.',
            timestamp: now.subtract(const Duration(minutes: 15)),
          ),
        );
        await DatabaseHelper.instance.insertNotificationHistory(
          NotificationHistoryItem(
            packageName: 'com.google.android.youtube',
            appName: 'YouTube',
            title: 'Flutter Dev',
            text: 'New live stream started',
            timestamp: now.subtract(const Duration(minutes: 5)),
            appIconPath: ytIcon.path,
            avatarPath: ytAvatar.path,
            picturePath: ytPicture.path,
          ),
        );
      });

      Future<void> waitForCondition(bool Function() predicate) async {
        for (int i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump();
          if (predicate()) break;
        }
      }

      var allowUnlock = false;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 744),
              textScaler: TextScaler.linear(1.3),
            ),
            child: NotificationHistoryScreen(
              authenticateOverride: () async => allowUnlock,
            ),
          ),
        ),
      );
      await tester.pump();
      await waitForCondition(() => find.text('Unlock').evaluate().isNotEmpty);

      // Initially locked
      expect(capturedErrors, isEmpty);
      expect(find.text('24h Notification History Locked'), findsOneWidget);
      expect(find.text('Bank Alert'), findsNothing);

      // Unlock via biometric override
      allowUnlock = true;
      await tester.tap(find.text('Unlock'));
      await waitForCondition(
        () =>
            find.text('Bank Alert').evaluate().isNotEmpty &&
            find.text('Flutter Dev').evaluate().isNotEmpty,
      );

      expect(capturedErrors, isEmpty);
      expect(find.text('Bank Alert'), findsOneWidget);
      expect(find.text('Flutter Dev'), findsOneWidget);
      // App icon + avatar + badge + picture preview Image widgets render
      expect(find.byType(Image), findsWidgets);

      // Filter by Gmail chip
      await tester.tap(find.text('Gmail (1)'));
      await waitForCondition(
        () =>
            find.text('Bank Alert').evaluate().isNotEmpty &&
            find.text('Flutter Dev').evaluate().isEmpty,
      );
      expect(capturedErrors, isEmpty);
      expect(find.text('Bank Alert'), findsOneWidget);
      expect(find.text('Flutter Dev'), findsNothing);

      // Search query filter
      await tester.tap(find.text('All (2)'));
      await waitForCondition(() => find.text('Flutter Dev').evaluate().isNotEmpty);
      await tester.enterText(find.byType(TextField), 'stream');
      await tester.pump(const Duration(milliseconds: 350));
      await waitForCondition(() => find.text('Bank Alert').evaluate().isEmpty);
      expect(capturedErrors, isEmpty);
      expect(find.text('Flutter Dev'), findsOneWidget);
      expect(find.text('Bank Alert'), findsNothing);

      // Open detail sheet (renders avatar badge + picture preview without overflow)
      await tester.tap(find.text('Flutter Dev'));
      await tester.pumpAndSettle();
      expect(capturedErrors, isEmpty);
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('com.google.android.youtube'), findsOneWidget);
      expect(find.byType(Image), findsWidgets);
    },
  );
}
