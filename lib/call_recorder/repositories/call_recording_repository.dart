import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/database_helper.dart';
import '../../services/notification_service.dart';
import '../models/call_recording.dart';
import '../platform/call_recorder_platform_channel.dart';

/// Repository layer for the Call Recorder feature.
///
/// Reuses existing SilentSave infrastructure:
/// - [DatabaseHelper] (`silentsave.db` `call_recordings` table) for fast local reads & backup tracking
/// - [NotificationService] for OEM battery-optimization checks and system settings intents
/// - [SharedPreferences] for first-use legal consent & preferred audio source persistence
/// - [CallRecorderPlatformChannel] for foreground recording & `MediaStore` synchronization
class CallRecordingRepository {
  static final CallRecordingRepository instance =
      CallRecordingRepository._internal();

  static const String prefKeyConsentAccepted =
      'call_recorder_consent_accepted_v1';
  static const String prefKeyAudioSource = 'call_recorder_audio_source';
  static const String prefKeyPreferredMode = 'call_recorder_preferred_mode';
  static const String prefKeyAutoRecordEnabled =
      'call_recorder_auto_record_enabled';
  static const String prefKeyAutoDelete15Days =
      'call_recorder_auto_delete_15_days';
  static const int retentionDays = 15;
  static const Duration trashRetention = Duration(hours: 24);
  static const int storageMeterReferenceBytes = 500 * 1024 * 1024; // 500 MB meter scale

  final CallRecorderPlatformChannel _platform;
  final DatabaseHelper _dbHelper;
  final NotificationService _notificationService;

  CallRecordingRepository._internal({
    CallRecorderPlatformChannel? platform,
    DatabaseHelper? dbHelper,
    NotificationService? notificationService,
  }) : _platform = platform ?? CallRecorderPlatformChannel(),
       _dbHelper = dbHelper ?? DatabaseHelper.instance,
       _notificationService = notificationService ?? NotificationService.instance;

  /// Stream of live recording events from the foreground Kotlin service.
  Stream<CallRecorderEvent> get events => _platform.events;

  // ── Preferences & Legal Consent ──────────────────────────────────────

