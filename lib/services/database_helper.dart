import 'dart:io';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:flutter/foundation.dart';
import '../models/message_model.dart';
import '../models/notification_history_item.dart';
import '../utils/text_sanitizer.dart';
import 'encryption_service.dart';

class DatabaseHelper {
  static final DatabaseHelper instance = DatabaseHelper._init();
  static Database? _database;
  static Future<Database>? _initFuture;
  final EncryptionService _encryptionService = EncryptionService.instance;

  // Guard: prevent cleanupCorruptedMediaLinks from running concurrently.
  // The cleanup holds a multi-UPDATE transaction and if called simultaneously
  // from startup + HomeScreen + native service it causes DB lock errors.
  bool _cleanupRunning = false;
  bool _callRecordingsExtraColsChecked = false;
  DateTime? _lastCleanupRun;
  static const _cleanupMinInterval = Duration(minutes: 5);

  DatabaseHelper._init();

  Future<Database> get database async {
    if (_database != null && _database!.isOpen) return _database!;
    _initFuture ??= _initDB('silentsave.db')
        .then((db) {
          _database = db;
          return db;
        })
        .whenComplete(() {
          _initFuture = null;
        });
    return _initFuture!;
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    final db = await openDatabase(
      path,
      version: 13, // v13: added isOutgoing to messages for Ghost Reply
      onConfigure: (db) async {
        // Set busy_timeout FIRST so that any concurrent native writes wait up to 15s instead of aborting
        await db.rawQuery('PRAGMA busy_timeout = 15000;');
        // WAL must be set next to ensure Write-Ahead Logging is maintained
        await db.rawQuery('PRAGMA journal_mode = WAL;');
        // NORMAL is safe with WAL: reduces fsync pressure during burst writes.
        await db.rawQuery('PRAGMA synchronous = NORMAL;');
        // Auto-checkpoint every 200 pages to keep WAL file from growing unbounded.
        await db.rawQuery('PRAGMA wal_autocheckpoint = 200;');
      },
      onCreate: _createDB,
      onUpgrade: _onUpgrade,
    );

    // Safety net: ensure avatarPath column exists regardless of migration state.
    // This handles edge cases where the DB version was bumped but the ALTER failed.
    await _ensureColumns(db);
    // Safety net: ensure call_recordings table exists even if NativeDatabaseHelper opened DB first at v9
    await _createCallRecordingsTable(db);
    // Safety net: ensure notification_history table and v12 columns exist
    await _createNotificationHistoryTable(db);
    await _ensureNotificationHistoryColumns(db);
    try {
      await _removeDuplicateMessages(db);
    } catch (e) {
      debugPrint('[DatabaseHelper] _removeDuplicateMessages skipped: $e');
    }
    // Do NOT call cleanupCorruptedMediaLinks here — the native NativeDatabaseHelper
    // also runs it on every service start. Running it during DB init while the
    // native side is actively writing causes immediate DB lock errors.
    // The cleanup is called lazily from HomeScreen with the run-once guard.

    return db;
  }

  String _normalizedMemberName(String? senderName, String sender) {
    final trimmedName = senderName?.trim();
    if (trimmedName != null && trimmedName.isNotEmpty) {
      return trimmedName;
    }
    return sender.trim();
  }

  /// Public wrapper to clean up duplicate message rows in SQLite.
  Future<int> removeDuplicateMessages() async {
    final db = await database;
    return _removeDuplicateMessages(db);
  }

  /// Finds an existing non-deleted message within ±2 seconds matching
  /// `(sender, app, memberName)` and plaintext content (even when one row is
  /// plaintext and the other is AES-encrypted).
  Future<Map<String, Object?>?> _findDuplicateMessageRow(
    DatabaseExecutor db, {
    required String sender,
    required String app,
    required String memberName,
    required String plainText,
    required String encryptedMessage,
    required bool isEncrypted,
    required int timestampMs,
    int? excludeId,
  }) async {
    final cleanSender = sender.trim();
    final cleanPlain = plainText.trim();
    const dedupWindowMs = 2000;

    final where = excludeId != null
        ? 'sender = ? AND app = ? AND isDeleted = 0 AND id != ? AND timestamp BETWEEN ? AND ?'
        : 'sender = ? AND app = ? AND isDeleted = 0 AND timestamp BETWEEN ? AND ?';
    final whereArgs = <Object?>[
      cleanSender,
      app,
      if (excludeId != null) excludeId,
      timestampMs - dedupWindowMs,
      timestampMs + dedupWindowMs,
    ];

    final candidates = await db.query(
      'messages',
      columns: [
        'id',
        'sender',
        'senderName',
        'message',
        'timestamp',
        'mediaPath',
        'avatarPath',
        'isSaved',
        'isRead',
      ],
      where: where,
      whereArgs: whereArgs,
      orderBy: 'id ASC',
    );

    if (candidates.isEmpty) return null;

    if (isEncrypted) {
      await _encryptionService.initializeEncryption();
    }

    for (final row in candidates) {
      final rowMember = _normalizedMemberName(
        row['senderName'] as String?,
        row['sender'] as String? ?? cleanSender,
      );
      if (rowMember != memberName) continue;

      final rawMsg = (row['message'] as String? ?? '');
      if (rawMsg == encryptedMessage || rawMsg.trim() == cleanPlain) {
        return row;
      }
      if (isEncrypted) {
        final decrypted = (await _encryptionService.decrypt(rawMsg)).trim();
        if (decrypted == cleanPlain) {
          return row;
        }
      }
    }
    return null;
  }

  /// Merges missing media/avatar/flags (and encrypted text if needed) onto an
  /// existing matched row.
  Future<void> _mergeIntoExistingRow(
    DatabaseExecutor db, {
    required Map<String, Object?> existing,
    required String? newMediaPath,
    required String? newAvatarPath,
    String? encryptedMessage,
    int isSaved = 0,
    int isRead = 0,
  }) async {
    final updates = <String, Object?>{};
    final existingMedia = existing['mediaPath'] as String?;
    if ((existingMedia == null || existingMedia.isEmpty) &&
        newMediaPath != null &&
        newMediaPath.isNotEmpty) {
      updates['mediaPath'] = newMediaPath;
    }
    final existingAvatar = existing['avatarPath'] as String?;
    if ((existingAvatar == null || existingAvatar.isEmpty) &&
        newAvatarPath != null &&
        newAvatarPath.isNotEmpty) {
      updates['avatarPath'] = newAvatarPath;
    }
    final existingSaved = (existing['isSaved'] as num?)?.toInt() ?? 0;
    if (isSaved > existingSaved) {
      updates['isSaved'] = isSaved;
    }
    final existingRead = (existing['isRead'] as num?)?.toInt() ?? 0;
    if (isRead > existingRead) {
      updates['isRead'] = isRead;
    }
    if (encryptedMessage != null && existing['message'] != encryptedMessage) {
      updates['message'] = encryptedMessage;
    }

    if (updates.isNotEmpty) {
      await db.update(
        'messages',
        updates,
        where: 'id = ?',
        whereArgs: [existing['id']],
      );
    }
  }

