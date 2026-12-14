import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:silentsave/services/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

    tempDir = Directory.systemTemp.createTempSync('silentsave_native_first_');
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

  test(
    'DatabaseHelper opens existing native-created DB (user_version=0) without losing messages',
    () async {
      final dbPath = p.join(tempDir.path, 'silentsave.db');

      // Simulate NativeDatabaseHelper opening silentsave.db first with user_version=0
      final nativeDb = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(),
      );
      await nativeDb.execute('''
        CREATE TABLE IF NOT EXISTS messages (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          sender TEXT NOT NULL,
          message TEXT NOT NULL,
          app TEXT NOT NULL,
          timestamp INTEGER NOT NULL,
          isDeleted INTEGER DEFAULT 0,
          isRead INTEGER DEFAULT 0,
          senderName TEXT,
          isGroupChat INTEGER DEFAULT 0,
          avatarPath TEXT,
          mediaPath TEXT,
          isSaved INTEGER DEFAULT 0
        )
      ''');
      await nativeDb.execute('''
        CREATE INDEX IF NOT EXISTS idx_dedup
        ON messages(sender, app, message, timestamp)
      ''');
      await nativeDb.execute('''
        CREATE INDEX IF NOT EXISTS idx_sender
        ON messages(sender)
      ''');
      await nativeDb.execute('''
        CREATE INDEX IF NOT EXISTS idx_conversations_base
        ON messages(sender, app, isDeleted, timestamp)
      ''');
      await nativeDb.execute('''
        CREATE INDEX IF NOT EXISTS idx_conversations_unread
        ON messages(sender, app, isDeleted, isRead)
      ''');
      await nativeDb.execute('''
        CREATE TABLE IF NOT EXISTS media_attachments (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          notification_id INTEGER,
          candidate_notification_ids TEXT,
          media_type TEXT NOT NULL,
          file_path TEXT NOT NULL,
          original_uri TEXT NOT NULL,
          sender_name TEXT,
          captured_at INTEGER NOT NULL,
          matched INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await nativeDb.execute('''
        CREATE TABLE IF NOT EXISTS call_recordings (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          media_store_id INTEGER,
          media_uri TEXT NOT NULL,
          file_path TEXT,
          display_name TEXT NOT NULL,
          mode TEXT NOT NULL,
          audio_source TEXT NOT NULL,
          mime_type TEXT NOT NULL,
          duration_ms INTEGER NOT NULL DEFAULT 0,
          size_bytes INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          is_partial INTEGER NOT NULL DEFAULT 0,
          backup_synced INTEGER NOT NULL DEFAULT 0,
          note TEXT,
          is_trashed INTEGER NOT NULL DEFAULT 0,
          trashed_at INTEGER
        )
      ''');

      await nativeDb.insert('messages', {
        'sender': 'Sunny',
        'message': '..',
        'app': 'com.whatsapp',
        'timestamp': 1796386722000,
        'senderName': 'Sunny',
        'isGroupChat': 0,
        'isSaved': 0,
        'isDeleted': 0,
        'isRead': 0,
      });

      final preVersion = await nativeDb.rawQuery('PRAGMA user_version');
      expect(preVersion.first.values.first, 0);
      await nativeDb.close();

      // Now open via Flutter's DatabaseHelper singleton (mirrors app open)
      final flutterDb = await DatabaseHelper.instance.database;
      expect(flutterDb.isOpen, isTrue);

      final postVersion = await flutterDb.rawQuery('PRAGMA user_version');
      expect(postVersion.first.values.first, 13);

      final msgColsInfo = await flutterDb.rawQuery('PRAGMA table_info(messages)');
      final msgColNames = msgColsInfo.map((r) => r['name']).toSet();
      expect(msgColNames, contains('isOutgoing'));

      final notifHistoryTable = await flutterDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='notification_history'",
      );
      expect(notifHistoryTable.length, 1);

      final colsInfo =
          await flutterDb.rawQuery('PRAGMA table_info(notification_history)');
      final colNames = colsInfo.map((r) => r['name']).toSet();
      expect(
        colNames,
        containsAll(<String>['app_icon_path', 'avatar_path', 'picture_path']),
      );

      final conversations = await DatabaseHelper.instance.getConversations();
      expect(conversations.any((c) => c['sender'] == 'Sunny'), isTrue);

      final messages = await DatabaseHelper.instance.getMessagesBySender('Sunny');
      expect(messages.length, 1);
      expect(messages.first.message, '..');
      expect(messages.first.app, 'com.whatsapp');
    },
  );
}
