import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/models/media_hub_item.dart';
import 'package:silentsave/models/message_model.dart';
import 'package:silentsave/screens/media_hub_screen.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  group('media_hub_item unit tests', () {
    test('classifyMediaPath classifies all media types and handles empty', () {
      expect(classifyMediaPath(null), isNull);
      expect(classifyMediaPath('   '), isNull);

      for (final ext in ['jpg', 'jpeg', 'png', 'webp', 'heic']) {
        expect(
          classifyMediaPath('/data/media/IMG_001.$ext'),
          MediaHubCategory.photos,
          reason: 'Expected $ext to classify as photos',
        );
      }
      for (final ext in ['mp4', 'mkv', 'mov', '3gp']) {
        expect(
          classifyMediaPath('/data/media/VID_001.$ext'),
          MediaHubCategory.videos,
          reason: 'Expected $ext to classify as videos',
        );
      }
      for (final ext in ['opus', 'ogg', 'm4a', 'mp3', 'wav']) {
        expect(
          classifyMediaPath('/data/media/PTT_001.$ext'),
          MediaHubCategory.voiceNotes,
          reason: 'Expected $ext to classify as voiceNotes',
        );
      }
      for (final ext in ['pdf', 'docx', 'xlsx', 'csv', 'zip']) {
        expect(
          classifyMediaPath('/data/media/report.$ext'),
          MediaHubCategory.documents,
          reason: 'Expected $ext to classify as documents',
        );
      }
    });

    test('extractUrlsFromText handles schemes, www, punctuation, parens, and dedup', () {
      expect(extractUrlsFromText('Just a normal message without links.'), isEmpty);

      final urls = extractUrlsFromText(
        'Check https://example.com/a. Also visit www.flutter.dev/docs, '
        'http://test.org/path?x=1&y=2! Duplicate: HTTPS://example.com/a '
        'and Wiki: https://en.wikipedia.org/wiki/Dart_(programming_language).',
      );
      expect(urls, [
        'https://example.com/a',
        'www.flutter.dev/docs',
        'http://test.org/path?x=1&y=2',
        'https://en.wikipedia.org/wiki/Dart_(programming_language)',
      ]);

      expect(normalizeUrl('www.flutter.dev/docs'), 'https://www.flutter.dev/docs');
      expect(extractDomain('https://www.YouTube.com/watch?v=123'), 'youtube.com');
    });

    test('filterMediaHubItems and countByCategory filter accurately', () {
      final now = DateTime.now();
      final todayMsg = DateTime(now.year, now.month, now.day, 10, 30);
      final oldMsg = todayMsg.subtract(const Duration(days: 10));

      final items = buildMediaHubItems(
        resolveFileSizes: false,
        mediaMessages: [
          MessageModel(
            id: 1,
            sender: 'Alice',
            senderName: 'Alice',
            message: '📷 Photo',
            app: 'com.whatsapp',
            timestamp: todayMsg,
            isSaved: true,
            mediaPath: '/tmp/sunset.jpg',
          ),
          MessageModel(
            id: 2,
            sender: 'Bob',
            senderName: 'Bob',
            message: '📄 Report',
            app: 'com.instagram.android',
            timestamp: oldMsg,
            isSaved: false,
            mediaPath: '/tmp/q4_report.pdf',
          ),
        ],
        linkMessages: [
          MessageModel(
            id: 3,
            sender: 'Alice',
            senderName: 'Alice',
            message: 'Watch https://youtu.be/abc123',
            app: 'com.whatsapp',
            timestamp: todayMsg.add(const Duration(minutes: 5)),
            isSaved: false,
          ),
        ],
      );

      final counts = countByCategory(items);
      expect(counts[MediaHubCategory.all], 3);
      expect(counts[MediaHubCategory.photos], 1);
      expect(counts[MediaHubCategory.documents], 1);
      expect(counts[MediaHubCategory.links], 1);
      expect(counts[MediaHubCategory.videos], 0);

      expect(
        filterMediaHubItems(items, query: 'q4_report').map((e) => e.message.id),
        [2],
      );
      expect(
        filterMediaHubItems(items, query: 'youtu.be').map((e) => e.message.id),
        [3],
      );
      expect(
        filterMediaHubItems(items, appFilter: 'instagram').map((e) => e.message.id),
        [2],
      );
      expect(
        filterMediaHubItems(items, savedOnly: true).map((e) => e.message.id),
        [1],
      );
      expect(
        filterMediaHubItems(
          items,
          startDate: todayMsg,
          endDate: todayMsg,
        ).map((e) => e.message.id),
        [3, 1],
      );
    });

    test('retention countdown formats days/hours/minutes, urgency, and saved state', () {
      final now = DateTime(2026, 12, 11, 16, 0);

      MediaHubItem makeItem(DateTime ts, {bool isSaved = false}) => MediaHubItem(
        message: MessageModel(
          sender: 'Alice',
          message: 'Photo',
          app: 'com.whatsapp',
          timestamp: ts,
          isSaved: isSaved,
          mediaPath: '/tmp/a.jpg',
        ),
        category: MediaHubCategory.photos,
        mediaPath: '/tmp/a.jpg',
        fileName: 'a.jpg',
        fileExtension: 'jpg',
      );

      final saved = makeItem(now.subtract(const Duration(days: 14)), isSaved: true);
      expect(saved.retentionTimeLeft(now: now), isNull);
      expect(saved.isExpiringSoon(now: now), isFalse);
      expect(saved.isExpiringUrgent(now: now), isFalse);
      expect(saved.formatRetentionLeft(now: now), 'Saved (kept)');
      expect(saved.formatRetentionLeft(now: now, compact: true), 'Saved');

      // 4 days, 6 hours left
      final fourDaysSixHours = makeItem(
        now.subtract(const Duration(days: 10, hours: 18)),
      );
      expect(fourDaysSixHours.isExpiringSoon(now: now), isFalse);
      expect(fourDaysSixHours.formatRetentionLeft(now: now), '4d 6h left');
      expect(fourDaysSixHours.formatRetentionLeft(now: now, compact: true), '4d 6h');

      // 2 days, 5 hours left (< 72h -> soon, not urgent)
      final twoDaysFiveHours = makeItem(
        now.subtract(const Duration(days: 12, hours: 19)),
      );
      expect(twoDaysFiveHours.isExpiringSoon(now: now), isTrue);
      expect(twoDaysFiveHours.isExpiringUrgent(now: now), isFalse);
      expect(twoDaysFiveHours.formatRetentionLeft(now: now), '2d 5h left');

      // 10 hours, 25 minutes left (< 24h -> urgent)
      final tenHours = makeItem(
        now.subtract(const Duration(days: 14, hours: 13, minutes: 35)),
      );
      expect(tenHours.isExpiringSoon(now: now), isTrue);
      expect(tenHours.isExpiringUrgent(now: now), isTrue);
      expect(tenHours.formatRetentionLeft(now: now), '10h 25m left');

      // 20 minutes left
      final twentyMins = makeItem(
        now.subtract(const Duration(days: 14, hours: 23, minutes: 40)),
      );
      expect(twentyMins.formatRetentionLeft(now: now), '20m left');

      // Expired
      final expired = makeItem(now.subtract(const Duration(days: 16)));
      expect(expired.retentionTimeLeft(now: now), Duration.zero);
      expect(expired.formatRetentionLeft(now: now), 'Expiring soon');
    });
  });

  group('DatabaseHelper global media & link queries', () {
    setUp(() async {
      final db = await DatabaseHelper.instance.database;
      await db.delete('messages');
    });

    test('getAllMediaMessages, getAllLinkCandidateMessages, and getGlobalMediaCount', () async {
      final db = await DatabaseHelper.instance.database;
      final now = DateTime.now();
      final t1 = now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
      final t2 = now.subtract(const Duration(hours: 1)).millisecondsSinceEpoch;
      final t3 = now.subtract(const Duration(days: 5)).millisecondsSinceEpoch;

      Future<void> addRow({
        required String sender,
        required String msg,
        required String app,
        required int ts,
        int isDeleted = 0,
        String? mediaPath,
      }) async {
        await db.insert('messages', {
          'sender': sender,
          'message': msg,
          'app': app,
          'timestamp': ts,
          'isDeleted': isDeleted,
          'isRead': 0,
          'senderName': sender,
          'isGroupChat': 0,
          'avatarPath': null,
          'mediaPath': mediaPath,
          'isSaved': 0,
        });
      }

      await addRow(
        sender: 'Alice',
        msg: 'Photo',
        app: 'com.whatsapp',
        ts: t1,
        mediaPath: '/tmp/a.jpg',
      );
      await addRow(
        sender: 'Bob',
        msg: 'Video',
        app: 'com.instagram.android',
        ts: t2,
        mediaPath: '/tmp/b.mp4',
      );
      // Duplicate media row should be collapsed
      await addRow(
        sender: 'Bob',
        msg: 'Video',
        app: 'com.instagram.android',
        ts: t2,
        mediaPath: '/tmp/b.mp4',
      );
      // Soft-deleted media must be excluded
      await addRow(
        sender: 'Carol',
        msg: 'Deleted doc',
        app: 'com.whatsapp',
        ts: t2,
        isDeleted: 1,
        mediaPath: '/tmp/deleted.pdf',
      );
      // Link rows
      await addRow(
        sender: 'Alice',
        msg: 'Read https://dart.dev/guides',
        app: 'com.whatsapp',
        ts: t2,
      );
      await addRow(
        sender: 'Dan',
        msg: 'Visit www.pub.dev/packages',
        app: 'com.instagram.android',
        ts: t3,
      );
      await addRow(
        sender: 'Dan',
        msg: 'Deleted https://ignored.example.com',
        app: 'com.whatsapp',
        ts: t2,
        isDeleted: 1,
      );

      final allMedia = await DatabaseHelper.instance.getAllMediaMessages();
      expect(allMedia.length, 2);
      expect(allMedia.first.mediaPath, '/tmp/b.mp4');
      expect(allMedia.last.mediaPath, '/tmp/a.jpg');

      final waMedia = await DatabaseHelper.instance.getAllMediaMessages(
        appFilter: 'whatsapp',
      );
      expect(waMedia.length, 1);
      expect(waMedia.first.sender, 'Alice');

      final mediaCount = await DatabaseHelper.instance.getGlobalMediaCount();
      expect(mediaCount, 2);

      final allLinks = await DatabaseHelper.instance.getAllLinkCandidateMessages();
      expect(allLinks.length, 2);
      expect(allLinks.first.sender, 'Alice');
      expect(allLinks.last.sender, 'Dan');

      final recentLinks = await DatabaseHelper.instance.getAllLinkCandidateMessages(
        startMs: now.subtract(const Duration(days: 1)).millisecondsSinceEpoch,
      );
      expect(recentLinks.length, 1);
      expect(recentLinks.first.sender, 'Alice');
    });
  });

  group('MediaHubScreen widget tests', () {
    List<MediaHubItem> createSampleItems() {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day, 11, 0);
      final oldDate = today.subtract(const Duration(days: 12));

      return buildMediaHubItems(
        resolveFileSizes: false,
        mediaMessages: [
          MessageModel(
            id: 10,
            sender: 'Alice',
            senderName: 'Alice',
            message: '📷 Photo',
            app: 'com.whatsapp',
            timestamp: today,
            isSaved: true,
            mediaPath: '/nonexistent/vacation.jpg',
          ),
          MessageModel(
            id: 11,
            sender: 'Bob',
            senderName: 'Bob',
            message: '🎥 Video',
            app: 'com.instagram.android',
            timestamp: today.subtract(const Duration(minutes: 10)),
            mediaPath: '/nonexistent/clip.mp4',
          ),
          MessageModel(
            id: 12,
            sender: 'Carol',
            senderName: 'Carol',
            message: '🎤 Voice message',
            app: 'com.whatsapp',
            timestamp: today.subtract(const Duration(minutes: 20)),
            mediaPath: '/nonexistent/note.opus',
          ),
          MessageModel(
            id: 13,
            sender: 'Dave',
            senderName: 'Dave',
            message: '📄 Document',
            app: 'com.whatsapp',
            timestamp: oldDate,
            mediaPath: '/nonexistent/invoice_2026.pdf',
          ),
        ],
        linkMessages: [
          MessageModel(
            id: 14,
            sender: 'Eve',
            senderName: 'Eve',
            message: 'Check out https://flutter.dev/docs for updates',
            app: 'com.instagram.android',
            timestamp: today.subtract(const Duration(minutes: 5)),
          ),
        ],
      );
    }

    testWidgets('renders without overflow on 360x800 and filters across tabs', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: MediaHubScreen(loadItemsOverride: () async => createSampleItems()),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Media & Links Hub'), findsOneWidget);
      expect(find.text('All (5)'), findsOneWidget);
      expect(find.text('Photos (1)'), findsOneWidget);
      expect(find.text('Videos (1)'), findsOneWidget);
      expect(find.text('Voice Notes (1)'), findsOneWidget);
      expect(find.text('Documents (1)'), findsOneWidget);
      expect(find.text('Links (1)'), findsOneWidget);
      expect(find.text('Saved (kept)'), findsOneWidget);
      expect(find.textContaining('d '), findsWidgets);

      // Search filtering updates tab counts
      await tester.enterText(find.byType(TextField), 'invoice');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(find.text('All (1)'), findsOneWidget);
      expect(find.text('Documents (1)'), findsOneWidget);
      expect(find.text('Links (0)'), findsOneWidget);

      // Switch to Documents tab and verify PDF filename, badge & retention countdown
      await tester.ensureVisible(find.text('Documents (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Documents (1)'));
      await tester.pumpAndSettle();
      expect(find.text('invoice_2026.pdf'), findsOneWidget);
      expect(find.text('PDF'), findsOneWidget);
      expect(find.textContaining('left'), findsOneWidget);

      // Reset filters, verify Photos grid compact badge, and switch to Links tab
      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Photos (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Photos (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Saved'), findsWidgets);

      await tester.ensureVisible(find.text('Links (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Links (1)'));
      await tester.pumpAndSettle();
      expect(find.text('flutter.dev'), findsOneWidget);
      expect(find.text('https://flutter.dev/docs'), findsOneWidget);
      expect(find.textContaining('left'), findsOneWidget);

      // Apply Today preset filter -> old invoice is excluded
      await tester.ensureVisible(find.text('Today').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Today').first);
      await tester.pumpAndSettle();
      expect(find.text('All (4)'), findsOneWidget);
      expect(find.text('Documents (0)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