  Future<int> _removeDuplicateMessages(Database db) async {
    final rows = await db.rawQuery('''
      SELECT id, sender, app,
             COALESCE(NULLIF(TRIM(senderName), ''), TRIM(sender)) AS memberName,
             message, timestamp, mediaPath, avatarPath, isSaved, isRead
      FROM messages
      WHERE isDeleted = 0
      ORDER BY sender ASC, app ASC, memberName ASC, timestamp ASC, id ASC
    ''');

    if (rows.length < 2) return 0;

    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    if (isEncrypted) {
      await _encryptionService.initializeEncryption();
    }

    final window = <_DedupEntry>[];
    final dirtyKeeps = <int, _DedupEntry>{};
    final dropIds = <int>[];
    final repointMediaIds = <int, int>{}; // dropId -> keepId

    String currentGroupKey = '';

    Future<String> getPlainTrimmed(_DedupEntry entry) async {
      if (entry.plainTrimmed != null) return entry.plainTrimmed!;
      if (!isEncrypted) {
        entry.plainTrimmed = entry.rawMessage.trim();
      } else {
        entry.plainTrimmed =
            (await _encryptionService.decrypt(entry.rawMessage)).trim();
      }
      return entry.plainTrimmed!;
    }

    for (final row in rows) {
      final id = (row['id'] as num).toInt();
      final sender = (row['sender'] as String? ?? '');
      final app = (row['app'] as String? ?? '');
      final memberName = (row['memberName'] as String? ?? '').trim();
      final groupKey = '$sender\u0000$app\u0000$memberName';
      final ts = (row['timestamp'] as num).toInt();

      if (groupKey != currentGroupKey) {
        window.clear();
        currentGroupKey = groupKey;
      } else {
        while (window.isNotEmpty && (ts - window.first.timestamp) > 2000) {
          window.removeAt(0);
        }
      }

      final current = _DedupEntry(
        id: id,
        rawMessage: row['message'] as String? ?? '',
        timestamp: ts,
        mediaPath: row['mediaPath'] as String?,
        avatarPath: row['avatarPath'] as String?,
        isSaved: (row['isSaved'] as num?)?.toInt() ?? 0,
        isRead: (row['isRead'] as num?)?.toInt() ?? 0,
      );

      if (window.isEmpty) {
        window.add(current);
        continue;
      }

      final currentPlain = await getPlainTrimmed(current);
      int matchIdx = -1;
      for (int i = 0; i < window.length; i++) {
        final candidatePlain = await getPlainTrimmed(window[i]);
        if (candidatePlain == currentPlain) {
          matchIdx = i;
          break;
        }
      }

      if (matchIdx == -1) {
        window.add(current);
        continue;
      }

      final existing = window[matchIdx];
      bool preferCurrent = false;
      if (isEncrypted) {
        final existingEncrypted =
            existing.rawMessage.trim() != existing.plainTrimmed;
        final currentEncrypted =
            current.rawMessage.trim() != current.plainTrimmed;
        if (!existingEncrypted && currentEncrypted) {
          preferCurrent = true;
        }
      }

      final keep = preferCurrent ? current : existing;
      final drop = preferCurrent ? existing : current;

      if (preferCurrent) {
        window[matchIdx] = keep;
        dirtyKeeps.remove(drop.id);
        // Repoint any earlier dropped rows that pointed to the previous keeper.
        for (final entry in repointMediaIds.entries.toList()) {
          if (entry.value == drop.id) {
            repointMediaIds[entry.key] = keep.id;
          }
        }
      }

      bool changed = false;
      if ((keep.mediaPath == null || keep.mediaPath!.isEmpty) &&
          drop.mediaPath != null &&
          drop.mediaPath!.isNotEmpty) {
        keep.mediaPath = drop.mediaPath;
        changed = true;
      }
      if ((keep.avatarPath == null || keep.avatarPath!.isEmpty) &&
          drop.avatarPath != null &&
          drop.avatarPath!.isNotEmpty) {
        keep.avatarPath = drop.avatarPath;
        changed = true;
      }
      if (drop.isSaved > keep.isSaved) {
        keep.isSaved = drop.isSaved;
        changed = true;
      }
      if (drop.isRead > keep.isRead) {
        keep.isRead = drop.isRead;
        changed = true;
      }
      if (changed || preferCurrent) {
        dirtyKeeps[keep.id] = keep;
      }

      dropIds.add(drop.id);
      repointMediaIds[drop.id] = keep.id;
    }

    if (dropIds.isEmpty) return 0;

    // Pre-fetch referenced notification_ids so we only touch media_attachments
    // when a dropped message actually owns attachments.
    final mediaRefRows = await db.rawQuery(
      'SELECT DISTINCT notification_id FROM media_attachments WHERE notification_id IS NOT NULL',
    );
    final mediaRefIds = mediaRefRows
        .map((r) => (r['notification_id'] as num?)?.toInt())
        .whereType<int>()
        .toSet();

    if (dirtyKeeps.isNotEmpty) {
      await db.transaction((txn) async {
        for (final keep in dirtyKeeps.values) {
          await txn.update(
            'messages',
            {
              'mediaPath': keep.mediaPath,
              'avatarPath': keep.avatarPath,
              'isSaved': keep.isSaved,
              'isRead': keep.isRead,
            },
            where: 'id = ?',
            whereArgs: [keep.id],
          );
        }
      });
    }

    const chunkSize = 500;
    for (int i = 0; i < dropIds.length; i += chunkSize) {
      final end = (i + chunkSize < dropIds.length) ? i + chunkSize : dropIds.length;
      final chunk = dropIds.sublist(i, end);
      await db.transaction((txn) async {
        for (final dropId in chunk) {
          if (mediaRefIds.contains(dropId)) {
            final keepId = repointMediaIds[dropId];
            if (keepId != null) {
              await txn.rawUpdate(
                'UPDATE media_attachments SET notification_id = ? WHERE notification_id = ?',
                [keepId, dropId],
              );
            }
          }
        }
        final placeholders = List.filled(chunk.length, '?').join(',');
        await txn.rawDelete(
          'DELETE FROM messages WHERE id IN ($placeholders)',
          chunk,
        );
      });
      if (end < dropIds.length) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    debugPrint('[DatabaseHelper] Removed ${dropIds.length} duplicate message(s)');
    return dropIds.length;
  }

  /// Verify critical columns exist and add them if missing.
  /// This is a safety net for databases where migrations may have been skipped.
  Future<void> _ensureColumns(Database db) async {
    try {
      final columns = await db.rawQuery('PRAGMA table_info(messages)');
      final columnNames = columns.map((c) => c['name'] as String).toSet();

      if (!columnNames.contains('isRead')) {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isRead INTEGER DEFAULT 0',
        );
        debugPrint('[DatabaseHelper] Added missing column: isRead');
      }
      if (!columnNames.contains('senderName')) {
        await db.execute('ALTER TABLE messages ADD COLUMN senderName TEXT');
        debugPrint('[DatabaseHelper] Added missing column: senderName');
      }
      if (!columnNames.contains('isGroupChat')) {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isGroupChat INTEGER DEFAULT 0',
        );
        debugPrint('[DatabaseHelper] Added missing column: isGroupChat');
      }
      if (!columnNames.contains('avatarPath')) {
        await db.execute('ALTER TABLE messages ADD COLUMN avatarPath TEXT');
        debugPrint('[DatabaseHelper] Added missing column: avatarPath');
      }
      if (!columnNames.contains('mediaPath')) {
        await db.execute('ALTER TABLE messages ADD COLUMN mediaPath TEXT');
        debugPrint('[DatabaseHelper] Added missing column: mediaPath');
      }
      if (!columnNames.contains('isSaved')) {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isSaved INTEGER DEFAULT 0',
        );
        debugPrint('[DatabaseHelper] Added missing column: isSaved');
      }
      if (!columnNames.contains('isOutgoing')) {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isOutgoing INTEGER DEFAULT 0',
        );
        debugPrint('[DatabaseHelper] Added missing column: isOutgoing');
      }
    } catch (e) {
      debugPrint('[DatabaseHelper] _ensureColumns error: $e');
    }
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      // Add isRead column for version 2
      try {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isRead INTEGER DEFAULT 0',
        );
      } catch (_) {}
    }
    if (oldVersion < 3) {
      // Add senderName and isGroupChat columns for version 3
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN senderName TEXT');
      } catch (_) {}
      try {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isGroupChat INTEGER DEFAULT 0',
        );
      } catch (_) {}
    }
    if (oldVersion < 4) {
      // Add composite index for fast dedup lookups
      await db.execute('''
        CREATE INDEX IF NOT EXISTS idx_dedup 
        ON messages(sender, app, message, timestamp)
      ''');
    }
    if (oldVersion < 5) {
      // Add avatarPath column for sender profile pictures
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN avatarPath TEXT');
      } catch (_) {
        // Column may already exist from _ensureColumns safety net
      }
    }
    if (oldVersion < 6) {
      // Add mediaPath column for media image previews
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN mediaPath TEXT');
      } catch (_) {}
    }
    if (oldVersion < 7) {
      // Add media_attachments table for SAF-captured WhatsApp media files
      await _createMediaAttachmentsTable(db);

      // call_recordings table (v10)
      await _createCallRecordingsTable(db);
    }
    if (oldVersion < 8) {
      await db.execute('''
        CREATE INDEX IF NOT EXISTS idx_conversations_base 
        ON messages(sender, app, isDeleted, timestamp)
      ''');
      await db.execute('''
        CREATE INDEX IF NOT EXISTS idx_conversations_unread 
        ON messages(sender, app, isDeleted, isRead)
      ''');
    }
    if (oldVersion < 10) {
      await _createCallRecordingsTable(db);
    }
    if (oldVersion < 11) {
      await _createNotificationHistoryTable(db);
    }
    if (oldVersion < 12) {
      await _ensureNotificationHistoryColumns(db);
    }
    if (oldVersion < 9) {
      try {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isSaved INTEGER DEFAULT 0',
        );
      } catch (_) {
        // Column may already exist from _ensureColumns safety net
      }
      await db.execute('''
        CREATE INDEX IF NOT EXISTS idx_saved_messages
        ON messages(isSaved, timestamp)
      ''');
    }
    if (oldVersion < 13) {
      try {
        await db.execute(
          'ALTER TABLE messages ADD COLUMN isOutgoing INTEGER DEFAULT 0',
        );
      } catch (_) {}
    }
  }

  Future<void> _createDB(Database db, int version) async {
    await db.execute('''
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
        isSaved INTEGER DEFAULT 0,
        isOutgoing INTEGER DEFAULT 0
      )
    ''');

    // Indexes for queries
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_dedup
      ON messages(sender, app, message, timestamp)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_sender
      ON messages(sender)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_conversations_base 
      ON messages(sender, app, isDeleted, timestamp)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_conversations_unread 
      ON messages(sender, app, isDeleted, isRead)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_saved_messages
      ON messages(isSaved, timestamp)
    ''');

    // media_attachments table (v7)
    await _createMediaAttachmentsTable(db);

    // call_recordings table (v10)
    await _createCallRecordingsTable(db);

    // notification_history table (v11)
    await _createNotificationHistoryTable(db);
  }

  /// Creates the media_attachments table.
  /// Called from _createDB (fresh install) and _onUpgrade (v7 migration).
  Future<void> _createMediaAttachmentsTable(Database db) async {
    await db.execute('''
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
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_notification
      ON media_attachments(notification_id)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_captured
      ON media_attachments(captured_at)
    ''');
    debugPrint('[DatabaseHelper] media_attachments table created');
  }

  Future<int> insertMessage(MessageModel message) async {
    final db = await database;

    // Encrypt message if encryption is enabled
    final cleanSender = message.sender.trim();
    final plainText = message.message.trim();
    final cleanSenderName = message.senderName?.trim();
    final memberName = _normalizedMemberName(cleanSenderName, cleanSender);
    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    final encryptedMessage = isEncrypted
        ? await _encryptionService.encrypt(plainText)
        : plainText;

    // Time-window dedup: check for same sender+app+member+message within ±2s,
    // including when an existing row was saved in plaintext natively while
    // Flutter has encryption enabled.
    final tsMs = message.timestamp.millisecondsSinceEpoch;
    final existing = await _findDuplicateMessageRow(
      db,
      sender: cleanSender,
      app: message.app,
      memberName: memberName,
      plainText: plainText,
      encryptedMessage: encryptedMessage,
      isEncrypted: isEncrypted,
      timestampMs: tsMs,
    );

    if (existing != null) {
      await _mergeIntoExistingRow(
        db,
        existing: existing,
        newMediaPath: message.mediaPath,
        newAvatarPath: message.avatarPath,
        encryptedMessage: isEncrypted ? encryptedMessage : null,
        isSaved: message.isSaved == true ? 1 : 0,
        isRead: message.isRead == true ? 1 : 0,
      );
      debugPrint(
        '[DatabaseHelper] Dedup merged into msg #${existing['id']} for "$cleanSender"',
      );
      return -1;
    }

    final messageToInsert = MessageModel(
      sender: cleanSender,
      message: encryptedMessage,
      app: message.app,
      timestamp: message.timestamp,
      isDeleted: message.isDeleted,
      isRead: message.isRead,
      isSaved: message.isSaved,
      senderName: (cleanSenderName != null && cleanSenderName.isNotEmpty)
          ? cleanSenderName
          : cleanSender,
      isGroupChat: message.isGroupChat,
      avatarPath: message.avatarPath,
      mediaPath: message.mediaPath,
      isOutgoing: message.isOutgoing,
    );

    final result = await db.insert('messages', messageToInsert.toMap());
    debugPrint('[DatabaseHelper] ✓ Saved #$result from "$cleanSender"');

    return result;
  }

  /// Batch insert multiple messages in a single DB transaction.
  /// Returns the number of messages actually inserted (excluding deduped).
  Future<int> insertMessages(List<MessageModel> messages) async {
    if (messages.isEmpty) return 0;

    final db = await database;
    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    int inserted = 0;

    await db.transaction((txn) async {
      for (final message in messages) {
        try {
          final cleanSender = message.sender.trim();
          final plainText = message.message.trim();
          final cleanSenderName = message.senderName?.trim();
          final memberName = _normalizedMemberName(cleanSenderName, cleanSender);
          final encryptedMessage = isEncrypted
              ? await _encryptionService.encrypt(plainText)
              : plainText;

          final tsMs = message.timestamp.millisecondsSinceEpoch;
          final existing = await _findDuplicateMessageRow(
            txn,
            sender: cleanSender,
            app: message.app,
            memberName: memberName,
            plainText: plainText,
            encryptedMessage: encryptedMessage,
            isEncrypted: isEncrypted,
            timestampMs: tsMs,
          );

          if (existing != null) {
            await _mergeIntoExistingRow(
              txn,
              existing: existing,
              newMediaPath: message.mediaPath,
              newAvatarPath: message.avatarPath,
              encryptedMessage: isEncrypted ? encryptedMessage : null,
              isSaved: message.isSaved == true ? 1 : 0,
              isRead: message.isRead == true ? 1 : 0,
            );
            debugPrint(
              '[DatabaseHelper] Dedup batch-merged into msg #${existing['id']} for "$cleanSender"',
            );
            continue;
          }

          final messageToInsert = MessageModel(
            sender: cleanSender,
            message: encryptedMessage,
            app: message.app,
            timestamp: message.timestamp,
            isDeleted: message.isDeleted,
            isRead: message.isRead,
            isSaved: message.isSaved,
            senderName: (cleanSenderName != null && cleanSenderName.isNotEmpty)
                ? cleanSenderName
                : cleanSender,
            isGroupChat: message.isGroupChat,
            avatarPath: message.avatarPath,
            mediaPath: message.mediaPath,
            isOutgoing: message.isOutgoing,
          );

          await txn.insert('messages', messageToInsert.toMap());
          inserted++;
        } catch (e) {
          debugPrint(
            '[DatabaseHelper] Batch insert error for "${message.sender}": $e',
          );
        }
      }
    });

    if (inserted > 0) {
      debugPrint(
        '[DatabaseHelper] ✓ Batch saved $inserted/${messages.length} messages',
      );
    }

    return inserted;
  }

  /// Encrypts a plaintext message row previously inserted natively when
  /// Flutter-side encryption is enabled, merging and deleting it if an
  /// encrypted copy already exists within ±2s.
  Future<void> encryptNativeMessageInPlace(
    int id,
    String plainText, {
    String? mediaPath,
    String? avatarPath,
  }) async {
    if (!await _encryptionService.isEncryptionEnabled()) return;
    final db = await database;
    final rows = await db.query(
      'messages',
      columns: [
        'id',
        'sender',
        'app',
        'senderName',
        'message',
        'timestamp',
        'mediaPath',
        'avatarPath',
        'isSaved',
        'isRead',
      ],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return;

    final row = rows.first;
    final sender = (row['sender'] as String? ?? '').trim();
    final app = row['app'] as String? ?? '';
    final memberName = _normalizedMemberName(
      row['senderName'] as String?,
      sender,
    );
    final cleanPlain = plainText.trim();
    final encrypted = await _encryptionService.encrypt(cleanPlain);
    final tsMs = (row['timestamp'] as num).toInt();

    final duplicate = await _findDuplicateMessageRow(
      db,
      sender: sender,
      app: app,
      memberName: memberName,
      plainText: cleanPlain,
      encryptedMessage: encrypted,
      isEncrypted: true,
      timestampMs: tsMs,
      excludeId: id,
    );

    if (duplicate != null) {
      final keepId = (duplicate['id'] as num).toInt();
      final mergedMedia = (mediaPath != null && mediaPath.isNotEmpty)
          ? mediaPath
          : (row['mediaPath'] as String?);
      final mergedAvatar = (avatarPath != null && avatarPath.isNotEmpty)
          ? avatarPath
          : (row['avatarPath'] as String?);
      final rowSaved = (row['isSaved'] as num?)?.toInt() ?? 0;
      final rowRead = (row['isRead'] as num?)?.toInt() ?? 0;

      await db.transaction((txn) async {
        await _mergeIntoExistingRow(
          txn,
          existing: duplicate,
          newMediaPath: mergedMedia,
          newAvatarPath: mergedAvatar,
          encryptedMessage: encrypted,
          isSaved: rowSaved,
          isRead: rowRead,
        );
        await txn.rawUpdate(
          'UPDATE media_attachments SET notification_id = ? WHERE notification_id = ?',
          [keepId, id],
        );
        await txn.delete('messages', where: 'id = ?', whereArgs: [id]);
      });
      return;
    }

    final updates = <String, Object?>{
      'message': encrypted,
      if (mediaPath != null && mediaPath.isNotEmpty) 'mediaPath': mediaPath,
      if (avatarPath != null && avatarPath.isNotEmpty) 'avatarPath': avatarPath,
    };
    await db.update(
      'messages',
      updates,
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<List<MessageModel>> getAllMessages() async {
    final db = await database;
    final result = await db.query('messages', orderBy: 'timestamp DESC');

    final messages = result.map((map) => MessageModel.fromMap(map)).toList();

    // Decrypt messages if encryption is enabled
    if (await _encryptionService.isEncryptionEnabled()) {
      for (var i = 0; i < messages.length; i++) {
        try {
          final decryptedMessage = await _encryptionService.decrypt(
            messages[i].message,
          );
          messages[i] = MessageModel(
            id: messages[i].id,
            sender: messages[i].sender,
            message: decryptedMessage,
            app: messages[i].app,
            timestamp: messages[i].timestamp,
            isDeleted: messages[i].isDeleted,
            isRead: messages[i].isRead,
            isSaved: messages[i].isSaved,
            senderName: messages[i].senderName,
            isGroupChat: messages[i].isGroupChat,
            avatarPath: messages[i].avatarPath,
            mediaPath: messages[i].mediaPath,
            isOutgoing: messages[i].isOutgoing,
          );
        } catch (e) {
          // If decryption fails, keep original
        }
      }
    }

    return messages;
  }

  Future<List<MessageModel>> getMessagesBySender(
    String sender, {
    int? limit,
    int? offset,
  }) async {
    final db = await database;
    final result = await db.query(
      'messages',
      where: 'sender = ?',
      whereArgs: [sender],
      orderBy: 'timestamp DESC',
      limit: limit,
      offset: offset,
    );

    final messages = result.map((map) => MessageModel.fromMap(map)).toList();

    // Decrypt messages if encryption is enabled
    if (await _encryptionService.isEncryptionEnabled()) {
      for (var i = 0; i < messages.length; i++) {
        try {
          final decryptedMessage = await _encryptionService.decrypt(
            messages[i].message,
          );
          messages[i] = MessageModel(
            id: messages[i].id,
            sender: messages[i].sender,
            message: decryptedMessage,
            app: messages[i].app,
            timestamp: messages[i].timestamp,
            isDeleted: messages[i].isDeleted,
            isRead: messages[i].isRead,
            isSaved: messages[i].isSaved,
            senderName: messages[i].senderName,
            isGroupChat: messages[i].isGroupChat,
            avatarPath: messages[i].avatarPath,
            mediaPath: messages[i].mediaPath,
            isOutgoing: messages[i].isOutgoing,
          );
        } catch (e) {
          // If decryption fails, keep original
        }
      }
    }

    return messages;
  }

  /// Permanently marks one message as saved or unsaved.
  Future<int> setMessageSaved(int messageId, bool isSaved) async {
    final db = await database;
    final updated = await db.update(
      'messages',
      {'isSaved': isSaved ? 1 : 0},
      where: 'id = ?',
      whereArgs: [messageId],
    );
    if (isSaved && updated > 0) {
      await _preserveMediaForSavedMessages(db, [messageId]);
    }
    return updated;
  }

  /// Updates saved state for several messages in one transaction.
  Future<int> setMessagesSaved(Iterable<int> messageIds, bool isSaved) async {
    final ids = messageIds.toList();
    if (ids.isEmpty) return 0;

    final db = await database;
    final placeholders = List.filled(ids.length, '?').join(', ');
    final updated = await db.update(
      'messages',
      {'isSaved': isSaved ? 1 : 0},
      where: 'id IN ($placeholders)',
      whereArgs: ids,
    );
    if (isSaved && updated > 0) {
      await _preserveMediaForSavedMessages(db, ids);
    }
    return updated;
  }

  /// Ensures saved (`isSaved = 1`) messages own a dedicated copy of their
  /// media in `saved_media/` (even if original `mediaPath` lived on a ±2s
  /// duplicate sibling or inside a temp/15-day directory).
  Future<void> _preserveMediaForSavedMessages(
    Database db,
    List<int> messageIds,
  ) async {
    for (final id in messageIds) {
      try {
        final rows = await db.query(
          'messages',
          columns: [
            'id',
            'sender',
            'app',
            'senderName',
            'timestamp',
            'mediaPath',
          ],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final row = rows.first;
        final sender = (row['sender'] as String? ?? '').trim();
        final app = row['app'] as String? ?? '';
        final memberName = _normalizedMemberName(
          row['senderName'] as String?,
          sender,
        );
        final ts = (row['timestamp'] as num?)?.toInt() ?? 0;
        String? mediaPath = row['mediaPath'] as String?;

        // If mediaPath is missing on this row, recover from a ±2s sibling duplicate.
        if (mediaPath == null || mediaPath.isEmpty) {
          final siblings = await db.query(
            'messages',
            columns: ['id', 'sender', 'senderName', 'mediaPath'],
            where:
                'sender = ? AND app = ? AND isDeleted = 0 AND id != ? '
                'AND mediaPath IS NOT NULL AND mediaPath != \'\' '
                'AND timestamp BETWEEN ? AND ?',
            whereArgs: [sender, app, id, ts - 2000, ts + 2000],
          );
          for (final sib in siblings) {
            final sibMember = _normalizedMemberName(
              sib['senderName'] as String?,
              sib['sender'] as String? ?? sender,
            );
            if (sibMember == memberName) {
              mediaPath = sib['mediaPath'] as String?;
              break;
            }
          }
          if (mediaPath != null && mediaPath.isNotEmpty) {
            await db.update(
              'messages',
              {'mediaPath': mediaPath},
              where: 'id = ?',
              whereArgs: [id],
            );
          }
        }

        if (mediaPath == null || mediaPath.isEmpty) continue;
        final srcFile = File(mediaPath);
        if (!srcFile.existsSync()) continue;

        final parentDir = srcFile.parent;
        final parentFolder = basename(parentDir.path);
        if (parentFolder == 'saved_media') {
          await db.rawUpdate(
            'UPDATE media_attachments SET matched = 1, notification_id = ? WHERE file_path = ? OR notification_id = ?',
            [id, mediaPath, id],
          );
          continue;
        }

        final savedDirPath =
            (parentFolder == 'media' || parentFolder == 'media_attachments')
                ? join(parentDir.parent.path, 'saved_media')
                : join(parentDir.path, 'saved_media');
        final savedDir = Directory(savedDirPath);
        if (!savedDir.existsSync()) {
          savedDir.createSync(recursive: true);
        }

        final destPath = join(savedDirPath, '${id}_${basename(mediaPath)}');
        final destFile = File(destPath);
        if (!destFile.existsSync() || destFile.lengthSync() == 0) {
          srcFile.copySync(destPath);
        }

        await db.update(
          'messages',
          {'mediaPath': destPath},
          where: 'id = ?',
          whereArgs: [id],
        );
        await db.rawUpdate(
          'UPDATE media_attachments SET matched = 1, notification_id = ?, file_path = ? WHERE file_path = ? OR notification_id = ?',
          [id, destPath, mediaPath, id],
        );
      } catch (e) {
        debugPrint('[DatabaseHelper] _preserveMediaForSavedMessages($id): $e');
      }
    }
  }

  /// Returns all saved messages, newest first, with encrypted content decrypted.
  Future<List<MessageModel>> getSavedMessages() async {
    final messages = await getAllMessages();
    return messages.where((message) => message.isSaved == true).toList();
  }

  Future<List<MessageModel>> getMediaMessagesBySender(
    String sender, {
    String? senderName,
  }) async {
    final db = await database;
    final whereClause = senderName != null && senderName.isNotEmpty
        ? 'sender = ? AND isDeleted = 0 AND mediaPath IS NOT NULL AND mediaPath != \'\' AND COALESCE(NULLIF(TRIM(senderName), \'\'), sender) = ?'
        : 'sender = ? AND isDeleted = 0 AND mediaPath IS NOT NULL AND mediaPath != \'\'';
    final whereArgs = senderName != null && senderName.isNotEmpty
        ? [sender, senderName]
        : [sender];

    final result = await db.rawQuery('''
      SELECT *
      FROM messages
      WHERE $whereClause
      GROUP BY timestamp, message, mediaPath
      ORDER BY timestamp DESC
      ''', whereArgs);

    return result.map((map) => MessageModel.fromMap(map)).toList();
  }

  Future<List<Map<String, dynamic>>> getDailyMessageCounts(
    String sender, {
    String? senderName,
  }) async {
    final db = await database;
    final whereSenderClause = senderName != null && senderName.isNotEmpty
        ? ' AND COALESCE(NULLIF(TRIM(senderName), \'\'), sender) = ?'
        : '';
    final whereArgs = senderName != null && senderName.isNotEmpty
        ? [sender, senderName]
        : [sender];

    final result = await db.rawQuery('''
      SELECT
        date(timestamp / 1000, 'unixepoch', 'localtime') as day,
        COUNT(*) as count
      FROM (
        SELECT timestamp, message,
               COALESCE(mediaPath, '') as mediaKey
        FROM messages
        WHERE sender = ? AND isDeleted = 0$whereSenderClause
        GROUP BY timestamp, message, COALESCE(mediaPath, '')
      )
      GROUP BY day
      ORDER BY day ASC
    ''', whereArgs);
    return result;
  }

  Future<Map<String, int>> getChatStatsSummary(
    String sender, {
    String? senderName,
  }) async {
    final db = await database;
    final whereSenderClause = senderName != null && senderName.isNotEmpty
        ? ' AND COALESCE(NULLIF(TRIM(senderName), \'\'), sender) = ?'
        : '';
    final whereArgs = senderName != null && senderName.isNotEmpty
        ? [sender, senderName]
        : [sender];

    final totalResult = await db.rawQuery('''
      SELECT COUNT(*) as count
      FROM (
        SELECT message, timestamp, COALESCE(mediaPath, '') as mediaKey
        FROM messages
        WHERE sender = ? AND isDeleted = 0$whereSenderClause
        GROUP BY timestamp, message, COALESCE(mediaPath, '')
      )
      ''', whereArgs);
    final mediaResult = await db.rawQuery('''
      SELECT COUNT(*) as count
      FROM (
        SELECT message, timestamp, mediaPath
        FROM messages
        WHERE sender = ? AND isDeleted = 0
          AND mediaPath IS NOT NULL AND mediaPath != ''$whereSenderClause
        GROUP BY timestamp, message, mediaPath
      )
      ''', whereArgs);

    int totalCount = totalResult.isNotEmpty
        ? totalResult.first['count'] as int
        : 0;
    int mediaCount = mediaResult.isNotEmpty
        ? mediaResult.first['count'] as int
        : 0;

    return {'total': totalCount, 'media': mediaCount};
  }

  /// Get detailed stats per member for a group conversation.
  /// Returns a list of maps containing: name, messageCount, mediaCount, lastTimestamp.
  Future<List<Map<String, dynamic>>> getGroupMembersWithStats(
    String sender,
  ) async {
    final db = await database;
    final result = await db.rawQuery(
      '''
      SELECT
        memberName,
        COUNT(*) as messageCount,
        COALESCE(SUM(CASE WHEN mediaPath IS NOT NULL AND mediaPath != '' THEN 1 ELSE 0 END), 0) as mediaCount,
        MAX(timestamp) as lastTimestamp
      FROM (
        SELECT
          COALESCE(NULLIF(TRIM(senderName), ''), sender) as memberName,
          message,
          timestamp,
          mediaPath
        FROM messages
        WHERE sender = ? AND isDeleted = 0
        GROUP BY
          COALESCE(NULLIF(TRIM(senderName), ''), sender),
          timestamp,
          message,
          COALESCE(mediaPath, '')
      )
      GROUP BY memberName
      ORDER BY messageCount DESC, memberName COLLATE NOCASE ASC
    ''',
      [sender],
    );

    return result
        .map(
          (row) => {
            'name': (row['memberName'] as String? ?? '').trim(),
            'messageCount': (row['messageCount'] as num? ?? 0).toInt(),
            'mediaCount': (row['mediaCount'] as num? ?? 0).toInt(),
            'lastTimestamp': row['lastTimestamp'] != null
                ? (row['lastTimestamp'] as num).toInt()
                : null,
          },
        )
        .where((m) => (m['name'] as String).isNotEmpty)
        .toList();
  }

  /// Get message counts per member for a group conversation.
  /// Returns a Map of memberName -> messageCount.
  Future<Map<String, int>> getGroupMemberMessageCounts(String sender) async {
    final db = await database;
    final result = await db.rawQuery(
      '''
      SELECT
        memberName,
        COUNT(*) as count
      FROM (
        SELECT
          COALESCE(NULLIF(TRIM(senderName), ''), sender) as memberName,
          message,
          timestamp,
          COALESCE(mediaPath, '') as mediaKey
        FROM messages
        WHERE sender = ? AND isDeleted = 0
        GROUP BY
          COALESCE(NULLIF(TRIM(senderName), ''), sender),
          timestamp,
          message,
          COALESCE(mediaPath, '')
      )
      GROUP BY memberName
      ORDER BY count DESC, memberName COLLATE NOCASE ASC
    ''',
      [sender],
    );

    final Map<String, int> counts = {};
    for (final row in result) {
      final member = row['memberName'] as String?;
      final count = row['count'] as int? ?? 0;
      if (member != null && member.trim().isNotEmpty) {
        counts[member.trim()] = count;
      }
    }
    return counts;
  }

  /// Check whether a conversation has any group chat messages.
  Future<bool> isGroupChat(String sender) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT 1 FROM messages WHERE sender = ? AND isGroupChat = 1 LIMIT 1',
      [sender],
    );
    return result.isNotEmpty;
  }

  Future<List<String>> getAllTextMessages(
    String sender, {
    String? senderName,
  }) async {
    final db = await database;
    final whereClause = senderName != null && senderName.isNotEmpty
        ? 'sender = ? AND isDeleted = 0 AND (mediaPath IS NULL OR mediaPath = \'\') AND COALESCE(NULLIF(TRIM(senderName), \'\'), sender) = ?'
        : 'sender = ? AND isDeleted = 0 AND (mediaPath IS NULL OR mediaPath = \'\')';
    final whereArgs = senderName != null && senderName.isNotEmpty
        ? [sender, senderName]
        : [sender];

    final result = await db.rawQuery('''
      SELECT message
      FROM messages
      WHERE $whereClause
      GROUP BY timestamp, message, COALESCE(mediaPath, '')
      ''', whereArgs);

    final messages = <String>[];
    final isEnc = await _encryptionService.isEncryptionEnabled();
    for (var row in result) {
      String msg = row['message'] as String;
      if (isEnc) {
        try {
          msg = await _encryptionService.decrypt(msg);
        } catch (_) {}
      }
      messages.add(msg);
    }
    return messages;
  }

  Future<List<Map<String, dynamic>>> getConversations() async {
    final db = await database;

    // Get conversations with last message, unread count, group chat info, and avatar
    final result = await db.rawQuery('''
      SELECT 
        m.sender, 
        m.app, 
        m.timestamp as lastTimestamp,
        m.message as lastMessage,
        m.senderName as lastSenderName,
        m.isGroupChat,
        m.avatarPath,
        m.mediaPath as lastMediaPath,
        COALESCE(m.isOutgoing, 0) as lastIsOutgoing,
        (SELECT COUNT(*) FROM (
          SELECT m2.message, m2.timestamp, COALESCE(m2.mediaPath, '') as mediaKey
          FROM messages m2
          WHERE m2.sender = m.sender AND m2.app = m.app AND m2.isDeleted = 0
          GROUP BY m2.message, m2.timestamp, COALESCE(m2.mediaPath, '')
        )) as messageCount,
        (SELECT COUNT(*) FROM messages m3 WHERE m3.sender = m.sender AND m3.app = m.app AND m3.isRead = 0 AND m3.isDeleted = 0) as unreadCount,
        (SELECT avatarPath FROM messages m5 WHERE m5.sender = m.sender AND m5.app = m.app AND m5.avatarPath IS NOT NULL AND m5.avatarPath != '' ORDER BY m5.timestamp DESC LIMIT 1) as latestAvatarPath
      FROM messages m
      WHERE m.isDeleted = 0
        AND LOWER(m.sender) NOT IN ('whatsapp', 'whatsapp web', 'whatsapp business', 'recent whatsapp login', 'recent login')
        AND LOWER(m.sender) NOT LIKE '%whatsapp login%'
        AND LOWER(m.sender) NOT LIKE '%recent%login%'
        AND LOWER(m.message) NOT LIKE '%logged in to whatsapp%'
        AND LOWER(m.message) NOT LIKE '%log in to whatsapp%'
        AND LOWER(m.message) NOT LIKE '%checking for new messages%'
        AND LOWER(m.message) NOT LIKE '%whatsapp web is currently active%'
      AND m.timestamp = (
        SELECT MAX(timestamp) FROM messages m4 
        WHERE m4.sender = m.sender AND m4.app = m.app AND m4.isDeleted = 0
      )
      GROUP BY m.sender, m.app
      ORDER BY lastTimestamp DESC
    ''');

    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    final safeResults = <Map<String, dynamic>>[];
    for (var row in result) {
      final mutableRow = Map<String, dynamic>.from(row);
      if (isEncrypted) {
        try {
          final decryptedMessage = await _encryptionService.decrypt(
            row['lastMessage'] as String? ?? '',
          );
          mutableRow['lastMessage'] = decryptedMessage.toWellFormed();
        } catch (e) {
          mutableRow['lastMessage'] = (row['lastMessage']?.toString() ?? '')
              .toWellFormed();
        }
      } else {
        mutableRow['lastMessage'] = (row['lastMessage']?.toString() ?? '')
            .toWellFormed();
      }
      mutableRow['sender'] = (row['sender']?.toString() ?? '').toWellFormed();
      if (mutableRow['lastSenderName'] != null) {
        mutableRow['lastSenderName'] = mutableRow['lastSenderName']
            .toString()
            .toWellFormed();
      }
      safeResults.add(mutableRow);
    }

    debugPrint(
      '[DatabaseHelper] getConversations returning ${safeResults.length} conversations',
    );
    return safeResults;
  }

  Future<bool> hasSavedMessages(String sender) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT 1 FROM messages WHERE sender = ? AND isSaved = 1 AND isDeleted = 0 LIMIT 1',
      [sender],
    );
    return result.isNotEmpty;
  }

  Future<List<MessageModel>> searchMessages(String query) async {
    final db = await database;
    final isEncrypted = await _encryptionService.isEncryptionEnabled();

    // If encryption is enabled, we need to search in decrypted content
    // So we fetch all messages first, decrypt, then filter
    if (isEncrypted) {
      // Get all messages and decrypt them
      final allResult = await db.query(
        'messages',
        where: 'isDeleted = 0',
        orderBy: 'timestamp DESC',
      );

      final messages = allResult
          .map((map) => MessageModel.fromMap(map))
          .toList();
      final queryLower = query.toLowerCase();
      final filteredMessages = <MessageModel>[];

      for (var i = 0; i < messages.length; i++) {
        try {
          final decryptedMessage = await _encryptionService.decrypt(
            messages[i].message,
          );
          final decryptedModel = MessageModel(
            id: messages[i].id,
            sender: messages[i].sender,
            message: decryptedMessage,
            app: messages[i].app,
            timestamp: messages[i].timestamp,
            isDeleted: messages[i].isDeleted,
            isRead: messages[i].isRead,
            isSaved: messages[i].isSaved,
            senderName: messages[i].senderName,
            isGroupChat: messages[i].isGroupChat,
            avatarPath: messages[i].avatarPath,
            mediaPath: messages[i].mediaPath,
            isOutgoing: messages[i].isOutgoing,
          );

          // Filter by query on decrypted content
          if (decryptedModel.sender.toLowerCase().contains(queryLower) ||
              decryptedModel.message.toLowerCase().contains(queryLower)) {
            filteredMessages.add(decryptedModel);
          }
        } catch (e) {
          // If decryption fails, search on original values
          if (messages[i].sender.toLowerCase().contains(queryLower) ||
              messages[i].message.toLowerCase().contains(queryLower)) {
            filteredMessages.add(messages[i]);
          }
        }
      }

      return filteredMessages;
    } else {
      // Non-encrypted: use regular SQL search
      final result = await db.query(
        'messages',
        where: '(sender LIKE ? OR message LIKE ?) AND isDeleted = 0',
        whereArgs: ['%$query%', '%$query%'],
        orderBy: 'timestamp DESC',
      );

      return result.map((map) => MessageModel.fromMap(map)).toList();
    }
  }

  Future<int> markMessageAsDeleted(int id) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isDeleted': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // Delete all messages in a conversation
  Future<int> deleteConversation(String sender, String app) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isDeleted': 1},
      where: 'sender = ? AND app = ?',
      whereArgs: [sender, app],
    );
  }

  // Undo delete all messages in a conversation
  Future<int> undoDeleteConversation(String sender, String app) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isDeleted': 0},
      where: 'sender = ? AND app = ?',
      whereArgs: [sender, app],
    );
  }

  // Mark message as deleted by matching sender and message content
  Future<int> markMessageAsDeletedByContent(
    String sender,
    String message,
  ) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isDeleted': 1},
      where: 'sender = ? AND message = ?',
      whereArgs: [sender, message],
    );
  }

  // Delete messages older than 15 days
  Future<int> deleteOldMessages() async {
    final db = await database;
    final fifteenDaysAgo = DateTime.now().subtract(const Duration(days: 15));

    return await db.delete(
      'messages',
      where: 'timestamp < ? AND isSaved = 0',
      whereArgs: [fifteenDaysAgo.millisecondsSinceEpoch],
    );
  }

  // Mark all messages from a sender as read
  Future<int> markMessagesAsRead(String sender) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isRead': 1},
      where: 'sender = ? AND isRead = 0',
      whereArgs: [sender],
    );
  }

  // Mark all messages as read (for "Mark all read" feature)
  Future<int> markAllMessagesAsRead() async {
    final db = await database;
    return await db.update('messages', {
      'isRead': 1,
    }, where: 'isRead = 0 AND isDeleted = 0');
  }

  // Mark all messages from a specific app as read
  Future<int> markAllMessagesAsReadByApp(String app) async {
    final db = await database;
    return await db.update(
      'messages',
      {'isRead': 1},
      where: 'app LIKE ? AND isRead = 0 AND isDeleted = 0',
      whereArgs: ['%$app%'],
    );
  }

  /// Check if a message already exists in DB (for AccessibilityService dedup)
  /// Returns true if duplicate exists within the time window
  Future<bool> isDuplicateMessage(
    String sender,
    String message,
    int timestampMs,
  ) async {
    final db = await database;
    const dedupWindowMs = 10000; // ±10 seconds for accessibility service

    final result = await db.query(
      'messages',
      where: 'sender = ? AND message = ? AND timestamp BETWEEN ? AND ?',
      whereArgs: [
        sender,
        message,
        timestampMs - dedupWindowMs,
        timestampMs + dedupWindowMs,
      ],
      limit: 1,
    );

    return result.isNotEmpty;
  }

  // ══════════════════════════════════════════════════════════════════════
  // MEDIA ATTACHMENTS (v7)
  // ══════════════════════════════════════════════════════════════════════

  Future<int> insertMediaAttachment(Map<String, dynamic> data) async {
    final db = await database;
    final filePath = data['file_path'] as String?;
    if (filePath != null && filePath.isNotEmpty) {
      final existing = await db.query(
        'media_attachments',
        columns: ['id', 'matched'],
        where: 'file_path = ?',
        whereArgs: [filePath],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final existingId = existing.first['id'] as int;
        await db.update(
          'media_attachments',
          data,
          where: 'id = ?',
          whereArgs: [existingId],
        );
        return existingId;
      }
    }
    return await db.insert(
      'media_attachments',
      data,
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// Finds WhatsApp messages within [windowMs] of [fileTimestampMs] that have
  /// no media assigned yet. Excludes emoji reaction messages.
  /// Automatically decrypts message text if database encryption is enabled
  /// so TimestampMatcher can evaluate actual content keywords.
  Future<List<Map<String, dynamic>>> getRecentWhatsAppMessages(
    int windowMs,
    int fileTimestampMs,
  ) async {
    final db = await database;
    final minTs = fileTimestampMs - windowMs;
    final maxTs = fileTimestampMs + windowMs;
    final rows = await db.query(
      'messages',
      where:
          'app LIKE ? AND timestamp BETWEEN ? AND ? AND (mediaPath IS NULL OR mediaPath = \'\') AND (message NOT LIKE \'Reacted %\' AND message NOT LIKE \'Reacted to %\')',
      whereArgs: ['%whatsapp%', minTs, maxTs],
      orderBy: 'timestamp DESC',
    );
    if (await _encryptionService.isEncryptionEnabled()) {
      final decrypted = <Map<String, dynamic>>[];
      for (final row in rows) {
        final mutable = Map<String, dynamic>.from(row);
        final rawMsg = mutable['message'] as String? ?? '';
        mutable['message'] = await _encryptionService.decrypt(rawMsg);
        decrypted.add(mutable);
      }
      return decrypted;
    }
    return rows;
  }

  /// Gets distinct unmatched media attachments for reconciliation.
  /// Automatically filters out any files that are already linked in the messages table
  /// to prevent queue clogging.
  Future<List<Map<String, dynamic>>> getUnmatchedMediaAttachments([
    String? targetSender,
  ]) async {
    final db = await database;
    if (targetSender != null && targetSender.trim().isNotEmpty) {
      return await db.rawQuery(
        '''
        SELECT id, notification_id, media_type, file_path, original_uri, sender_name, captured_at, matched
        FROM media_attachments
        WHERE matched = 0
          AND sender_name IS NOT NULL
          AND sender_name != ''
          AND (LOWER(sender_name) = LOWER(?) OR LOWER(sender_name) LIKE LOWER(?))
          AND file_path NOT IN (SELECT mediaPath FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != '')
        GROUP BY file_path
        ORDER BY captured_at DESC
        LIMIT 100
      ''',
        [targetSender.trim(), '%${targetSender.trim()}%'],
      );
    }

    return await db.rawQuery('''
      SELECT id, notification_id, media_type, file_path, original_uri, sender_name, captured_at, matched
      FROM media_attachments
      WHERE matched = 0
        AND sender_name IS NOT NULL
        AND sender_name != ''
        AND file_path NOT IN (SELECT mediaPath FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != '')
      GROUP BY file_path
      ORDER BY captured_at DESC
      LIMIT 100
    ''');
  }

  /// Marks all media_attachments rows with [filePath] as matched.
  Future<int> markMediaAttachmentMatchedByPath(
    String filePath, [
    int? messageId,
  ]) async {
    final db = await database;
    final data = <String, dynamic>{'matched': 1};
    if (messageId != null) {
      data['notification_id'] = messageId;
    }
    return await db.update(
      'media_attachments',
      data,
      where: 'file_path = ?',
      whereArgs: [filePath],
    );
  }

  /// Gets all media attachments for a specific notification ID
  Future<List<Map<String, dynamic>>> getMediaAttachmentsForMessage(
    int messageId,
  ) async {
    final db = await database;
    return await db.query(
      'media_attachments',
      where: 'notification_id = ? AND matched = 1',
      whereArgs: [messageId],
    );
  }

  /// Updates a media attachment with its matched notification ID
  Future<int> updateMediaAttachmentMatch(
    int attachmentId,
    int messageId,
  ) async {
    final db = await database;
    return await db.update(
      'media_attachments',
      {'notification_id': messageId, 'matched': 1},
      where: 'id = ?',
      whereArgs: [attachmentId],
    );
  }

  /// Gets a single message by ID
  Future<MessageModel?> getMessageById(int id) async {
    final db = await database;
    final result = await db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (result.isEmpty) return null;
    return MessageModel.fromMap(result.first);
  }

  /// Updates the mediaPath of a message when a SAF file is successfully matched.
  /// Enforces 1-to-1 uniqueness: a mediaPath can never be assigned to more than one message.
  /// When [expectedSender] is provided, validates that the message belongs to that sender.
  Future<int> updateMessageMediaPath(
    int messageId,
    String mediaPath, [
    String? expectedSender,
  ]) async {
    final db = await database;

    if (expectedSender != null && expectedSender.trim().isNotEmpty) {
      final msg = await db.query(
        'messages',
        columns: ['sender', 'senderName'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (msg.isNotEmpty) {
        final s = (msg.first['sender'] as String? ?? '').trim().toLowerCase();
        final sn = (msg.first['senderName'] as String? ?? '')
            .trim()
            .toLowerCase();
        final es = expectedSender.trim().toLowerCase();
        if (s != es && sn != es) {
          debugPrint(
            '[DatabaseHelper] Cross-chat rejected: msg #$messageId is for "$s", not "$expectedSender"',
          );
          return 0;
        }
      }
    }

    // Check if another message already has this mediaPath
    final existing = await db.query(
      'messages',
      where: 'mediaPath = ? AND id != ?',
      whereArgs: [mediaPath, messageId],
    );
    if (existing.isNotEmpty) {
      debugPrint(
        '[DatabaseHelper] mediaPath $mediaPath already used by msg #${existing.first['id']}, skipping duplicate link',
      );
      return 0;
    }
    return await db.update(
      'messages',
      {'mediaPath': mediaPath},
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  /// Fast check: returns true if this filePath is already set as mediaPath on ANY
  /// message in the DB. Used as an O(1) dedup guard in _checkForNewMedia() to skip
  /// TimestampMatcher queries for files already linked natively by matchAndLinkMedia().
  Future<bool> isMediaPathLinked(String filePath) async {
    if (filePath.isEmpty) return false;
    try {
      final db = await database;
      final result = await db.rawQuery(
        'SELECT 1 FROM messages WHERE mediaPath = ? LIMIT 1',
        [filePath],
      );
      return result.isNotEmpty;
    } catch (e) {
      debugPrint('[DatabaseHelper] isMediaPathLinked error: $e');
      return false;
    }
  }

  /// Removes matched attachments that no longer have a valid message
  Future<int> cleanOrphanedMediaAttachments() async {
    final db = await database;
    return await db.rawDelete('''
      DELETE FROM media_attachments 
      WHERE matched = 1 AND notification_id NOT IN (SELECT id FROM messages)
    ''');
  }

  /// Gets sender-unknown media_attachments (sender_name = '', matched = 0).
  /// These are files captured by ContentObserver before their notification arrived,
  /// stored by matchAndLinkMedia's early-return path. Processed by reconcileNoSenderMedia()
  /// using Option 2 unambiguous single-candidate matching.
  Future<List<Map<String, dynamic>>> getUnmatchedNoSenderMedia() async {
    final db = await database;
    return await db.rawQuery('''
      SELECT id, notification_id, media_type, file_path, original_uri, sender_name, captured_at, matched
      FROM media_attachments
      WHERE matched = 0
        AND (sender_name IS NULL OR sender_name = '')
        AND file_path NOT IN (SELECT mediaPath FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != '')
      ORDER BY captured_at DESC
      LIMIT 50
    ''');
  }

  /// TTL cleanup: removes matched=0 media_attachments older than 48 hours.
  ///
  /// These are files that were never claimed by any notification after 48 h —
  /// either the message was deleted, the notification was permanently missed,
  /// or the file was a spurious ContentObserver trigger with no corresponding
  /// WhatsApp activity. Deletes both the DB rows and the physical files from
  /// private storage so disk space is reclaimed.
  ///
  /// Safety: only deletes files NOT referenced by any message's mediaPath,
  /// so linked media is never affected.
  void _addPathVariants(Set<String> paths, String? path) {
    if (path == null || path.isEmpty) return;
    paths.add(path);
    final f = File(path);
    paths.add(f.absolute.path);
    try {
      if (f.existsSync()) {
        paths.add(f.resolveSymbolicLinksSync());
      }
    } catch (_) {}
  }

  bool _isProtectedPath(String path, Set<String> protectedPaths) {
    if (protectedPaths.contains(path)) return true;
    final f = File(path);
    if (protectedPaths.contains(f.absolute.path)) return true;
    try {
      if (f.existsSync() &&
          protectedPaths.contains(f.resolveSymbolicLinksSync())) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<int> cleanOrphanedUnmatchedAttachments() async {
    try {
      final db = await database;
      final cutoffMs =
          DateTime.now().millisecondsSinceEpoch - (48 * 60 * 60 * 1000);

      // Collect all raw + canonical paths referenced by any message or saved attachment
      final protectedPaths = <String>{};
      final linkedRows = await db.rawQuery('''
        SELECT mediaPath AS path FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != ''
        UNION
        SELECT ma.file_path AS path FROM media_attachments ma
        JOIN messages m ON ma.notification_id = m.id
        WHERE m.isSaved = 1 AND ma.file_path IS NOT NULL AND ma.file_path != ''
      ''');
      for (final r in linkedRows) {
        _addPathVariants(protectedPaths, r['path'] as String?);
      }

      // Collect unmatched attachment rows older than cutoff
      final rows = await db.rawQuery(
        '''
        SELECT id, file_path FROM media_attachments
        WHERE matched = 0
          AND captured_at < ?
          AND (notification_id IS NULL OR notification_id NOT IN (
            SELECT id FROM messages WHERE isSaved = 1
          ))
      ''',
        [cutoffMs],
      );

      final idsToDelete = <int>[];
      int deletedFiles = 0;
      for (final row in rows) {
        final id = (row['id'] as num?)?.toInt();
        final path = row['file_path'] as String? ?? '';
        if (path.isNotEmpty && _isProtectedPath(path, protectedPaths)) {
          continue;
        }
        if (path.isNotEmpty) {
          try {
            final f = File(path);
            if (await f.exists()) {
              await f.delete();
              deletedFiles++;
            }
          } catch (_) {}
        }
        if (id != null) {
          idsToDelete.add(id);
        }
      }

      int deletedRows = 0;
      if (idsToDelete.isNotEmpty) {
        final placeholders = List.filled(idsToDelete.length, '?').join(',');
        deletedRows = await db.rawDelete(
          'DELETE FROM media_attachments WHERE id IN ($placeholders)',
          idsToDelete,
        );
      }

      if (deletedRows > 0) {
        debugPrint(
          '[DatabaseHelper] TTL: purged $deletedRows orphaned media_attachments, $deletedFiles physical files',
        );
      }
      return deletedRows;
    } catch (e) {
      debugPrint(
        '[DatabaseHelper] cleanOrphanedUnmatchedAttachments error: $e',
      );
      return 0;
    }
  }

  /// One-time cleanup for any historically corrupted or cross-linked media.
  /// Protected by a run-once guard: will silently skip if already running or
  /// if run less than 5 minutes ago, to prevent concurrent DB lock errors.
  Future<void> cleanupCorruptedMediaLinks([Database? existingDb]) async {
    // Guard: skip if already running (e.g. called from HomeScreen while native
    // service is also running it on connect)
    if (_cleanupRunning) {
      debugPrint(
        '[DatabaseHelper] cleanupCorruptedMediaLinks skipped (already running)',
      );
      return;
    }
    final now = DateTime.now();
    if (_lastCleanupRun != null &&
        now.difference(_lastCleanupRun!) < _cleanupMinInterval) {
      debugPrint(
        '[DatabaseHelper] cleanupCorruptedMediaLinks skipped (ran ${now.difference(_lastCleanupRun!).inSeconds}s ago)',
      );
      return;
    }
    _cleanupRunning = true;
    _lastCleanupRun = now;
    try {
      final db = existingDb ?? await database;
      // 1. Clear mediaPath on emoji reaction messages
      await db.execute('''
        UPDATE messages 
        SET mediaPath = NULL 
        WHERE (message LIKE 'Reacted %' OR message LIKE 'Reacted to %') 
          AND mediaPath IS NOT NULL 
          AND mediaPath != ''
      ''');

      // 1b. Clear mediaPath on call notification messages (e.g. "Missed voice call")
      // WhatsApp call notifications are NOT messages and must NEVER have media attached.
      await db.execute('''
        UPDATE messages 
        SET mediaPath = NULL 
        WHERE ((LOWER(message) LIKE '%call%' 
                AND (LOWER(message) LIKE '%missed%' 
                     OR LOWER(message) LIKE '%incoming%' 
                     OR LOWER(message) LIKE '%ongoing%' 
                     OR LOWER(message) LIKE '%ringing%' 
                     OR LOWER(message) LIKE '%ended%'))
               OR LOWER(message) = 'voice call'
               OR LOWER(message) = 'video call'
               OR LOWER(message) = 'group call')
          AND mediaPath IS NOT NULL 
          AND mediaPath != ''
      ''');

      // 1c. Delete WhatsApp system and security notifications that were mistakenly saved as chat messages
      // (e.g. "Recent WhatsApp login", "WhatsApp Web", "Checking for new messages", etc.)
      await db.execute('''
        DELETE FROM messages 
        WHERE app LIKE '%whatsapp%' 
          AND (
            LOWER(sender) LIKE '%whatsapp login%' 
            OR LOWER(sender) LIKE '%recent whatsapp login%' 
            OR LOWER(sender) LIKE '%recent login%' 
            OR LOWER(sender) = 'whatsapp' 
            OR LOWER(sender) = 'whatsapp web' 
            OR LOWER(sender) = 'whatsapp desktop' 
            OR LOWER(message) LIKE '%logged in to whatsapp%' 
            OR LOWER(message) LIKE '%log in to whatsapp%' 
            OR LOWER(message) LIKE '%checking for new messages%' 
            OR LOWER(message) LIKE '%whatsapp web is currently active%'
            OR LOWER(message) LIKE '%backup in progress%'
          )
      ''');

      // 2. Find any mediaPath that is assigned to more than 1 message
      final duplicates = await db.rawQuery('''
        SELECT mediaPath, COUNT(*) as cnt 
        FROM messages 
        WHERE mediaPath IS NOT NULL AND mediaPath != '' 
        GROUP BY mediaPath 
        HAVING cnt > 1
      ''');

      const mediaKeywords = [
        'photo',
        'video',
        'voice',
        'audio',
        'document',
        'file',
        'sticker',
        'gif',
        '📷',
        '📹',
        '🎥',
        '🎞',
        '🎤',
        '🎙',
        '🎵',
        '📄',
        '📎',
        '.pdf',
        '.doc',
        '.docx',
        '.csv',
        '.xls',
        '.xlsx',
        '.txt',
        '.ppt',
        '.zip',
      ];

      for (final dup in duplicates) {
        final path = dup['mediaPath'] as String?;
        if (path == null || path.isEmpty) continue;

        final rows = await db.query(
          'messages',
          columns: ['id', 'message', 'timestamp', 'isSaved'],
          where: 'mediaPath = ?',
          whereArgs: [path],
          orderBy: 'COALESCE(isSaved, 0) DESC, timestamp ASC',
        );

        if (rows.length <= 1) continue;

        int? winnerId;
        final otherIds = <int>[];

        for (final row in rows) {
          final id = row['id'] as int;
          final isRowSaved = ((row['isSaved'] as num?)?.toInt() ?? 0) == 1;
          final msg = (row['message'] as String? ?? '').toLowerCase().trim();
          final isPlaceholder =
              msg.isEmpty ||
              (!msg.startsWith('reacted ') &&
                  mediaKeywords.any((k) => msg.contains(k)));

          if (winnerId == null && (isRowSaved || isPlaceholder)) {
            winnerId = id;
          } else if (!isRowSaved) {
            otherIds.add(id);
          }
        }

        if (winnerId == null && rows.isNotEmpty) {
          winnerId = rows.first['id'] as int;
          otherIds.clear();
          for (int i = 1; i < rows.length; i++) {
            final isRowSaved =
                ((rows[i]['isSaved'] as num?)?.toInt() ?? 0) == 1;
            if (!isRowSaved) {
              otherIds.add(rows[i]['id'] as int);
            }
          }
        }

        for (final id in otherIds) {
          await db.update(
            'messages',
            {'mediaPath': null},
            where: 'id = ? AND COALESCE(isSaved, 0) = 0',
            whereArgs: [id],
          );
        }
      }

      // 3. Unlink media_attachments that point to cleared messages
      await db.execute('''
        UPDATE media_attachments 
        SET matched = 0, notification_id = NULL 
        WHERE matched = 1 
          AND notification_id IS NOT NULL 
          AND notification_id NOT IN (
            SELECT id FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != ''
          )
      ''');

      // 3b. Unlink cross-chat misattributions where media_attachments sender differs from messages sender
      await db.execute('''
        UPDATE messages 
        SET mediaPath = NULL 
        WHERE COALESCE(isSaved, 0) = 0
          AND id IN (
            SELECT m.id 
            FROM messages m 
            JOIN media_attachments a ON a.file_path = m.mediaPath 
            WHERE COALESCE(m.isSaved, 0) = 0
              AND a.sender_name IS NOT NULL 
              AND a.sender_name != '' 
              AND a.sender_name NOT LIKE '%.%' 
              AND LOWER(TRIM(m.sender)) != LOWER(TRIM(a.sender_name)) 
              AND LOWER(TRIM(m.senderName)) != LOWER(TRIM(a.sender_name))
          )
      ''');

      // 3c. Unlink audio/voice notes where time delta is > 3 minutes (180,000 ms),
      // while preserving direct notification-extracted voice notes (wa_msgmedia_*)
      // and user-saved messages (isSaved = 1).
      await db.execute('''
        UPDATE messages 
        SET mediaPath = NULL 
        WHERE COALESCE(isSaved, 0) = 0
          AND id IN (
            SELECT m.id 
            FROM messages m 
            JOIN media_attachments a ON a.file_path = m.mediaPath 
            WHERE COALESCE(m.isSaved, 0) = 0
              AND (a.media_type = 'audio' OR m.mediaPath LIKE '%.opus')
              AND m.mediaPath NOT LIKE '%wa_msgmedia_%'
              AND ABS(m.timestamp - a.captured_at) > 180000
          )
      ''');

      // 3d. Clear matched media_attachments where notification_id points to message with null mediaPath
      await db.execute('''
        UPDATE media_attachments 
        SET matched = 0, notification_id = NULL 
        WHERE matched = 1 
          AND notification_id IS NOT NULL 
          AND notification_id NOT IN (
            SELECT id FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != ''
          )
      ''');

      // 4. Deduplicate redundant media_attachments entries pointing to the same file_path
      await db.execute('''
        DELETE FROM media_attachments 
        WHERE id NOT IN (
          SELECT MIN(id) 
          FROM media_attachments 
          GROUP BY file_path
        )
      ''');

      // 5. Auto-sync: Mark media_attachments as matched = 1 if their file_path is already assigned in messages
      await db.execute('''
        UPDATE media_attachments
        SET matched = 1,
            notification_id = (SELECT id FROM messages WHERE mediaPath = media_attachments.file_path LIMIT 1)
        WHERE file_path IN (SELECT mediaPath FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != '')
          AND matched = 0
      ''');

      // 6. Auto-reconcile orphaned recent media placeholders (last 24 hours)
      try {
        final recentCutoff = DateTime.now()
            .subtract(const Duration(hours: 24))
            .millisecondsSinceEpoch;
        final unlinkedRows = await db.rawQuery(
          '''
          SELECT id, sender, senderName, message, timestamp 
          FROM messages 
          WHERE (mediaPath IS NULL OR mediaPath = '') 
            AND app LIKE '%whatsapp%' 
            AND timestamp >= ?
            AND message NOT LIKE 'Reacted %'
          ORDER BY timestamp DESC
        ''',
          [recentCutoff],
        );

        for (final row in unlinkedRows) {
          final mId = row['id'] as int;
          final mSender = (row['sender'] as String? ?? '').trim();
          final mSenderName = (row['senderName'] as String? ?? '').trim();
          final mText = (row['message'] as String? ?? '').toLowerCase();
          final mTs = row['timestamp'] as int;

          String? targetType;
          if (mText.contains('photo') ||
              mText.contains('image') ||
              mText.contains('📷') ||
              mText.contains('🖼')) {
            targetType = 'image';
          } else if (mText.contains('video') ||
              mText.contains('📹') ||
              mText.contains('🎥')) {
            targetType = 'video';
          } else if (mText.contains('document') ||
              mText.contains('file') ||
              mText.contains('📄') ||
              mText.contains('📎')) {
            targetType = 'document';
          }
          if (targetType == null) continue;

          final attachRows = await db.rawQuery(
            '''
            SELECT id, file_path, sender_name 
            FROM media_attachments 
            WHERE matched = 0 
              AND media_type = ?
              AND (sender_name IS NULL OR sender_name = '' OR sender_name LIKE '%.%' OR LOWER(TRIM(sender_name)) = LOWER(?) OR LOWER(TRIM(sender_name)) = LOWER(?))
              AND file_path NOT IN (SELECT mediaPath FROM messages WHERE mediaPath IS NOT NULL AND mediaPath != '')
            ORDER BY ABS(captured_at - ?) ASC 
            LIMIT 1
          ''',
            [targetType, mSender, mSenderName, mTs],
          );

          if (attachRows.isNotEmpty) {
            final aId = attachRows.first['id'] as int;
            final fPath = attachRows.first['file_path'] as String;
            if (File(fPath).existsSync() && File(fPath).lengthSync() > 0) {
              await db.execute(
                'UPDATE messages SET mediaPath = ? WHERE id = ?',
                [fPath, mId],
              );
              await db.execute(
                'UPDATE media_attachments SET matched = 1, notification_id = ?, sender_name = ? WHERE id = ?',
                [mId, mSender, aId],
              );
              debugPrint(
                '[DatabaseHelper] Auto-reconciled orphaned $targetType $fPath -> message #$mId ($mSender)',
              );
            }
          }
        }
      } catch (e) {
        debugPrint('[DatabaseHelper] Auto-reconcile orphaned media error: $e');
      }

      debugPrint('[DatabaseHelper] Completed cleanupCorruptedMediaLinks');
    } catch (e) {
      debugPrint('[DatabaseHelper] cleanupCorruptedMediaLinks error: $e');
    } finally {
      _cleanupRunning = false;
    }
  }

  Future<void> close() async {
    final db = await database;
    await db.close();
  }

  // ══════════════════════════════════════════════════════════════════════
  // CALL RECORDINGS (v10 — Call Recorder Module, isolated from messages)
  // ══════════════════════════════════════════════════════════════════════

  /// Creates the call_recordings table and indexes if they do not yet exist.
  Future<void> _createCallRecordingsTable(Database db) async {
    await db.execute('''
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
    await db.execute('''
      CREATE UNIQUE INDEX IF NOT EXISTS idx_call_recordings_uri
      ON call_recordings(media_uri)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_call_recordings_created
      ON call_recordings(created_at DESC)
    ''');
  }

  Future<void> _ensureCallRecordingsExtraColumns(Database db) async {
    if (_callRecordingsExtraColsChecked) return;
    try {
      final cols = await db.rawQuery('PRAGMA table_info(call_recordings)');
      final colNames = cols.map((c) => c['name']?.toString() ?? '').toSet();
      if (!colNames.contains('note')) {
        await db.execute('ALTER TABLE call_recordings ADD COLUMN note TEXT');
      }
      if (!colNames.contains('is_trashed')) {
        await db.execute(
          'ALTER TABLE call_recordings ADD COLUMN is_trashed INTEGER NOT NULL DEFAULT 0',
        );
      }
      if (!colNames.contains('trashed_at')) {
        await db.execute(
          'ALTER TABLE call_recordings ADD COLUMN trashed_at INTEGER',
        );
      }
      _callRecordingsExtraColsChecked = true;
    } catch (e) {
      debugPrint('[DatabaseHelper] _ensureCallRecordingsExtraColumns skipped: $e');
    }
  }

  /// Queries call recordings from SQLite ordered newest-first.
  /// Excludes trashed items unless [includeTrashed] is true.
  Future<List<Map<String, dynamic>>> getCallRecordings({
    String? mode,
    bool includeTrashed = false,
  }) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    final trashedClause = includeTrashed ? '' : 'COALESCE(is_trashed, 0) = 0';
    if (mode != null && mode.isNotEmpty) {
      final where = trashedClause.isEmpty
          ? 'mode = ?'
          : '$trashedClause AND mode = ?';
      return db.query(
        'call_recordings',
        where: where,
        whereArgs: [mode],
        orderBy: 'created_at DESC',
      );
    }
    return db.query(
      'call_recordings',
      where: trashedClause.isEmpty ? null : trashedClause,
      orderBy: 'created_at DESC',
    );
  }

  /// Returns only call recordings currently in the Call Recordings Trash.
  Future<List<Map<String, dynamic>>> getTrashedCallRecordings() async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    return db.query(
      'call_recordings',
      where: 'COALESCE(is_trashed, 0) = 1',
      orderBy: 'COALESCE(trashed_at, created_at) DESC',
    );
  }

  /// Returns trashed call recordings whose `trashed_at` (or `created_at` fallback)
  /// is at least [retention] old (default 24 hours).
  Future<List<Map<String, dynamic>>> getExpiredTrashedCallRecordings({
    Duration retention = const Duration(hours: 24),
  }) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    final cutoffMs = DateTime.now().subtract(retention).millisecondsSinceEpoch;
    return db.query(
      'call_recordings',
      where:
          'COALESCE(is_trashed, 0) = 1 AND COALESCE(trashed_at, created_at) <= ?',
      whereArgs: [cutoffMs],
      orderBy: 'COALESCE(trashed_at, created_at) ASC',
    );
  }

  /// Returns IDs of call recordings currently in Call Recordings Trash.
  Future<Set<int>> getTrashedCallRecordingIds() async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    final rows = await db.query(
      'call_recordings',
      columns: ['id'],
      where: 'COALESCE(is_trashed, 0) = 1',
    );
    return rows
        .map((r) => (r['id'] as num?)?.toInt())
        .whereType<int>()
        .toSet();
  }

  /// Soft-deletes a call recording by moving it into Call Recordings Trash.
  Future<int> moveCallRecordingToTrash(int id, {int? trashedAtMs}) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    return db.update(
      'call_recordings',
      {
        'is_trashed': 1,
        'trashed_at': trashedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Restores a call recording from Call Recordings Trash back to the main list.
  Future<int> restoreCallRecordingFromTrash(int id) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    return db.update(
      'call_recordings',
      {'is_trashed': 0, 'trashed_at': null},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Persists or clears the user note on a call recording by [id].
  Future<int> updateCallRecordingNote(int id, String? note) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    final trimmed = note?.trim();
    return db.update(
      'call_recordings',
      {'note': (trimmed == null || trimmed.isEmpty) ? null : trimmed},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Returns a lookup map of call recording `id -> note` for non-empty notes.
  Future<Map<int, String>> getCallRecordingNotesById() async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    final rows = await db.query(
      'call_recordings',
      columns: ['id', 'note'],
      where: "note IS NOT NULL AND TRIM(note) != ''",
    );
    final result = <int, String>{};
    for (final row in rows) {
      final id = (row['id'] as num?)?.toInt();
      final note = row['note'] as String?;
      if (id != null && note != null && note.trim().isNotEmpty) {
        result[id] = note;
      }
    }
    return result;
  }

  /// Updates `display_name` directly in SQLite (used as desktop/FFI fallback when
  /// the Android MediaStore rename channel is unavailable).
  Future<int> updateCallRecordingDisplayName(int id, String displayName) async {
    final db = await database;
    await _ensureCallRecordingsExtraColumns(db);
    return db.update(
      'call_recordings',
      {'display_name': displayName},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Calculates total bytes used by call recordings tracked in SQLite.
  Future<int> getCallRecordingsTotalBytes() async {
    final db = await database;
    final res = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) AS total_bytes FROM call_recordings',
    );
    if (res.isEmpty) return 0;
    return (res.first['total_bytes'] as num? ?? 0).toInt();
  }

  /// Returns unsynced call recordings so a future Google Drive / SAF backup job
  /// can upload new recordings and mark them synced via [markCallRecordingBackupSynced].
  Future<List<Map<String, dynamic>>> getUnsyncedCallRecordings() async {
    final db = await database;
    return db.query(
      'call_recordings',
      where: 'backup_synced = 0',
      orderBy: 'created_at ASC',
    );
  }

  /// Marks a call recording as backed up to external/cloud storage.
  Future<int> markCallRecordingBackupSynced(
    int id, {
    bool synced = true,
  }) async {
    final db = await database;
    return db.update(
      'call_recordings',
      {'backup_synced': synced ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Returns call recordings whose `created_at` is strictly older than [retentionDays].
  Future<List<Map<String, dynamic>>> getExpiredCallRecordings({
    int retentionDays = 15,
  }) async {
    final db = await database;
    final cutoffMs = DateTime.now()
        .subtract(Duration(days: retentionDays))
        .millisecondsSinceEpoch;
    return db.query(
      'call_recordings',
      where: 'created_at < ?',
      whereArgs: [cutoffMs],
      orderBy: 'created_at ASC',
    );
  }

  /// Removes a single row from `call_recordings` by [id].
  Future<int> deleteCallRecordingRow(int id) async {
    final db = await database;
    return db.delete('call_recordings', where: 'id = ?', whereArgs: [id]);
  }

  /// Returns aggregated byte sizes and counts for voice & video call recordings.
  Future<Map<String, int>> getCallRecordingsStorageBreakdown() async {
    final db = await database;
    final res = await db.rawQuery('''
      SELECT
        COALESCE(SUM(size_bytes), 0) AS totalBytes,
        COALESCE(SUM(CASE WHEN LOWER(mode) = 'voice' THEN size_bytes ELSE 0 END), 0) AS voiceBytes,
        COALESCE(SUM(CASE WHEN LOWER(mode) = 'video' THEN size_bytes ELSE 0 END), 0) AS videoBytes,
        COUNT(*) AS totalCount,
        COALESCE(SUM(CASE WHEN LOWER(mode) = 'voice' THEN 1 ELSE 0 END), 0) AS voiceCount,
        COALESCE(SUM(CASE WHEN LOWER(mode) = 'video' THEN 1 ELSE 0 END), 0) AS videoCount
      FROM call_recordings
    ''');
    final row = res.isNotEmpty ? res.first : const {};
    return {
      'totalBytes': (row['totalBytes'] as num? ?? 0).toInt(),
      'voiceBytes': (row['voiceBytes'] as num? ?? 0).toInt(),
      'videoBytes': (row['videoBytes'] as num? ?? 0).toInt(),
      'totalCount': (row['totalCount'] as num? ?? 0).toInt(),
      'voiceCount': (row['voiceCount'] as num? ?? 0).toInt(),
      'videoCount': (row['videoCount'] as num? ?? 0).toInt(),
    };
  }

  // ══════════════════════════════════════════════════════════════════════
  // STATS DASHBOARD
  // ══════════════════════════════════════════════════════════════════════

  /// Aggregates dashboard analytics for the Stats Dashboard screen.
  ///
  /// Returns a map containing:
  /// - `summary`: overall KPI counts (`totalMessages`, `unreadMessages`,
  ///   `totalContacts`, `mediaMessages`, `whatsappCount`, `instagramCount`,
  ///   `callRecordingsCount`)
  /// - `messagesPerDay`: list of daily buckets for the last [days] days,
  ///   each containing `date`, `dayKey`, `total`, `whatsapp`, `instagram`, `other`
  /// - `topContacts`: up to 10 most active `(sender, app)` conversations
  /// - `hourlyDistribution`: 24-element list indexed by local hour `0..23`
  Future<Map<String, dynamic>> getDashboardStats({
    int days = 7,
    String? appFilter,
  }) async {
    final db = await database;
    final safeDays = days.clamp(1, 365);

    String appCondition = '';
    final List<Object?> appArgs = [];
    if (appFilter != null && appFilter.trim().isNotEmpty) {
      final lower = appFilter.trim().toLowerCase();
      if (lower.contains('whatsapp')) {
        appCondition = " AND LOWER(app) LIKE '%whatsapp%'";
      } else if (lower.contains('instagram')) {
        appCondition = " AND LOWER(app) LIKE '%instagram%'";
      } else {
        appCondition = ' AND app = ?';
        appArgs.add(appFilter.trim());
      }
    }

    // 1. Summary KPIs
    final summaryRows = await db.rawQuery('''
      SELECT
        COUNT(*) AS totalMessages,
        COALESCE(SUM(CASE WHEN isRead = 0 THEN 1 ELSE 0 END), 0) AS unreadMessages,
        COUNT(DISTINCT sender) AS totalContacts,
        COALESCE(SUM(CASE WHEN mediaPath IS NOT NULL AND mediaPath != '' THEN 1 ELSE 0 END), 0) AS mediaMessages,
        COALESCE(SUM(CASE WHEN LOWER(app) LIKE '%whatsapp%' THEN 1 ELSE 0 END), 0) AS whatsappCount,
        COALESCE(SUM(CASE WHEN LOWER(app) LIKE '%instagram%' THEN 1 ELSE 0 END), 0) AS instagramCount
      FROM messages
      WHERE isDeleted = 0$appCondition
    ''', appArgs);

    int callRecordingsCount = 0;
    try {
      final callRows = await db.rawQuery(
        'SELECT COUNT(*) AS cnt FROM call_recordings',
      );
      if (callRows.isNotEmpty) {
        callRecordingsCount = (callRows.first['cnt'] as num? ?? 0).toInt();
      }
    } catch (_) {
      // call_recordings may not exist on legacy fixtures
    }

    final summaryRow = summaryRows.isNotEmpty ? summaryRows.first : const {};
    final summary = <String, int>{
      'totalMessages': (summaryRow['totalMessages'] as num? ?? 0).toInt(),
      'unreadMessages': (summaryRow['unreadMessages'] as num? ?? 0).toInt(),
      'totalContacts': (summaryRow['totalContacts'] as num? ?? 0).toInt(),
      'mediaMessages': (summaryRow['mediaMessages'] as num? ?? 0).toInt(),
      'whatsappCount': (summaryRow['whatsappCount'] as num? ?? 0).toInt(),
      'instagramCount': (summaryRow['instagramCount'] as num? ?? 0).toInt(),
      'callRecordingsCount': callRecordingsCount,
    };

    // 2. Messages Per Day (calendar-aligned local days)
    final now = DateTime.now();
    final todayMidnight = DateTime(now.year, now.month, now.day);
    final startDay = todayMidnight.subtract(Duration(days: safeDays - 1));
    final cutoffMs = startDay.millisecondsSinceEpoch;

    final dayBuckets = <String, Map<String, dynamic>>{};
    final dayKeys = <String>[];
    for (int i = 0; i < safeDays; i++) {
      final d = startDay.add(Duration(days: i));
      final key =
          '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      dayKeys.add(key);
      dayBuckets[key] = {
        'date': d,
        'dayKey': key,
        'total': 0,
        'whatsapp': 0,
        'instagram': 0,
        'other': 0,
      };
    }

    final recentRows = await db.rawQuery(
      '''
      SELECT timestamp, app
      FROM messages
      WHERE isDeleted = 0 AND timestamp >= ?$appCondition
      ORDER BY timestamp ASC
      ''',
      [cutoffMs, ...appArgs],
    );

    for (final row in recentRows) {
      final ts = (row['timestamp'] as num? ?? 0).toInt();
      if (ts <= 0) continue;
      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final key =
          '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      final bucket = dayBuckets[key];
      if (bucket == null) continue;

      bucket['total'] = (bucket['total'] as int) + 1;
      final appLower = (row['app'] as String? ?? '').toLowerCase();
      if (appLower.contains('whatsapp')) {
        bucket['whatsapp'] = (bucket['whatsapp'] as int) + 1;
      } else if (appLower.contains('instagram')) {
        bucket['instagram'] = (bucket['instagram'] as int) + 1;
      } else {
        bucket['other'] = (bucket['other'] as int) + 1;
      }
    }

    final messagesPerDay = dayKeys.map((k) => dayBuckets[k]!).toList();

    // 3. Top Contacts (up to 10 conversations)
    final topContactRows = await db.rawQuery('''
      SELECT
        sender,
        app,
        COUNT(*) AS messageCount,
        COALESCE(SUM(CASE WHEN isRead = 0 THEN 1 ELSE 0 END), 0) AS unreadCount,
        COALESCE(SUM(CASE WHEN mediaPath IS NOT NULL AND mediaPath != '' THEN 1 ELSE 0 END), 0) AS mediaCount,
        MAX(timestamp) AS lastTimestamp,
        MAX(isGroupChat) AS isGroupChat,
        (SELECT m2.avatarPath FROM messages m2
         WHERE m2.sender = messages.sender AND m2.app = messages.app
           AND m2.isDeleted = 0 AND m2.avatarPath IS NOT NULL AND m2.avatarPath != ''
         ORDER BY m2.timestamp DESC LIMIT 1) AS avatarPath
      FROM messages
      WHERE isDeleted = 0$appCondition
      GROUP BY sender, app
      ORDER BY messageCount DESC, lastTimestamp DESC
      LIMIT 10
    ''', appArgs);

    final topContacts = topContactRows
        .map(
          (row) => <String, dynamic>{
            'sender': (row['sender'] as String? ?? '').trim(),
            'app': row['app'] as String? ?? '',
            'messageCount': (row['messageCount'] as num? ?? 0).toInt(),
            'unreadCount': (row['unreadCount'] as num? ?? 0).toInt(),
            'mediaCount': (row['mediaCount'] as num? ?? 0).toInt(),
            'lastTimestamp': (row['lastTimestamp'] as num? ?? 0).toInt(),
            'isGroupChat': (row['isGroupChat'] as num? ?? 0).toInt() == 1,
            'avatarPath': row['avatarPath'] as String?,
          },
        )
        .toList();

    // 4. Peak Activity by Hour of Day (0..23 local time)
    final hourlyDistribution = List<int>.filled(24, 0);
    final allTimestampRows = await db.rawQuery(
      '''
      SELECT timestamp
      FROM messages
      WHERE isDeleted = 0$appCondition
      ''',
      appArgs,
    );
    for (final row in allTimestampRows) {
      final ts = (row['timestamp'] as num? ?? 0).toInt();
      if (ts <= 0) continue;
      final hour = DateTime.fromMillisecondsSinceEpoch(ts).hour;
      if (hour >= 0 && hour < 24) {
        hourlyDistribution[hour]++;
      }
    }

    return {
      'summary': summary,
      'messagesPerDay': messagesPerDay,
      'topContacts': topContacts,
      'hourlyDistribution': hourlyDistribution,
    };
  }

  // ══════════════════════════════════════════════════════════════════════
  // ALL-NOTIFICATIONS 24-HOUR HISTORY (v11 / v12)
  // ══════════════════════════════════════════════════════════════════════

  /// Retention window for the all-notifications history archive (24 hours).
  static const int notificationHistoryRetentionMs = 24 * 60 * 60 * 1000;

  Future<void> _createNotificationHistoryTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notification_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        package_name TEXT NOT NULL,
        app_name TEXT NOT NULL,
        title TEXT NOT NULL,
        text TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        notification_key TEXT,
        app_icon_path TEXT,
        avatar_path TEXT,
        picture_path TEXT
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_notif_history_ts
      ON notification_history(timestamp DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_notif_history_pkg_ts
      ON notification_history(package_name, timestamp DESC)
    ''');
  }

  Future<void> _ensureNotificationHistoryColumns(Database db) async {
    try {
      final info = await db.rawQuery('PRAGMA table_info(notification_history)');
      final existing = info
          .map((row) => row['name'] as String?)
          .whereType<String>()
          .toSet();
      for (final col in const ['app_icon_path', 'avatar_path', 'picture_path']) {
        if (!existing.contains(col)) {
          await db.execute(
            'ALTER TABLE notification_history ADD COLUMN $col TEXT',
          );
        }
      }
    } catch (e) {
      debugPrint('[DatabaseHelper] _ensureNotificationHistoryColumns error: $e');
    }
  }

  void _deleteHistoryMediaFiles(Iterable<Map<String, Object?>> rows) {
    for (final row in rows) {
      for (final key in const ['avatar_path', 'picture_path']) {
        final path = row[key] as String?;
        if (path != null && path.isNotEmpty) {
          try {
            final file = File(path);
            if (file.existsSync()) {
              file.deleteSync();
            }
          } catch (_) {}
        }
      }
    }
  }

  /// Removes notification history entries and their per-notification media files
  /// older than 24 hours from [now] (preserving shared app icons).
  Future<int> pruneExpiredNotificationHistory({DateTime? now}) async {
    final db = await database;
    final cutoffMs =
        (now ?? DateTime.now()).millisecondsSinceEpoch -
        notificationHistoryRetentionMs;
    final expiredRows = await db.query(
      'notification_history',
      columns: ['avatar_path', 'picture_path'],
      where: 'timestamp < ?',
      whereArgs: [cutoffMs],
    );
    _deleteHistoryMediaFiles(expiredRows);
    return db.delete(
      'notification_history',
      where: 'timestamp < ?',
      whereArgs: [cutoffMs],
    );
  }

  /// Inserts a notification history row (with ±5s dedup on package/title/text,
  /// updating missing media paths on follow-up updates).
  Future<int> insertNotificationHistory(NotificationHistoryItem item) async {
    final db = await database;
    final tsMs = item.timestamp.millisecondsSinceEpoch;
    final existing = await db.query(
      'notification_history',
      columns: ['id', 'app_icon_path', 'avatar_path', 'picture_path'],
      where:
          'package_name = ? AND title = ? AND text = ? AND timestamp BETWEEN ? AND ?',
      whereArgs: [
        item.packageName,
        item.title,
        item.text,
        tsMs - 5000,
        tsMs + 5000,
      ],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      final row = existing.first;
      final existingId = (row['id'] as num).toInt();
      final updates = <String, Object?>{};
      final existingAppIcon = row['app_icon_path'] as String?;
      final existingAvatar = row['avatar_path'] as String?;
      final existingPicture = row['picture_path'] as String?;

      if ((existingAppIcon == null || existingAppIcon.isEmpty) &&
          item.appIconPath != null &&
          item.appIconPath!.isNotEmpty) {
        updates['app_icon_path'] = item.appIconPath;
      }
      if ((existingAvatar == null || existingAvatar.isEmpty) &&
          item.avatarPath != null &&
          item.avatarPath!.isNotEmpty) {
        updates['avatar_path'] = item.avatarPath;
      }
      if ((existingPicture == null || existingPicture.isEmpty) &&
          item.picturePath != null &&
          item.picturePath!.isNotEmpty) {
        updates['picture_path'] = item.picturePath;
      }
      if (updates.isNotEmpty) {
        await db.update(
          'notification_history',
          updates,
          where: 'id = ?',
          whereArgs: [existingId],
        );
      }
      return existingId;
    }
    return db.insert('notification_history', item.toMap());
  }

  /// Returns notifications from the last 24 hours (pruning older rows and their
  /// media files first), optionally filtered by [packageName] and/or [searchQuery].
  Future<List<NotificationHistoryItem>> getNotificationHistory24h({
    String? packageName,
    String? searchQuery,
    int limit = 500,
    DateTime? now,
  }) async {
    final db = await database;
    final referenceNow = now ?? DateTime.now();
    final cutoffMs =
        referenceNow.millisecondsSinceEpoch - notificationHistoryRetentionMs;

    final expiredRows = await db.query(
      'notification_history',
      columns: ['avatar_path', 'picture_path'],
      where: 'timestamp < ?',
      whereArgs: [cutoffMs],
    );
    _deleteHistoryMediaFiles(expiredRows);
    await db.delete(
      'notification_history',
      where: 'timestamp < ?',
      whereArgs: [cutoffMs],
    );

    final whereParts = <String>['timestamp >= ?'];
    final whereArgs = <Object?>[cutoffMs];

    if (packageName != null && packageName.isNotEmpty) {
      whereParts.add('package_name = ?');
      whereArgs.add(packageName);
    }

    final cleanQuery = searchQuery?.trim() ?? '';
    if (cleanQuery.isNotEmpty) {
      final likePattern = '%$cleanQuery%';
      whereParts.add(
        '(app_name LIKE ? OR title LIKE ? OR text LIKE ?)',
      );
      whereArgs.addAll([likePattern, likePattern, likePattern]);
    }

    final rows = await db.query(
      'notification_history',
      where: whereParts.join(' AND '),
      whereArgs: whereArgs,
      orderBy: 'timestamp DESC, id DESC',
      limit: limit,
    );

    return rows.map(NotificationHistoryItem.fromMap).toList();
  }

  /// Returns per-app notification counts for the last 24 hours.
  Future<List<Map<String, dynamic>>> getNotificationHistoryApps24h({
    DateTime? now,
  }) async {
    final db = await database;
    final cutoffMs =
        (now ?? DateTime.now()).millisecondsSinceEpoch -
        notificationHistoryRetentionMs;

    final rows = await db.rawQuery(
      '''
      SELECT package_name, MAX(app_name) AS app_name, MAX(app_icon_path) AS app_icon_path, COUNT(*) AS cnt
      FROM notification_history
      WHERE timestamp >= ?
      GROUP BY package_name
      ORDER BY cnt DESC, app_name ASC
      ''',
      [cutoffMs],
    );

    return rows
        .map(
          (row) => <String, dynamic>{
            'packageName': row['package_name'] as String? ?? '',
            'appName': row['app_name'] as String? ?? '',
            'appIconPath': row['app_icon_path'] as String?,
            'count': (row['cnt'] as num? ?? 0).toInt(),
          },
        )
        .toList();
  }

  /// Returns total notification count in the last 24 hours.
  Future<int> getNotificationHistoryCount24h({DateTime? now}) async {
    final db = await database;
    final cutoffMs =
        (now ?? DateTime.now()).millisecondsSinceEpoch -
        notificationHistoryRetentionMs;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM notification_history WHERE timestamp >= ?',
      [cutoffMs],
    );
    if (rows.isEmpty) return 0;
    return (rows.first['cnt'] as num? ?? 0).toInt();
  }

  Future<int> deleteNotificationHistoryItem(int id) async {
    final db = await database;
    final rows = await db.query(
      'notification_history',
      columns: ['avatar_path', 'picture_path'],
      where: 'id = ?',
      whereArgs: [id],
    );
    _deleteHistoryMediaFiles(rows);
    return db.delete(
      'notification_history',
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<int> clearNotificationHistory() async {
    final db = await database;
    final rows = await db.query(
      'notification_history',
      columns: ['avatar_path', 'picture_path'],
    );
    _deleteHistoryMediaFiles(rows);
    return db.delete('notification_history');
  }

  Future<MessageModel> _decryptMessageIfNeeded(
    MessageModel msg,
    bool isEncrypted,
  ) async {
    if (!isEncrypted) return msg;
    try {
      final decrypted = await _encryptionService.decrypt(msg.message);
      return MessageModel(
        id: msg.id,
        sender: msg.sender,
        message: decrypted,
        app: msg.app,
        timestamp: msg.timestamp,
        isDeleted: msg.isDeleted,
        isRead: msg.isRead,
        isSaved: msg.isSaved,
        senderName: msg.senderName,
        isGroupChat: msg.isGroupChat,
        avatarPath: msg.avatarPath,
        mediaPath: msg.mediaPath,
        isOutgoing: msg.isOutgoing,
      );
    } catch (_) {
      return msg;
    }
  }

  /// Returns all non-deleted archived media messages across every conversation,
  /// ordered newest-first, optionally filtered by timestamp bounds and app.
  Future<List<MessageModel>> getAllMediaMessages({
    int? startMs,
    int? endMs,
    String? appFilter,
  }) async {
    final db = await database;
    final conditions = <String>[
      'isDeleted = 0',
      'mediaPath IS NOT NULL',
      "mediaPath != ''",
    ];
    final whereArgs = <Object?>[];

    if (startMs != null) {
      conditions.add('timestamp >= ?');
      whereArgs.add(startMs);
    }
    if (endMs != null) {
      conditions.add('timestamp <= ?');
      whereArgs.add(endMs);
    }
    final cleanApp = appFilter?.trim().toLowerCase();
    if (cleanApp != null && cleanApp.isNotEmpty) {
      conditions.add('LOWER(app) LIKE ?');
      whereArgs.add('%$cleanApp%');
    }

    final rows = await db.rawQuery('''
      SELECT *
      FROM messages
      WHERE ${conditions.join(' AND ')}
      GROUP BY timestamp, message, mediaPath
      ORDER BY timestamp DESC
      ''', whereArgs);

    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    if (isEncrypted) {
      await _encryptionService.initializeEncryption();
    }

    final results = <MessageModel>[];
    for (final row in rows) {
      final model = MessageModel.fromMap(row);
      results.add(await _decryptMessageIfNeeded(model, isEncrypted));
    }
    return results;
  }

  /// Returns non-deleted messages across every conversation that contain
  /// `http://`, `https://`, or `www.` URLs, ordered newest-first.
  Future<List<MessageModel>> getAllLinkCandidateMessages({
    int? startMs,
    int? endMs,
    String? appFilter,
  }) async {
    final db = await database;
    final conditions = <String>['isDeleted = 0'];
    final whereArgs = <Object?>[];

    if (startMs != null) {
      conditions.add('timestamp >= ?');
      whereArgs.add(startMs);
    }
    if (endMs != null) {
      conditions.add('timestamp <= ?');
      whereArgs.add(endMs);
    }
    final cleanApp = appFilter?.trim().toLowerCase();
    if (cleanApp != null && cleanApp.isNotEmpty) {
      conditions.add('LOWER(app) LIKE ?');
      whereArgs.add('%$cleanApp%');
    }

    final isEncrypted = await _encryptionService.isEncryptionEnabled();
    if (!isEncrypted) {
      conditions.add(
        "(LOWER(message) LIKE '%http://%' OR LOWER(message) LIKE '%https://%' OR LOWER(message) LIKE '%www.%')",
      );
      final rows = await db.rawQuery('''
        SELECT *
        FROM messages
        WHERE ${conditions.join(' AND ')}
        GROUP BY sender, app, timestamp, message
        ORDER BY timestamp DESC
        ''', whereArgs);
      return rows.map((row) => MessageModel.fromMap(row)).toList();
    }

    await _encryptionService.initializeEncryption();
    final rows = await db.query(
      'messages',
      where: conditions.join(' AND '),
      whereArgs: whereArgs,
      orderBy: 'timestamp DESC',
    );

    final results = <MessageModel>[];
    final seen = <String>{};
    for (final row in rows) {
      final decryptedModel = await _decryptMessageIfNeeded(
        MessageModel.fromMap(row),
        true,
      );
      final lower = decryptedModel.message.toLowerCase();
      if (!lower.contains('http://') &&
          !lower.contains('https://') &&
          !lower.contains('www.')) {
        continue;
      }
      final dedupKey =
          '${decryptedModel.sender}||${decryptedModel.app}||${decryptedModel.timestamp.millisecondsSinceEpoch}||${decryptedModel.message}';
      if (seen.add(dedupKey)) {
        results.add(decryptedModel);
      }
    }
    return results;
  }

  /// Returns total number of distinct active media files archived across all chats.
  Future<int> getGlobalMediaCount() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT COUNT(*) as count
      FROM (
        SELECT 1
        FROM messages
        WHERE isDeleted = 0
          AND mediaPath IS NOT NULL
          AND mediaPath != ''
        GROUP BY timestamp, message, mediaPath
      )
      ''');
    if (rows.isEmpty) return 0;
    return (rows.first['count'] as num? ?? 0).toInt();
  }
}

class _DedupEntry {
  final int id;
  final String rawMessage;
  final int timestamp;
  String? mediaPath;
  String? avatarPath;
  int isSaved;
  int isRead;
  String? plainTrimmed;

  _DedupEntry({
    required this.id,
    required this.rawMessage,
    required this.timestamp,
    this.mediaPath,
    this.avatarPath,
    this.isSaved = 0,
    this.isRead = 0,
  });
}
