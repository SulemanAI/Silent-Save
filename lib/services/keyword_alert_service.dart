import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User-defined alert rule matching incoming message keywords and/or contact names.
class KeywordAlertRule {
  final String id;
  final String pattern;
  final String matchType; // 'keyword', 'contact', 'both'
  final String appFilter; // 'all', 'whatsapp', 'instagram'
  final bool enabled;
  final int createdAtMs;

  const KeywordAlertRule({
    required this.id,
    required this.pattern,
    this.matchType = 'both',
    this.appFilter = 'all',
    this.enabled = true,
    required this.createdAtMs,
  });

  KeywordAlertRule copyWith({
    String? pattern,
    String? matchType,
    String? appFilter,
    bool? enabled,
  }) {
    return KeywordAlertRule(
      id: id,
      pattern: pattern ?? this.pattern,
      matchType: matchType ?? this.matchType,
      appFilter: appFilter ?? this.appFilter,
      enabled: enabled ?? this.enabled,
      createdAtMs: createdAtMs,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'pattern': pattern,
    'matchType': matchType,
    'appFilter': appFilter,
    'enabled': enabled,
    'createdAtMs': createdAtMs,
  };

  factory KeywordAlertRule.fromJson(Map<dynamic, dynamic> map) {
    return KeywordAlertRule(
      id: (map['id'] ?? '').toString(),
      pattern: (map['pattern'] ?? '').toString(),
      matchType: (map['matchType'] ?? 'both').toString(),
      appFilter: (map['appFilter'] ?? 'all').toString(),
      enabled: map['enabled'] != false,
      createdAtMs: (map['createdAtMs'] as num? ?? 0).toInt(),
    );
  }

  bool matches({
    required String sender,
    required String senderName,
    required String message,
    required String app,
  }) {
    if (!enabled) return false;
    final query = pattern.trim().toLowerCase();
    if (query.isEmpty) return false;

    final lowerApp = app.toLowerCase();
    if (appFilter == 'whatsapp' && !lowerApp.contains('whatsapp')) return false;
    if (appFilter == 'instagram' && !lowerApp.contains('instagram')) {
      return false;
    }

    final lowerMsg = message.toLowerCase();
    final lowerSender = sender.toLowerCase();
    final lowerSenderName = senderName.toLowerCase();

    final matchesKeyword = lowerMsg.contains(query);
    final matchesContact =
        lowerSender.contains(query) || lowerSenderName.contains(query);

    switch (matchType) {
      case 'keyword':
        return matchesKeyword;
      case 'contact':
        return matchesContact;
      default:
        return matchesKeyword || matchesContact;
    }
  }
}

/// Logged match created whenever an incoming notification satisfies a [KeywordAlertRule].
class KeywordAlertHit {
  final String ruleId;
  final String rulePattern;
  final String matchType;
  final String sender;
  final String senderName;
  final String message;
  final String app;
  final int timestampMs;

  const KeywordAlertHit({
    required this.ruleId,
    required this.rulePattern,
    required this.matchType,
    required this.sender,
    required this.senderName,
    required this.message,
    required this.app,
    required this.timestampMs,
  });

  Map<String, dynamic> toJson() => {
    'ruleId': ruleId,
    'rulePattern': rulePattern,
    'matchType': matchType,
    'sender': sender,
    'senderName': senderName,
    'message': message,
    'app': app,
    'timestampMs': timestampMs,
  };

  factory KeywordAlertHit.fromJson(Map<dynamic, dynamic> map) {
    return KeywordAlertHit(
      ruleId: (map['ruleId'] ?? '').toString(),
      rulePattern: (map['rulePattern'] ?? '').toString(),
      matchType: (map['matchType'] ?? 'both').toString(),
      sender: (map['sender'] ?? '').toString(),
      senderName: (map['senderName'] ?? '').toString(),
      message: (map['message'] ?? '').toString(),
      app: (map['app'] ?? '').toString(),
      timestampMs: (map['timestampMs'] as num? ?? 0).toInt(),
    );
  }
}

/// Manages Keyword & Contact Alert rules, hit history, and OS alert notifications.
class KeywordAlertService {
  KeywordAlertService._();
  static final KeywordAlertService instance = KeywordAlertService._();

