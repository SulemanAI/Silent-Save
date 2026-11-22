import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:silentsave/services/encryption_service.dart';
import 'package:silentsave/utils/text_sanitizer.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    final db = await DatabaseHelper.instance.database;
    await db.delete('messages');
    await db.delete('media_attachments');
    await db.delete('call_recordings');
  });

  group('DatabaseHelper getDashboardStats', () {
    test('returns zeroed buckets and empty topContacts on empty db', () async {
      final stats = await DatabaseHelper.instance.getDashboardStats(days: 7);

      final summary = stats['summary'] as Map<String, int>;
      expect(summary['totalMessages'], 0);
      expect(summary['unreadMessages'], 0);
      expect(summary['totalContacts'], 0);
      expect(summary['mediaMessages'], 0);
      expect(summary['whatsappCount'], 0);
      expect(summary['instagramCount'], 0);

      final perDay = stats['messagesPerDay'] as List<Map<String, dynamic>>;
      expect(perDay.length, 7);
      expect(perDay.every((b) => b['total'] == 0), isTrue);

      final topContacts = stats['topContacts'] as List<Map<String, dynamic>>;
      expect(topContacts, isEmpty);

      final hourly = stats['hourlyDistribution'] as List<int>;
      expect(hourly.length, 24);
      expect(hourly.every((h) => h == 0), isTrue);
    });

    test('aggregates summary, messagesPerDay, topContacts, and appFilter', () async {
      final db = await DatabaseHelper.instance.database;
      final now = DateTime.now();
      final todayNoon = DateTime(now.year, now.month, now.day, 12, 0).millisecondsSinceEpoch;
      final yesterdayNoon = DateTime(now.year, now.month, now.day, 14, 0)
          .subtract(const Duration(days: 1))
          .millisecondsSinceEpoch;
      final oldMsg = DateTime(now.year, now.month, now.day, 9, 0)
          .subtract(const Duration(days: 20))
          .millisecondsSinceEpoch;

      Future<void> addMsg({
        required String sender,
        required String msg,
        required String app,
        required int ts,
        int isRead = 0,
        int isDeleted = 0,
        String? mediaPath,
      }) async {
        await db.insert('messages', {
          'sender': sender,
          'message': msg,
          'app': app,
          'timestamp': ts,
          'isDeleted': isDeleted,
          'isRead': isRead,
          'senderName': sender,
          'isGroupChat': 0,
          'avatarPath': null,
          'mediaPath': mediaPath,
          'isSaved': 0,
        });
      }

      // Alice: 3 active WA messages (2 today, 1 yesterday; 1 with media, 1 read)
      await addMsg(sender: 'Alice', msg: 'Hi', app: 'com.whatsapp', ts: todayNoon);
      await addMsg(
        sender: 'Alice',
        msg: 'Photo',
        app: 'com.whatsapp',
        ts: todayNoon + 1000,
        mediaPath: '/tmp/pic.jpg',
        isRead: 1,
      );
      await addMsg(sender: 'Alice', msg: 'Yesterday', app: 'com.whatsapp', ts: yesterdayNoon);
      // Soft-deleted message must be ignored everywhere
      await addMsg(
        sender: 'Alice',
        msg: 'Deleted',
        app: 'com.whatsapp',
        ts: todayNoon + 2000,
        isDeleted: 1,
      );

      // Bob: 1 Instagram message 20 days ago (excluded from 7-day chart, included in all-time summary & topContacts)
      await addMsg(
        sender: 'Bob',
        msg: 'IG DM',
        app: 'com.instagram.android',
        ts: oldMsg,
      );

      final allStats = await DatabaseHelper.instance.getDashboardStats(days: 7);
      final summary = allStats['summary'] as Map<String, int>;
      expect(summary['totalMessages'], 4);
      expect(summary['unreadMessages'], 3);
      expect(summary['totalContacts'], 2);
      expect(summary['mediaMessages'], 1);
      expect(summary['whatsappCount'], 3);
      expect(summary['instagramCount'], 1);

      final perDay = allStats['messagesPerDay'] as List<Map<String, dynamic>>;
      expect(perDay.length, 7);
      // Last bucket = today (2 messages), second-to-last = yesterday (1 message)
      expect(perDay.last['total'], 2);
      expect(perDay.last['whatsapp'], 2);
      expect(perDay[perDay.length - 2]['total'], 1);

      final topContacts = allStats['topContacts'] as List<Map<String, dynamic>>;
      expect(topContacts.length, 2);
      expect(topContacts[0]['sender'], 'Alice');
      expect(topContacts[0]['messageCount'], 3);
      expect(topContacts[0]['mediaCount'], 1);
      expect(topContacts[1]['sender'], 'Bob');
      expect(topContacts[1]['messageCount'], 1);

      final hourly = allStats['hourlyDistribution'] as List<int>;
      expect(hourly[12], 2);
      expect(hourly[14], 1);
      expect(hourly[9], 1);

      // Verify Instagram filter excludes WhatsApp
      final igStats = await DatabaseHelper.instance.getDashboardStats(
        days: 30,
        appFilter: 'instagram',
      );
      final igSummary = igStats['summary'] as Map<String, int>;
      expect(igSummary['totalMessages'], 1);
      expect(igSummary['totalContacts'], 1);
      expect(igSummary['whatsappCount'], 0);
      expect(igSummary['instagramCount'], 1);

      final igTop = igStats['topContacts'] as List<Map<String, dynamic>>;
      expect(igTop.length, 1);
      expect(igTop.first['sender'], 'Bob');
    });

    test('EncryptionService decrypt returns plain non-block-aligned strings safely', () async {
      // 28 chars -> 21 bytes, 24 chars no padding -> 18 bytes (neither is a 16-byte multiple)
      const samples = [
        '1234567890123456789012345678',
        'abcdefghijklmnopqrstuvwx',
        'SomePlainText12345678901',
      ];
      for (final sample in samples) {
        final result = await EncryptionService.instance.decrypt(sample);
        expect(result, sample);
      }
    });

    test('isValidImageFile validates image magic bytes and rejects corrupt files', () async {
      final tmpDir = await Directory.systemTemp.createTemp('silentsave_img_test');
      try {
        final emptyFile = File('${tmpDir.path}/empty.png')..writeAsBytesSync([]);
        final fakeFile = File('${tmpDir.path}/fake.jpg')
          ..writeAsStringSync('Not really an image file at all');
        final validPng = File('${tmpDir.path}/valid.png')
          ..writeAsBytesSync([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
          ]);
        final validJpg = File('${tmpDir.path}/valid.jpg')
          ..writeAsBytesSync([
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46,
            0x49, 0x46, 0x00, 0x01, 0x01, 0x01,
          ]);

        expect(isValidImageFile(null), isFalse);
        expect(isValidImageFile('${tmpDir.path}/missing.png'), isFalse);
        expect(isValidImageFile(emptyFile.path), isFalse);
        expect(isValidImageFile(fakeFile.path), isFalse);
        expect(isValidImageFile(validPng.path), isTrue);
        expect(isValidImageFile(validJpg.path), isTrue);
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });
  });
}