  Future<bool> hasAcceptedConsent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(prefKeyConsentAccepted) ?? false;
  }

  Future<void> setConsentAccepted(bool accepted) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKeyConsentAccepted, accepted);
  }

  Future<CallAudioSource> getPreferredAudioSource() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefKeyAudioSource);
    if (raw == null) return CallAudioSource.voiceRecognition;
    return CallAudioSource.fromWire(raw);
  }

  Future<void> setPreferredAudioSource(CallAudioSource source) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefKeyAudioSource, source.wireValue);
  }

  Future<CallRecordingMode> getPreferredMode() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefKeyPreferredMode);
    if (raw == null) return CallRecordingMode.voice;
    return CallRecordingMode.fromWire(raw);
  }

  Future<void> setPreferredMode(CallRecordingMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(prefKeyPreferredMode, mode.wireValue);
  }

  Future<bool> getAutoRecordEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getBool(prefKeyAutoRecordEnabled);
    if (existing == null) {
      // Persist default true so native CallAutoRecordCoordinator sees the explicit key
      await prefs.setBool(prefKeyAutoRecordEnabled, true);
      return true;
    }
    return existing;
  }

  Future<void> setAutoRecordEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKeyAutoRecordEnabled, enabled);
  }

  Future<bool> getAutoDeleteEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getBool(prefKeyAutoDelete15Days);
    if (existing == null) {
      await prefs.setBool(prefKeyAutoDelete15Days, true);
      return true;
    }
    return existing;
  }

  Future<void> setAutoDeleteEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKeyAutoDelete15Days, enabled);
  }

  /// Deletes call recordings older than [days] (default 15) from MediaStore,
  /// local disk, and SQLite `call_recordings`. Returns the number removed.
  Future<int> purgeExpiredRecordings({
    int days = retentionDays,
    bool force = false,
  }) async {
    if (!force && !(await getAutoDeleteEnabled())) {
      return 0;
    }

    final expired = await _dbHelper.getExpiredCallRecordings(retentionDays: days);
    if (expired.isEmpty) return 0;

    int deletedCount = 0;
    for (final row in expired) {
      final id = (row['id'] as num?)?.toInt();
      if (id == null) continue;
      final filePath = row['file_path'] as String?;
      await _removeRecordingPermanently(id, filePath);
      deletedCount++;
    }

    if (deletedCount > 0) {
      debugPrint(
        '[CallRecordingRepository] Purged $deletedCount call recording(s) older than $days days',
      );
    }
    return deletedCount;
  }

  Future<bool> _removeRecordingPermanently(int id, String? filePath) async {
    bool removedViaPlatform = false;
    try {
      removedViaPlatform = await _platform.deleteRecording(id);
    } catch (e) {
      debugPrint(
        '[CallRecordingRepository] Platform delete fallback for #$id: $e',
      );
    }

    if (!removedViaPlatform) {
      if (filePath != null && filePath.isNotEmpty) {
        try {
          final f = File(filePath);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      final rowsDeleted = await _dbHelper.deleteCallRecordingRow(id);
      return rowsDeleted > 0;
    }
    return true;
  }

  Future<bool> isAccessibilityServiceEnabled() {
    return _platform.isAccessibilityServiceEnabled();
  }

  Future<bool> openAccessibilitySettings() {
    return _platform.openAccessibilitySettings();
  }

  // ── Reused OEM Battery Optimization Helpers ──────────────────────────

  Future<bool> isBatteryOptimizationExempt() {
    return _notificationService.isBatteryOptimizationExempt();
  }

  Future<void> requestBatteryOptimizationExemption() {
    return _notificationService.requestBatteryOptimizationExemption();
  }

  Future<String> getManufacturer() {
    return _notificationService.getManufacturer();
  }

  Future<void> openOemBatterySettings(String packageName) {
    return _notificationService.openOemBatterySettings(packageName);
  }

  // ── Recording Commands & MediaStore-Synced CRUD ──────────────────────

  Future<bool> startRecording({
    required CallRecordingMode mode,
    required CallAudioSource audioSource,
  }) {
    return _platform.startRecording(mode: mode, audioSource: audioSource);
  }

  Future<bool> stopRecording() {
    return _platform.stopRecording();
  }

  Future<CallRecorderEvent> getRecordingState() {
    return _platform.getRecordingState();
  }

  /// Returns SQLite cached rows quickly when [syncWithMediaStore] is false, or performs
  /// full two-way MediaStore (`Movies/CallRecordings` + `Music/CallRecordings`) <-> SQLite
  /// reconciliation when [syncWithMediaStore] is true.
  Future<List<CallRecording>> getRecordings({
    bool syncWithMediaStore = true,
  }) async {
    if (!syncWithMediaStore) {
      try {
        final rows = await _dbHelper.getCallRecordings();
        return rows.map(CallRecording.fromMap).toList(growable: false);
      } catch (e) {
        debugPrint('[CallRecordingRepository] Local SQLite read fallback: $e');
      }
    }
    final recordings = await _platform.listRecordings(
      syncWithMediaStore: syncWithMediaStore,
    );
    var filtered = recordings;
    try {
      final trashedIds = await _dbHelper.getTrashedCallRecordingIds();
      if (trashedIds.isNotEmpty) {
        filtered = recordings
            .where((r) => !r.isTrashed && !trashedIds.contains(r.id))
            .toList(growable: false);
      } else {
        filtered = recordings.where((r) => !r.isTrashed).toList(growable: false);
      }
    } catch (_) {}

    try {
      final notesMap = await _dbHelper.getCallRecordingNotesById();
      if (notesMap.isEmpty) return filtered;
      return filtered
          .map(
            (r) => (r.hasNote || !notesMap.containsKey(r.id))
                ? r
                : r.copyWith(note: notesMap[r.id]),
          )
          .toList(growable: false);
    } catch (_) {
      return filtered;
    }
  }

  Future<CallRecording> renameRecording({
    required int id,
    required String newDisplayName,
  }) async {
    CallRecording updated;
    try {
      updated = await _platform.renameRecording(
        id: id,
        newDisplayName: newDisplayName,
      );
    } catch (_) {
      // Fallback for FFI/desktop tests when Android MethodChannel is absent
      await _dbHelper.updateCallRecordingDisplayName(id, newDisplayName);
      final rows = await _dbHelper.getCallRecordings(includeTrashed: true);
      final match = rows.cast<Map<String, dynamic>?>().firstWhere(
        (r) => (r?['id'] as num?)?.toInt() == id,
        orElse: () => null,
      );
      if (match == null) rethrow;
      updated = CallRecording.fromMap(match);
    }
    try {
      if (!updated.hasNote) {
        final notesMap = await _dbHelper.getCallRecordingNotesById();
        if (notesMap.containsKey(id)) {
          updated = updated.copyWith(note: notesMap[id]);
        }
      }
    } catch (_) {}
    return updated;
  }

  Future<void> updateRecordingNote({
    required int id,
    required String? note,
  }) async {
    await _dbHelper.updateCallRecordingNote(id, note);
  }

  /// Moves a call recording to Call Recordings Trash (soft-delete).
  Future<bool> moveRecordingToTrash(int id) async {
    final rows = await _dbHelper.moveCallRecordingToTrash(id);
    return rows > 0;
  }

  /// Restores a call recording from Call Recordings Trash.
  Future<bool> restoreRecordingFromTrash(int id) async {
    final rows = await _dbHelper.restoreCallRecordingFromTrash(id);
    return rows > 0;
  }

  /// Permanently removes trashed call recordings once [retention] (default
  /// 24 hours) has elapsed since they were moved to trash.
  Future<int> purgeExpiredTrash({Duration retention = trashRetention}) async {
    final expired = await _dbHelper.getExpiredTrashedCallRecordings(
      retention: retention,
    );
    if (expired.isEmpty) return 0;

    int deletedCount = 0;
    for (final row in expired) {
      final id = (row['id'] as num?)?.toInt();
      if (id == null) continue;
      final filePath = row['file_path'] as String?;
      if (await _removeRecordingPermanently(id, filePath)) {
        deletedCount++;
      }
    }
    if (deletedCount > 0) {
      debugPrint(
        '[CallRecordingRepository] Auto-purged $deletedCount trashed recording(s) older than ${retention.inHours}h',
      );
    }
    return deletedCount;
  }

  /// Lists all call recordings currently in Call Recordings Trash.
  Future<List<CallRecording>> getTrashedRecordings() async {
    try {
      await purgeExpiredTrash();
    } catch (_) {}
    final rows = await _dbHelper.getTrashedCallRecordings();
    return rows.map(CallRecording.fromMap).toList(growable: false);
  }

  /// Permanently deletes a single call recording from MediaStore, disk, and SQLite.
  Future<bool> permanentlyDeleteRecording(int id, {String? filePath}) async {
    return _removeRecordingPermanently(id, filePath);
  }

  /// Empties Call Recordings Trash by permanently deleting every trashed recording.
  Future<int> emptyCallRecordingsTrash() async {
    final trashed = await _dbHelper.getTrashedCallRecordings();
    int removed = 0;
    for (final row in trashed) {
      final id = (row['id'] as num?)?.toInt();
      if (id == null) continue;
      final filePath = row['file_path'] as String?;
      if (await _removeRecordingPermanently(id, filePath)) {
        removed++;
      }
    }
    return removed;
  }

  /// Kept for backward compatibility; moves recording to Call Recordings Trash.
  Future<bool> deleteRecording(int id) {
    return moveRecordingToTrash(id);
  }

  Future<String> getReadableFilePath(int id) {
    return _platform.getReadablePath(id);
  }

  /// Exposes unsynced recordings from SQLite for future Google Drive / SAF cloud backup.
  Future<List<CallRecording>> getUnsyncedForBackup() async {
    final rows = await _dbHelper.getUnsyncedCallRecordings();
    return rows.map(CallRecording.fromMap).toList(growable: false);
  }
}

