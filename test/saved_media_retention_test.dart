import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:silentsave/services/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    final db = await DatabaseHelper.instance.database;
    await db.delete('messages');
    await db.delete('media_attachments');
  });

  test(
    'setMessageSaved copies audio into saved_media so original expiry deletion does not affect playback',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp(
        'silentsave_saved_media_',
      );
      addTearDown(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });

      final mediaDir = Directory(p.join(tempRoot.path, 'media'));
      await mediaDir.create(recursive: true);
      final origAudio = File(
        p.join(mediaDir.path, 'wa_msgmedia_Kashish_1234.opus'),
      );
      await origAudio.writeAsBytes([1, 2, 3, 4, 5]);

      final db = await DatabaseHelper.instance.database;
      final oldTs = DateTime.now()
          .subtract(const Duration(days: 20))
          .millisecondsSinceEpoch;

      final msgId = await db.insert('messages', {
        'sender': 'Kashish (DSU-AI)',
        'message': '🎤 Voice message (0:04)',
        'app': 'com.whatsapp',
        'timestamp': oldTs,
        'isDeleted': 0,
        'isRead': 1,
        'senderName': 'Kashish (DSU-AI)',
        'isGroupChat': 0,
        'mediaPath': origAudio.path,
        'isSaved': 0,
      });

      await db.insert('media_attachments', {
        'notification_id': msgId,
        'media_type': 'audio',
        'file_path': origAudio.path,
        'original_uri': 'content://wa/audio/1',
        'sender_name': 'Kashish (DSU-AI)',
        'captured_at': oldTs,
        'matched': 1,
      });

      await DatabaseHelper.instance.setMessageSaved(msgId, true);

      final rows = await db.query('messages', where: 'id = ?', whereArgs: [msgId]);
      final savedPath = rows.first['mediaPath'] as String?;
      expect(savedPath, isNotNull);
      expect(p.basename(p.dirname(savedPath!)), 'saved_media');
      expect(File(savedPath).existsSync(), isTrue);

      // Even if the original cache copy is deleted after 15 days, the saved copy remains.
      await origAudio.delete();
      expect(File(savedPath).existsSync(), isTrue);
      expect(await File(savedPath).readAsBytes(), [1, 2, 3, 4, 5]);
    },
  );

  test(
    'setMessageSaved recovers mediaPath from a ±2s sibling duplicate when missing on saved row',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp(
        'silentsave_saved_sibling_',
      );
      addTearDown(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });

      final mediaDir = Directory(p.join(tempRoot.path, 'media_attachments'));
      await mediaDir.create(recursive: true);
      final origAudio = File(p.join(mediaDir.path, 'PTT-20261024.opus'));
      await origAudio.writeAsBytes([9, 8, 7, 6]);

      final db = await DatabaseHelper.instance.database;
      final ts = DateTime.now()
          .subtract(const Duration(days: 20))
          .millisecondsSinceEpoch;

      // Unsaved sibling holds the mediaPath, saved row initially had null mediaPath.
      await db.insert('messages', {
        'sender': 'Kashish (DSU-AI)',
        'message': '🎤 Voice message (0:04)',
        'app': 'com.whatsapp',
        'timestamp': ts,
        'isDeleted': 0,
        'isRead': 1,
        'senderName': 'Kashish (DSU-AI)',
        'isGroupChat': 0,
        'mediaPath': origAudio.path,
        'isSaved': 0,
      });
      final savedRowId = await db.insert('messages', {
        'sender': 'Kashish (DSU-AI)',
        'message': 'encrypted_cipher_stub==',
        'app': 'com.whatsapp',
        'timestamp': ts,
        'isDeleted': 0,
        'isRead': 1,
        'senderName': 'Kashish (DSU-AI)',
        'isGroupChat': 0,
        'mediaPath': null,
        'isSaved': 0,
      });

      await DatabaseHelper.instance.setMessageSaved(savedRowId, true);

      final rows = await db.query(
        'messages',
        where: 'id = ?',
        whereArgs: [savedRowId],
      );
      final preservedPath = rows.first['mediaPath'] as String?;
      expect(preservedPath, isNotNull);
      expect(p.basename(p.dirname(preservedPath!)), 'saved_media');
      expect(File(preservedPath).existsSync(), isTrue);
    },
  );

  test(
    'cleanup routines and deleteOldMessages never unlink or delete isSaved=1 audio media',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp(
        'silentsave_saved_cleanup_',
      );
      addTearDown(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });

      final savedDir = Directory(p.join(tempRoot.path, 'saved_media'));
      await savedDir.create(recursive: true);
      final audioFile = File(p.join(savedDir.path, '1_voice.opus'));
      await audioFile.writeAsBytes([10, 20, 30]);

      final db = await DatabaseHelper.instance.database;
      final twentyDaysAgo = DateTime.now()
          .subtract(const Duration(days: 20))
          .millisecondsSinceEpoch;
      final twentyTwoDaysAgo = DateTime.now()
          .subtract(const Duration(days: 22))
          .millisecondsSinceEpoch;

      final savedId = await db.insert('messages', {
        'sender': 'Kashish (DSU-AI)',
        'message': '🎤 Voice message (0:04)',
        'app': 'com.whatsapp',
        'timestamp': twentyDaysAgo,
        'isDeleted': 0,
        'isRead': 1,
        'senderName': 'Kashish (DSU-AI)',
        'isGroupChat': 0,
        'mediaPath': audioFile.path,
        'isSaved': 1,
      });

      // Simulate an unsaved duplicate pointing to the same file and an attachment
      // row with a >3 minute delta + matched = 0.
      await db.insert('messages', {
        'sender': 'Kashish (DSU-AI)',
        'message': '🎤 Voice message (0:04)',
        'app': 'com.whatsapp',
        'timestamp': twentyDaysAgo + 500,
        'isDeleted': 0,
        'isRead': 0,
        'senderName': 'Kashish (DSU-AI)',
        'isGroupChat': 0,
        'mediaPath': audioFile.path,
        'isSaved': 0,
      });

      await db.insert('media_attachments', {
        'notification_id': savedId,
        'media_type': 'audio',
        'file_path': audioFile.path,
        'original_uri': 'content://wa/audio/saved',
        'sender_name': 'Other Person',
        'captured_at': twentyTwoDaysAgo,
        'matched': 0,
      });

      await DatabaseHelper.instance.cleanupCorruptedMediaLinks(db);
      await DatabaseHelper.instance.cleanOrphanedUnmatchedAttachments();
      await DatabaseHelper.instance.deleteOldMessages();

      final surviving = await db.query(
        'messages',
        where: 'id = ?',
        whereArgs: [savedId],
      );
      expect(surviving.length, 1);
      expect(surviving.first['isSaved'], 1);
      expect(surviving.first['mediaPath'], audioFile.path);
      expect(audioFile.existsSync(), isTrue);
    },
  );
}