  static const String prefKeyEnabled = 'keyword_alerts_enabled';
  static const String prefKeyRules = 'keyword_alert_rules_v1';
  static const String prefKeyHits = 'keyword_alert_hits_v1';
  static const int _maxHitsStored = 100;
  static const MethodChannel _channel = MethodChannel(
    'com.silentsave/notifications',
  );

  final ValueNotifier<int> alertsUpdatedNotifier = ValueNotifier<int>(0);
  final Set<String> _recentHitKeys = <String>{};

  Future<bool> isAlertsEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(prefKeyEnabled) ?? true;
  }

  Future<void> setAlertsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKeyEnabled, enabled);
    alertsUpdatedNotifier.value++;
  }

  Future<List<KeywordAlertRule>> getRules({bool reload = false}) async {
    final prefs = await SharedPreferences.getInstance();
    if (reload) {
      try {
        await prefs.reload();
      } catch (_) {}
    }
    final raw = prefs.getString(prefKeyRules);
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return decoded
          .whereType<Map>()
          .map(KeywordAlertRule.fromJson)
          .where((r) => r.pattern.trim().isNotEmpty)
          .toList(growable: false);
    } catch (e) {
      debugPrint('[KeywordAlertService] Error parsing rules: $e');
      return const [];
    }
  }

  Future<void> _saveRules(List<KeywordAlertRule> rules) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefKeyRules,
      jsonEncode(rules.map((r) => r.toJson()).toList()),
    );
    alertsUpdatedNotifier.value++;
  }

  Future<KeywordAlertRule> addRule({
    required String pattern,
    String matchType = 'both',
    String appFilter = 'all',
  }) async {
    final trimmed = pattern.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Alert keyword or contact cannot be empty');
    }
    final existing = List<KeywordAlertRule>.from(await getRules());
    final duplicateIdx = existing.indexWhere(
      (r) =>
          r.pattern.toLowerCase() == trimmed.toLowerCase() &&
          r.matchType == matchType &&
          r.appFilter == appFilter,
    );
    if (duplicateIdx >= 0) {
      final updated = existing[duplicateIdx].copyWith(enabled: true);
      existing[duplicateIdx] = updated;
      await _saveRules(existing);
      return updated;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final rule = KeywordAlertRule(
      id: '${nowMs}_${existing.length + 1}',
      pattern: trimmed,
      matchType: matchType,
      appFilter: appFilter,
      enabled: true,
      createdAtMs: nowMs,
    );
    existing.insert(0, rule);
    await _saveRules(existing);
    return rule;
  }

  Future<void> toggleRule(String id, bool enabled) async {
    final existing = List<KeywordAlertRule>.from(await getRules());
    final updated = existing
        .map((r) => r.id == id ? r.copyWith(enabled: enabled) : r)
        .toList(growable: false);
    await _saveRules(updated);
  }

  Future<void> deleteRule(String id) async {
    final existing = List<KeywordAlertRule>.from(await getRules());
    existing.removeWhere((r) => r.id == id);
    await _saveRules(existing);
  }

  Future<List<KeywordAlertHit>> getHits({bool reload = false}) async {
    final prefs = await SharedPreferences.getInstance();
    if (reload) {
      try {
        await prefs.reload();
      } catch (_) {}
    }

    final existing = <KeywordAlertHit>[];
    final raw = prefs.getString(prefKeyHits);
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw) as List<dynamic>;
        existing.addAll(decoded.whereType<Map>().map(KeywordAlertHit.fromJson));
      } catch (e) {
        debugPrint('[KeywordAlertService] Error parsing hits: $e');
      }
    }

    final drained = <KeywordAlertHit>[];
    try {
      final drainedRaw = await _channel.invokeMethod<String>(
        'drainNativeKeywordAlertHits',
      );
      if (drainedRaw != null &&
          drainedRaw.trim().isNotEmpty &&
          drainedRaw.trim() != '[]') {
        final decoded = jsonDecode(drainedRaw) as List<dynamic>;
        drained.addAll(decoded.whereType<Map>().map(KeywordAlertHit.fromJson));
      }
    } catch (_) {
      // MissingPluginException in unit tests or headless environments is safe to ignore.
    }

    if (drained.isEmpty) {
      return existing;
    }

    final merged = <KeywordAlertHit>[];
    final seen = <String>{};
    final combined = <KeywordAlertHit>[...drained, ...existing]
      ..sort((a, b) => b.timestampMs.compareTo(a.timestampMs));

    for (final hit in combined) {
      final key =
          '${hit.ruleId}|${hit.sender}|${hit.message}|${hit.timestampMs}';
      if (seen.add(key)) {
        merged.add(hit);
        if (merged.length >= _maxHitsStored) break;
      }
    }

    await prefs.setString(
      prefKeyHits,
      jsonEncode(merged.map((h) => h.toJson()).toList()),
    );
    return merged;
  }

  Future<void> clearHits() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefKeyHits);
    _recentHitKeys.clear();
    alertsUpdatedNotifier.value++;
  }

  /// Evaluates an incoming message against all enabled alert rules, logs any new
  /// matches to hit history, and optionally triggers an OS alert notification.
  Future<List<KeywordAlertRule>> evaluateMessage({
    required String sender,
    required String senderName,
    required String message,
    required String app,
    required int timestampMs,
    bool triggerNativeNotification = true,
  }) async {
    if (!await isAlertsEnabled()) return const [];
    final rules = await getRules();
    if (rules.isEmpty) return const [];

    final matched = rules
        .where(
          (r) => r.matches(
            sender: sender,
            senderName: senderName,
            message: message,
            app: app,
          ),
        )
        .toList(growable: false);

    if (matched.isEmpty) return const [];

    final existingHits = List<KeywordAlertHit>.from(await getHits());
    bool addedAny = false;

    for (final rule in matched) {
      final dedupKey = '${rule.id}|$sender|$message|$timestampMs';
      final alreadyInPrefs = existingHits.any(
        (h) =>
            h.ruleId == rule.id &&
            h.sender == sender &&
            h.message == message &&
            (h.timestampMs - timestampMs).abs() <= 2000,
      );
      if (!_recentHitKeys.add(dedupKey) || alreadyInPrefs) {
        continue;
      }
      if (_recentHitKeys.length > 300) {
        _recentHitKeys.remove(_recentHitKeys.first);
      }

      existingHits.insert(
        0,
        KeywordAlertHit(
          ruleId: rule.id,
          rulePattern: rule.pattern,
          matchType: rule.matchType,
          sender: sender,
          senderName: senderName,
          message: message,
          app: app,
          timestampMs: timestampMs,
        ),
      );
      addedAny = true;

      if (triggerNativeNotification) {
        try {
          await _channel.invokeMethod('showKeywordAlertNotification', {
            'rulePattern': rule.pattern,
            'matchType': rule.matchType,
            'sender': sender,
            'senderName': senderName,
            'message': message,
            'app': app,
          });
        } catch (e) {
          debugPrint('[KeywordAlertService] Native notify skipped: $e');
        }
      }
    }

    if (addedAny) {
      final capped = existingHits.take(_maxHitsStored).toList(growable: false);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        prefKeyHits,
        jsonEncode(capped.map((h) => h.toJson()).toList()),
      );
      alertsUpdatedNotifier.value++;
    }

    return matched;
  }
}
