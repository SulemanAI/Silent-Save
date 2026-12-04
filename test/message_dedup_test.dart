import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:silentsave/models/message_model.dart';
import 'package:silentsave/services/database_helper.dart';
import 'package:silentsave/services/encryption_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  const storageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final Map<String, String> secureStore = <String, String>{};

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

    await EncryptionService.instance.enableEncryption(true);
  });

  tearDownAll(() async {
    await EncryptionService.instance.enableEncryption(false);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, null);
  });

  setUp(() async {
    await EncryptionService.instance.enableEncryption(true);
    final db = await DatabaseHelper.instance.database;
    await db.delete('messages');
    await db.delete('media_attachments');
  });

  test(
    'insertMessage upgrades existing native plaintext row in-place when encryption is enabled',
    () async {
      final db = await DatabaseHelper.instance.database;
      final ts = DateTime(2026, 11, 5, 12, 5).millisecondsSinceEpoch;

      // Simulate native Kotlin inserting plaintext row first.
      final nativeId = await db.insert('messages', {
        'sender': '+92 333 3689202',
        'message': 'ok',
        'app': 'com.whatsapp',
        'timestamp': ts,
        'isDeleted': 0,
        'isRead': 0,
        'senderName': '+92 333 3689202',
        'isGroupChat': 0,
        'avatarPath': null,
        'mediaPath': null,
        'isSaved': 0,
      });
      expect(nativeId, greaterThan(0));

      // Now Flutter attempts to insert the same message with encryption enabled.
      final res = await DatabaseHelper.instance.insertMessage(
        MessageModel(
          sender: '+92 333 3689202',
          message: 'ok',
          app: 'com.whatsapp',
          timestamp: DateTime.fromMillisecondsSinceEpoch(ts + 500),
          senderName: '+92 333 3689202',
        ),
      );
      expect(res, -1);

      final stats = await DatabaseHelper.instance.getChatStatsSummary(
        '+92 333 3689202',
      );
      expect(stats['total'], 1);

      final rows = await db.query('messages', where: 'id = ?', whereArgs: [nativeId]);
      expect(rows.length, 1);
      final decrypted = await EncryptionService.instance.decrypt(
        rows.first['message'] as String,
      );
      expect(decrypted, 'ok');
    },
  );

  test(
    'insertMessages batch upgrades native plaintext rows in-place and merges mediaPath',
    () async {
      final db = await DatabaseHelper.instance.database;
      final ts = DateTime(2026, 11, 5, 12, 10).millisecondsSinceEpoch;

      final nativeId = await db.insert('messages', {
        'sender': 'Alice',
        'message': 'Photo',
        'app': 'com.whatsapp',
        'timestamp': ts,
        'isDeleted': 0,
        'isRead': 0,
        'senderName': 'Alice',
        'isGroupChat': 0,
        'avatarPath': null,
        'mediaPath': null,
        'isSaved': 0,
      });

      final inserted = await DatabaseHelper.instance.insertMessages([
        MessageModel(
          sender: 'Alice',
          message: 'Photo',
          app: 'com.whatsapp',
          timestamp: DateTime.fromMillisecondsSinceEpoch(ts + 200),
          senderName: 'Alice',
          mediaPath: '/tmp/photo.jpg',
        ),
      ]);
      expect(inserted, 0);

      final stats = await DatabaseHelper.instance.getChatStatsSummary('Alice');
      expect(stats['total'], 1);

      final rows = await db.query('messages', where: 'id = ?', whereArgs: [nativeId]);
      expect(rows.first['mediaPath'], '/tmp/photo.jpg');
    },
  );

  test(
    'removeDuplicateMessages collapses plaintext+encrypted pairs while keeping distinct messages',
    () async {
      final db = await DatabaseHelper.instance.database;
      const chat = '+92 333 3689202';
      final ts1 = DateTime(2026, 11, 5, 12, 5).millisecondsSinceEpoch;
      final ts2 = DateTime(2026, 12, 1, 16, 17).millisecondsSinceEpoch;
      final ts3 = DateTime(2026, 12, 1, 16, 18).millisecondsSinceEpoch;

      final messages = [
        ('ok', ts1),
        ('AOA', ts2),
        ('suleman tutor card a gua hai', ts3 - 10000),
        ('next class ma muj sa le lama', ts3),
        ('next class ma muj sa le lana', ts3),
      ];

      int? droppedNativeId;
      for (final (text, ts) in messages) {
        final plainId = await db.insert('messages', {
          'sender': chat,
          'message': text,
          'app': 'com.whatsapp',
          'timestamp': ts,
          'isDeleted': 0,
          'isRead': 0,
          'senderName': chat,
          'isGroupChat': 0,
          'avatarPath': null,
          'mediaPath': null,
          'isSaved': 0,
        });
        droppedNativeId ??= plainId;

        final enc = await EncryptionService.instance.encrypt(text);
        await db.insert('messages', {
          'sender': chat,
          'message': enc,
          'app': 'com.whatsapp',
          'timestamp': ts,
          'isDeleted': 0,
          'isRead': 1,
          'senderName': chat,
          'isGroupChat': 0,
          'avatarPath': null,
          'mediaPath': plainId == droppedNativeId ? '/tmp/voice.opus' : null,
          'isSaved': 1,
        });
      }

      // Attach a media_attachments row referencing the dropped plaintext row id.
      await db.insert('media_attachments', {
        'notification_id': droppedNativeId,
        'media_type': 'audio',
        'file_path': '/tmp/voice.opus',
        'original_uri': 'content://media/1',
        'sender_name': chat,
        'captured_at': ts1,
        'matched': 1,
      });

      final removed = await DatabaseHelper.instance.removeDuplicateMessages();
      expect(removed, 5);

      final stats = await DatabaseHelper.instance.getChatStatsSummary(chat);
      expect(stats['total'], 5);

      // Verify media_attachments was repointed to the surviving kept row.
      final survivingRows = await db.query(
        'messages',
        where: 'sender = ? AND isDeleted = 0',
        whereArgs: [chat],
        orderBy: 'timestamp ASC',
      );
      expect(survivingRows.length, 5);

      final mediaRows = await db.query('media_attachments');
      expect(mediaRows.length, 1);
      expect(
        survivingRows.any((r) => r['id'] == mediaRows.first['notification_id']),
        isTrue,
      );
    },
  );

  test(
    'encryptNativeMessageInPlace merges and deletes duplicate repost within +-2s',
    () async {
      final db = await DatabaseHelper.instance.database;
      final ts = DateTime(2026, 12, 1, 17, 0).millisecondsSinceEpoch;
      final encrypted = await EncryptionService.instance.encrypt('Hello again');

      final keptId = await db.insert('messages', {
        'sender': 'Bob',
        'message': encrypted,
        'app': 'com.whatsapp',
        'timestamp': ts,
        'isDeleted': 0,
        'isRead': 0,
        'senderName': 'Bob',
        'isGroupChat': 0,
        'avatarPath': null,
        'mediaPath': null,
        'isSaved': 0,
      });

      final repostNativeId = await db.insert('messages', {
        'sender': 'Bob',
        'message': 'Hello again',
        'app': 'com.whatsapp',
        'timestamp': ts + 800,
        'isDeleted': 0,
        'isRead': 0,
        'senderName': 'Bob',
        'isGroupChat': 0,
        'avatarPath': null,
        'mediaPath': '/tmp/repost.jpg',
        'isSaved': 0,
      });

      await DatabaseHelper.instance.encryptNativeMessageInPlace(
        repostNativeId,
        'Hello again',
        mediaPath: '/tmp/repost.jpg',
      );

      final stats = await DatabaseHelper.instance.getChatStatsSummary('Bob');
      expect(stats['total'], 1);

      final rows = await db.query('messages', where: 'sender = ?', whereArgs: ['Bob']);
      expect(rows.length, 1);
      expect(rows.first['id'], keptId);
      expect(rows.first['mediaPath'], '/tmp/repost.jpg');
    },
  );
}
