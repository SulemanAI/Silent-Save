import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:silentsave/call_recorder/controller/call_recorder_controller.dart';
import 'package:silentsave/call_recorder/models/call_recording.dart';
import 'package:silentsave/call_recorder/platform/call_recorder_platform_channel.dart';
import 'package:silentsave/call_recorder/repositories/call_recording_repository.dart';
import 'package:silentsave/call_recorder/screens/call_recordings_list_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:silentsave/services/database_helper.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('CallRecording model & channel parsing', () {
    test('parses camelCase MethodChannel map accurately', () {
      final rec = CallRecording.fromMap({
        'id': 7,
        'mediaStoreId': 4021,
        'mediaUri': 'content://media/external_primary/video/media/4021',
        'filePath': '/storage/emulated/0/Movies/CallRecordings/WhatsApp_2026-11-03_14-30_video.mp4',
        'displayName': 'WhatsApp_2026-11-03_14-30_video.mp4',
        'mode': 'video',
        'audioSource': 'VOICE_RECOGNITION',
        'mimeType': 'video/mp4',
        'durationMs': 125000,
        'sizeBytes': 15728640,
        'createdAtMs': 1793716200000,
        'isPartial': false,
        'backupSynced': false,
      });

      expect(rec.id, 7);
      expect(rec.mediaStoreId, 4021);
      expect(rec.mode, CallRecordingMode.video);
      expect(rec.audioSource, CallAudioSource.voiceRecognition);
      expect(rec.duration.inSeconds, 125);
      expect(rec.isPartial, isFalse);
      expect(formatRecordingDuration(rec.duration), '02:05');
      expect(formatRecordingBytes(rec.sizeBytes), '15.0 MB');
    });

    test('parses snake_case SQLite row map accurately', () {
      final rec = CallRecording.fromMap({
        'id': 12,
        'media_store_id': 998,
        'media_uri': 'content://media/external_primary/audio/media/998',
        'file_path': '/storage/emulated/0/Music/CallRecordings/WhatsApp_2026-11-03_14-30_voice.m4a',
        'display_name': 'WhatsApp_2026-11-03_14-30_voice.m4a',
        'mode': 'voice',
        'audio_source': 'MIC',
        'mime_type': 'audio/mp4',
        'duration_ms': 3661000,
        'size_bytes': 512000,
        'created_at': 1793716200000,
        'is_partial': 1,
        'backup_synced': 1,
      });

      expect(rec.mode, CallRecordingMode.voice);
      expect(rec.audioSource, CallAudioSource.mic);
      expect(rec.isPartial, isTrue);
      expect(rec.backupSynced, isTrue);
      expect(formatRecordingDuration(rec.duration), '01:01:01');
      expect(formatRecordingBytes(rec.sizeBytes), '500.0 KB');
    });

    test('parses CallRecorderEvent error with partial recording', () {
      final evt = CallRecorderEvent.fromMap({
        'state': 'error',
        'mode': 'video',
        'audioSource': 'MIC',
        'elapsedMs': 42000,
        'errorCode': 'PROJECTION_REVOKED',
        'errorMessage': 'Screen capture stopped',
        'recording': {
          'id': 3,
          'mediaUri': 'content://media/external_primary/video/media/55',
          'displayName': 'WhatsApp_2026-11-03_14-30_video.mp4',
          'mode': 'video',
          'audioSource': 'MIC',
          'mimeType': 'video/mp4',
          'durationMs': 42000,
          'sizeBytes': 4096000,
          'createdAtMs': 1793716200000,
          'isPartial': true,
        },
      });

      expect(evt.status, CallRecorderStatus.error);
      expect(evt.errorCode, 'PROJECTION_REVOKED');
      expect(evt.recording, isNotNull);
      expect(evt.recording!.isPartial, isTrue);
    });
  });

  group('DatabaseHelper v10 call_recordings schema', () {
    test('creates call_recordings table and supports backup sync queries', () async {
      final db = await DatabaseHelper.instance.database;
      await db.delete('call_recordings');

      final id = await db.insert('call_recordings', {
        'media_store_id': 777,
        'media_uri': 'content://media/external_primary/audio/media/777',
        'file_path': '/storage/emulated/0/Music/CallRecordings/WhatsApp_2026-11-04_04-00_voice.m4a',
        'display_name': 'WhatsApp_2026-11-04_04-00_voice.m4a',
        'mode': 'voice',
        'audio_source': 'MIC',
        'mime_type': 'audio/mp4',
        'duration_ms': 60000,
        'size_bytes': 1048576,
        'created_at': 1793746800000,
        'is_partial': 0,
        'backup_synced': 0,
      });

      final all = await DatabaseHelper.instance.getCallRecordings();
      expect(all.length, 1);
      expect(await DatabaseHelper.instance.getCallRecordingsTotalBytes(), 1048576);

      final unsyncedBefore = await DatabaseHelper.instance.getUnsyncedCallRecordings();
      expect(unsyncedBefore.length, 1);

      await DatabaseHelper.instance.markCallRecordingBackupSynced(id);
      final unsyncedAfter = await DatabaseHelper.instance.getUnsyncedCallRecordings();
      expect(unsyncedAfter, isEmpty);

      await db.delete('call_recordings');
    });
  });

  group('Option 1 Auto-Record preferences & Accessibility channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test('auto-record preference defaults to true and persists toggle', () async {
      SharedPreferences.setMockInitialValues({});
      final repo = CallRecordingRepository.instance;

      expect(await repo.getAutoRecordEnabled(), isTrue);
      await repo.setAutoRecordEnabled(false);
      expect(await repo.getAutoRecordEnabled(), isFalse);
      await repo.setAutoRecordEnabled(true);
      expect(await repo.getAutoRecordEnabled(), isTrue);
    });

    test('Accessibility MethodChannel calls serialize cleanly', () async {
      final calls = <String>[];
      const testChannel = MethodChannel('com.silentsave/call_recorder_test');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (MethodCall call) async {
        calls.add(call.method);
        if (call.method == 'isAccessibilityServiceEnabled') return true;
        if (call.method == 'openAccessibilitySettings') return true;
        return null;
      });

      final platform = CallRecorderPlatformChannel(methodChannel: testChannel);
      expect(await platform.isAccessibilityServiceEnabled(), isTrue);
      expect(await platform.openAccessibilitySettings(), isTrue);
      expect(calls, ['isAccessibilityServiceEnabled', 'openAccessibilitySettings']);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, null);
    });
  });

  group('15-day auto-delete & storage usage meter', () {
    test('purges recordings older than 15 days only when auto-delete is enabled', () async {
      SharedPreferences.setMockInitialValues({});
      final db = await DatabaseHelper.instance.database;
      await db.delete('call_recordings');

      final now = DateTime.now();
      final oldTs = now.subtract(const Duration(days: 16)).millisecondsSinceEpoch;
      final recentTs = now.subtract(const Duration(days: 2)).millisecondsSinceEpoch;

      await db.insert('call_recordings', {
        'media_store_id': 101,
        'media_uri': 'content://media/external_primary/audio/media/101',
        'file_path': '',
        'display_name': 'Old_Voice.m4a',
        'mode': 'voice',
        'audio_source': 'MIC',
        'mime_type': 'audio/mp4',
        'duration_ms': 15000,
        'size_bytes': 1024 * 1024,
        'created_at': oldTs,
        'is_partial': 0,
        'backup_synced': 0,
      });

      await db.insert('call_recordings', {
        'media_store_id': 102,
        'media_uri': 'content://media/external_primary/video/media/102',
        'file_path': '',
        'display_name': 'Recent_Video.mp4',
        'mode': 'video',
        'audio_source': 'MIC',
        'mime_type': 'video/mp4',
        'duration_ms': 30000,
        'size_bytes': 4 * 1024 * 1024,
        'created_at': recentTs,
        'is_partial': 0,
        'backup_synced': 0,
      });

      final repo = CallRecordingRepository.instance;
      expect(await repo.getAutoDeleteEnabled(), isTrue);

      final breakdownBefore =
          await DatabaseHelper.instance.getCallRecordingsStorageBreakdown();
      expect(breakdownBefore['totalBytes'], 5 * 1024 * 1024);
      expect(breakdownBefore['voiceBytes'], 1024 * 1024);
      expect(breakdownBefore['videoBytes'], 4 * 1024 * 1024);
      expect(breakdownBefore['totalCount'], 2);

      // When disabled, purgeExpiredRecordings leaves expired rows intact
      await repo.setAutoDeleteEnabled(false);
      expect(await repo.purgeExpiredRecordings(), 0);
      expect((await DatabaseHelper.instance.getCallRecordings()).length, 2);

      // Re-enable -> purges only the 16-day-old recording, keeping the 2-day-old one
      await repo.setAutoDeleteEnabled(true);
      expect(await repo.purgeExpiredRecordings(), 1);
      final remaining = await DatabaseHelper.instance.getCallRecordings();
      expect(remaining.length, 1);
      expect(remaining.first['display_name'], 'Recent_Video.mp4');

      await db.delete('call_recordings');
    });

    test('CallRecorderController computes storage meter metrics from SQLite', () async {
      SharedPreferences.setMockInitialValues({});
      const callRecChannel = MethodChannel('com.silentsave/call_recorder');
      const callEventsChannel = MethodChannel('com.silentsave/call_recorder_events');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(callRecChannel, (MethodCall call) async {
        switch (call.method) {
          case 'isAccessibilityServiceEnabled':
            return true;
          case 'getRecordingState':
            return {'status': 'idle', 'elapsedMs': 0};
          case 'listRecordings':
            return await DatabaseHelper.instance.getCallRecordings();
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(callEventsChannel, (_) async => null);

      final db = await DatabaseHelper.instance.database;
      await db.delete('call_recordings');

      final recentTs = DateTime.now()
          .subtract(const Duration(days: 1))
          .millisecondsSinceEpoch;
      await db.insert('call_recordings', {
        'media_store_id': 201,
        'media_uri': 'content://media/external_primary/audio/media/201',
        'file_path': '',
        'display_name': 'Voice_Sample.m4a',
        'mode': 'voice',
        'audio_source': 'VOICE_RECOGNITION',
        'mime_type': 'audio/mp4',
        'duration_ms': 45000,
        'size_bytes': 50 * 1024 * 1024,
        'created_at': recentTs,
        'is_partial': 0,
        'backup_synced': 0,
      });
      await db.insert('call_recordings', {
        'media_store_id': 202,
        'media_uri': 'content://media/external_primary/video/media/202',
        'file_path': '',
        'display_name': 'Video_Sample.mp4',
        'mode': 'video',
        'audio_source': 'MIC',
        'mime_type': 'video/mp4',
        'duration_ms': 90000,
        'size_bytes': 200 * 1024 * 1024,
        'created_at': recentTs,
        'is_partial': 0,
        'backup_synced': 0,
      });

      final controller = CallRecorderController();
      await controller.initialize();

      expect(controller.totalStorageBytes, 250 * 1024 * 1024);
      expect(controller.voiceStorageBytes, 50 * 1024 * 1024);
      expect(controller.videoStorageBytes, 200 * 1024 * 1024);
      expect(controller.voiceRecordingCount, 1);
      expect(controller.videoRecordingCount, 1);
      expect(controller.expiredRecordingCount, 0);
      expect(controller.storageMeterProgress, closeTo(0.5, 0.001));

      controller.dispose();
      messenger.setMockMethodCallHandler(callRecChannel, null);
      messenger.setMockMethodCallHandler(callEventsChannel, null);
      await db.delete('call_recordings');
    });

    test('CallRecorderController saves, preserves across rename, and clears notes', () async {
      SharedPreferences.setMockInitialValues({});
      const callRecChannel = MethodChannel('com.silentsave/call_recorder');
      const callEventsChannel = MethodChannel('com.silentsave/call_recorder_events');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(callRecChannel, (MethodCall call) async {
        switch (call.method) {
          case 'isAccessibilityServiceEnabled':
            return true;
          case 'getRecordingState':
            return {'status': 'idle', 'elapsedMs': 0};
          case 'listRecordings':
            return await DatabaseHelper.instance.getCallRecordings();
          case 'renameRecording':
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final id = (args['id'] as num).toInt();
            final newName = '${args['newDisplayName']}.m4a';
            await DatabaseHelper.instance.updateCallRecordingDisplayName(id, newName);
            final rows = await DatabaseHelper.instance.getCallRecordings();
            return rows.firstWhere((r) => (r['id'] as num).toInt() == id);
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(callEventsChannel, (_) async => null);

      final db = await DatabaseHelper.instance.database;
      await db.delete('call_recordings');

      final recentTs = DateTime.now().millisecondsSinceEpoch;
      final id = await db.insert('call_recordings', {
        'media_store_id': 301,
        'media_uri': 'content://media/external_primary/audio/media/301',
        'file_path': '',
        'display_name': 'WhatsApp_Original.m4a',
        'mode': 'voice',
        'audio_source': 'MIC',
        'mime_type': 'audio/mp4',
        'duration_ms': 25000,
        'size_bytes': 128000,
        'created_at': recentTs,
        'is_partial': 0,
        'backup_synced': 0,
      });

      final controller = CallRecorderController();
      await controller.initialize();

      // Add note
      final withNote = await controller.updateRecordingNote(
        id,
        '  Discussed project deadline with Ali  ',
      );
      expect(withNote, isNotNull);
      expect(withNote!.hasNote, isTrue);
      expect(withNote.note, 'Discussed project deadline with Ali');

      // Rename must preserve the saved note
      final renamed = await controller.renameRecording(id, 'Ali_Call_Final');
      expect(renamed, isNotNull);
      expect(renamed!.displayName, 'Ali_Call_Final.m4a');
      expect(renamed.note, 'Discussed project deadline with Ali');

      // Clearing note sets it to null in memory and DB
      final cleared = await controller.updateRecordingNote(id, '   ');
      expect(cleared, isNotNull);
      expect(cleared!.hasNote, isFalse);
      final notesAfterClear = await DatabaseHelper.instance.getCallRecordingNotesById();
      expect(notesAfterClear, isEmpty);

      controller.dispose();
      messenger.setMockMethodCallHandler(callRecChannel, null);
      messenger.setMockMethodCallHandler(callEventsChannel, null);
      await db.delete('call_recordings');
    });

    test('CallRecordings Trash soft-deletes, restores, and permanently deletes', () async {
      SharedPreferences.setMockInitialValues({});
      const callRecChannel = MethodChannel('com.silentsave/call_recorder');
      const callEventsChannel = MethodChannel('com.silentsave/call_recorder_events');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(callRecChannel, (MethodCall call) async {
        switch (call.method) {
          case 'isAccessibilityServiceEnabled':
            return true;
          case 'getRecordingState':
            return {'status': 'idle', 'elapsedMs': 0};
          case 'listRecordings':
            return await DatabaseHelper.instance.getCallRecordings(includeTrashed: true);
          default:
            return null;
        }
      });
      messenger.setMockMethodCallHandler(callEventsChannel, (_) async => null);

      final db = await DatabaseHelper.instance.database;
      await db.delete('call_recordings');

      final recentTs = DateTime.now().millisecondsSinceEpoch;
      final id1 = await db.insert('call_recordings', {
        'media_store_id': 401,
        'media_uri': 'content://media/external_primary/audio/media/401',
        'file_path': '',
        'display_name': 'Trash_Test_1.m4a',
        'mode': 'voice',
        'audio_source': 'MIC',
        'mime_type': 'audio/mp4',
        'duration_ms': 10000,
        'size_bytes': 64000,
        'created_at': recentTs,
        'is_partial': 0,
        'backup_synced': 0,
      });
      final id2 = await db.insert('call_recordings', {
        'media_store_id': 402,
        'media_uri': 'content://media/external_primary/video/media/402',
        'file_path': '',
        'display_name': 'Trash_Test_2.mp4',
        'mode': 'video',
        'audio_source': 'MIC',
        'mime_type': 'video/mp4',
        'duration_ms': 20000,
        'size_bytes': 128000,
        'created_at': recentTs + 1000,
        'is_partial': 0,
        'backup_synced': 0,
      });

      final controller = CallRecorderController();
      await controller.initialize();
      expect(controller.recordings.length, 2);

      // Soft-delete id1 -> moves to Call Recordings Trash, excluded from active list
      expect(await controller.deleteRecording(id1), isTrue);
      expect(controller.recordings.length, 1);
      expect(controller.recordings.first.id, id2);

      var trashed = await controller.getTrashedRecordings();
      expect(trashed.length, 1);
      expect(trashed.first.id, id1);
      expect(trashed.first.isTrashed, isTrue);

      // Reload active recordings (simulating MediaStore sync) still excludes trashed id1
      await controller.reloadRecordings();
      expect(controller.recordings.length, 1);
      expect(controller.recordings.first.id, id2);

      // Restore id1 -> reappears in active recordings, removed from trash
      expect(await controller.restoreRecording(id1), isTrue);
      expect(controller.recordings.length, 2);
      expect(await controller.getTrashedRecordings(), isEmpty);

      // Soft-delete both then permanently empty trash
      await controller.deleteRecording(id1);
      await controller.deleteRecording(id2);
      expect((await controller.getTrashedRecordings()).length, 2);
      expect(await controller.emptyTrash(), 2);
      expect(await controller.getTrashedRecordings(), isEmpty);
      expect(await DatabaseHelper.instance.getCallRecordings(includeTrashed: true), isEmpty);

      controller.dispose();
      messenger.setMockMethodCallHandler(callRecChannel, null);
      messenger.setMockMethodCallHandler(callEventsChannel, null);
    });

    test(
      'CallRecordings Trash auto-purges recordings trashed more than 24 hours ago',
      () async {
        SharedPreferences.setMockInitialValues({});
        const callRecChannel = MethodChannel('com.silentsave/call_recorder');
        const callEventsChannel = MethodChannel('com.silentsave/call_recorder_events');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(callRecChannel, (MethodCall call) async {
          switch (call.method) {
            case 'isAccessibilityServiceEnabled':
              return true;
            case 'getRecordingState':
              return {'status': 'idle', 'elapsedMs': 0};
            case 'listRecordings':
              return await DatabaseHelper.instance.getCallRecordings(
                includeTrashed: true,
              );
            default:
              return null;
          }
        });
        messenger.setMockMethodCallHandler(callEventsChannel, (_) async => null);

        final db = await DatabaseHelper.instance.database;
        await db.delete('call_recordings');

        final now = DateTime.now();
        final expiredTrashTs =
            now.subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
        final recentTrashTs =
            now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
        final createdTs =
            now.subtract(const Duration(days: 2)).millisecondsSinceEpoch;

        final expiredTrashedId = await db.insert('call_recordings', {
          'media_store_id': 501,
          'media_uri': 'content://media/external_primary/audio/media/501',
          'file_path': '',
          'display_name': 'Expired_Trashed.m4a',
          'mode': 'voice',
          'audio_source': 'MIC',
          'mime_type': 'audio/mp4',
          'duration_ms': 12000,
          'size_bytes': 64000,
          'created_at': createdTs,
          'is_partial': 0,
          'backup_synced': 0,
          'is_trashed': 1,
          'trashed_at': expiredTrashTs,
        });
        final recentTrashedId = await db.insert('call_recordings', {
          'media_store_id': 502,
          'media_uri': 'content://media/external_primary/audio/media/502',
          'file_path': '',
          'display_name': 'Recent_Trashed.m4a',
          'mode': 'voice',
          'audio_source': 'MIC',
          'mime_type': 'audio/mp4',
          'duration_ms': 15000,
          'size_bytes': 72000,
          'created_at': createdTs,
          'is_partial': 0,
          'backup_synced': 0,
          'is_trashed': 1,
          'trashed_at': recentTrashTs,
        });
        final activeId = await db.insert('call_recordings', {
          'media_store_id': 503,
          'media_uri': 'content://media/external_primary/audio/media/503',
          'file_path': '',
          'display_name': 'Active_Call.m4a',
          'mode': 'voice',
          'audio_source': 'MIC',
          'mime_type': 'audio/mp4',
          'duration_ms': 18000,
          'size_bytes': 84000,
          'created_at': createdTs,
          'is_partial': 0,
          'backup_synced': 0,
          'is_trashed': 0,
          'trashed_at': null,
        });

        final controller = CallRecorderController();
        await controller.initialize();

        final trashed = await controller.getTrashedRecordings();
        expect(trashed.length, 1);
        expect(trashed.first.id, recentTrashedId);

        final allRows = await DatabaseHelper.instance.getCallRecordings(
          includeTrashed: true,
        );
        final allIds = allRows.map((r) => (r['id'] as num).toInt()).toSet();
        expect(allIds.contains(expiredTrashedId), isFalse);
        expect(allIds.contains(recentTrashedId), isTrue);
        expect(allIds.contains(activeId), isTrue);

        controller.dispose();
        messenger.setMockMethodCallHandler(callRecChannel, null);
        messenger.setMockMethodCallHandler(callEventsChannel, null);
        await db.delete('call_recordings');
      },
    );
  });
}

