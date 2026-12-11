import 'dart:io';
import 'package:path/path.dart' as p;
import 'message_model.dart';

enum MediaHubCategory {
  all,
  photos,
  videos,
  voiceNotes,
  documents,
  links;

  String get label {
    switch (this) {
      case MediaHubCategory.all:
        return 'All';
      case MediaHubCategory.photos:
        return 'Photos';
      case MediaHubCategory.videos:
        return 'Videos';
      case MediaHubCategory.voiceNotes:
        return 'Voice Notes';
      case MediaHubCategory.documents:
        return 'Documents';
      case MediaHubCategory.links:
        return 'Links';
    }
  }
}

enum MediaHubDatePreset {
  allTime,
  today,
  last7Days,
  last30Days,
  custom;

  String get label {
    switch (this) {
      case MediaHubDatePreset.allTime:
        return 'All Time';
      case MediaHubDatePreset.today:
        return 'Today';
      case MediaHubDatePreset.last7Days:
        return '7 Days';
      case MediaHubDatePreset.last30Days:
        return '30 Days';
      case MediaHubDatePreset.custom:
        return 'Custom';
    }
  }
}

class MediaHubItem {
  final MessageModel message;
  final MediaHubCategory category;
  final String? mediaPath;
  final String? url;
  final String? displayUrl;
  final String? domain;
  final String fileName;
  final String fileExtension;
  final int? fileSizeBytes;

  const MediaHubItem({
    required this.message,
    required this.category,
    this.mediaPath,
    this.url,
    this.displayUrl,
    this.domain,
    required this.fileName,
    required this.fileExtension,
    this.fileSizeBytes,
  });

  String get uniqueKey =>
      '${category.name}_${message.id ?? message.timestamp.millisecondsSinceEpoch}_${mediaPath ?? url ?? ''}';

  String get displaySender {
    final name = message.senderName?.trim() ?? '';
    final sender = message.sender.trim();
    if (name.isNotEmpty && name != sender) {
      return '$name ($sender)';
    }
    return sender;
  }

  String get formattedSize {
    final bytes = fileSizeBytes;
    if (bytes == null) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static const Duration retentionDuration = Duration(days: 15);

  /// Remaining time before SilentSave's 15-day auto-cleanup removes this item.
  /// Returns `null` when the item is starred/saved (`isSaved == true`).
  Duration? retentionTimeLeft({DateTime? now}) {
    if (message.isSaved == true) return null;
    final expiresAt = message.timestamp.add(retentionDuration);
    final diff = expiresAt.difference(now ?? DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  bool isExpiringSoon({DateTime? now}) {
    final remaining = retentionTimeLeft(now: now);
    return remaining != null && remaining.inHours < 72;
  }

  bool isExpiringUrgent({DateTime? now}) {
    final remaining = retentionTimeLeft(now: now);
    return remaining != null && remaining.inHours < 24;
  }

  String formatRetentionLeft({DateTime? now, bool compact = false}) {
    if (message.isSaved == true) {
      return compact ? 'Saved' : 'Saved (kept)';
    }
    final remaining = retentionTimeLeft(now: now)!;
    if (remaining == Duration.zero) {
      return compact ? 'Expiring' : 'Expiring soon';
    }
    final days = remaining.inDays;
    final hours = remaining.inHours.remainder(24);
    final minutes = remaining.inMinutes.remainder(60);

    if (days > 0) {
      return compact ? '${days}d ${hours}h' : '${days}d ${hours}h left';
    }
    if (hours > 0) {
      return compact ? '${hours}h ${minutes}m' : '${hours}h ${minutes}m left';
    }
    final mins = minutes.clamp(1, 59);
    return compact ? '${mins}m' : '${mins}m left';
  }
}

const Set<String> _photoExtensions = {
  'jpg',
  'jpeg',
  'png',
  'webp',
  'gif',
  'bmp',
  'heic',
  'heif',
};

const Set<String> _videoExtensions = {
  'mp4',
  'mov',
  'avi',
  'mkv',
  '3gp',
  'webm',
  'm4v',
};

const Set<String> _voiceExtensions = {
  'opus',
  'ogg',
  'mp3',
  'm4a',
  'wav',
  'aac',
  'amr',
  'flac',
};

const Set<String> _documentExtensions = {
  'pdf',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'csv',
  'ppt',
  'pptx',
  'txt',
  'zip',
  'rar',
  '7z',
  'apk',
  'rtf',
  'odt',
  'ods',
  'json',
  'xml',
};

String _extractExtension(String mediaPath) {
  final ext = p.extension(mediaPath.trim()).toLowerCase();
  return ext.startsWith('.') ? ext.substring(1) : ext;
}

/// Classifies an archived media file path into one of the media categories.
/// Returns `null` when [mediaPath] is null or empty.
MediaHubCategory? classifyMediaPath(
  String? mediaPath, {
  String messageText = '',
}) {
  if (mediaPath == null || mediaPath.trim().isEmpty) {
    return null;
  }

  final ext = _extractExtension(mediaPath);
  if (_photoExtensions.contains(ext)) {
    return MediaHubCategory.photos;
  }
  if (_videoExtensions.contains(ext)) {
    return MediaHubCategory.videos;
  }
  if (_voiceExtensions.contains(ext)) {
    return MediaHubCategory.voiceNotes;
  }
  if (_documentExtensions.contains(ext)) {
    return MediaHubCategory.documents;
  }

  final lower = messageText.toLowerCase();
  if (lower.contains('voice') ||
      lower.contains('audio') ||
      lower.contains('🎤') ||
      lower.contains('🎙')) {
    return MediaHubCategory.voiceNotes;
  }
  if (lower.contains('video') ||
      lower.contains('🎥') ||
      lower.contains('📹')) {
    return MediaHubCategory.videos;
  }
  if (lower.contains('photo') ||
      lower.contains('image') ||
      lower.contains('sticker') ||
      lower.contains('📷')) {
    return MediaHubCategory.photos;
  }

  return MediaHubCategory.documents;
}

final RegExp _urlRegex = RegExp(
  r'''(?:https?://[^\s<>"{}|\\^`\[\]]+|\bwww\.[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+(?:/[^\s<>"{}|\\^`\[\]]*)?)''',
  caseSensitive: false,
);

String _trimTrailingUrlPunctuation(String raw) {
  var candidate = raw.trim();
  while (candidate.isNotEmpty) {
    final last = candidate[candidate.length - 1];
    if (last == '.' ||
        last == ',' ||
        last == ';' ||
        last == ':' ||
        last == '!' ||
        last == '?' ||
        last == '\'' ||
        last == '"') {
      candidate = candidate.substring(0, candidate.length - 1);
      continue;
    }
    if (last == ')') {
      final openCount = '('.allMatches(candidate).length;
      final closeCount = ')'.allMatches(candidate).length;
      if (closeCount > openCount) {
        candidate = candidate.substring(0, candidate.length - 1);
        continue;
      }
    }
    if (last == ']') {
      final openCount = '['.allMatches(candidate).length;
      final closeCount = ']'.allMatches(candidate).length;
      if (closeCount > openCount) {
        candidate = candidate.substring(0, candidate.length - 1);
        continue;
      }
    }
    break;
  }
  return candidate;
}

/// Normalizes a URL by prepending `https://` when missing a scheme.
String normalizeUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return trimmed;
  }
  return 'https://$trimmed';
}

/// Extracts the lowercase host without a leading `www.` prefix.
String extractDomain(String rawUrl) {
  final normalized = normalizeUrl(rawUrl);
  final uri = Uri.tryParse(normalized);
  final host = uri?.host.toLowerCase() ?? '';
  if (host.isEmpty) return rawUrl;
  return host.startsWith('www.') ? host.substring(4) : host;
}

/// Extracts deduplicated HTTP/HTTPS/www URLs from [text].
List<String> extractUrlsFromText(String text) {
  if (text.trim().isEmpty) return const [];
  final matches = _urlRegex.allMatches(text);
  final seenNormalized = <String>{};
  final urls = <String>[];

  for (final match in matches) {
    final raw = _trimTrailingUrlPunctuation(match.group(0) ?? '');
    if (raw.isEmpty) continue;
    final normalizedKey = normalizeUrl(raw).toLowerCase();
    if (seenNormalized.add(normalizedKey)) {
      urls.add(raw);
    }
  }
  return urls;
}

/// Builds a unified, newest-first list of [MediaHubItem]s from archived
/// media messages and link-containing text messages.
List<MediaHubItem> buildMediaHubItems({
  required List<MessageModel> mediaMessages,
  required List<MessageModel> linkMessages,
  bool resolveFileSizes = true,
}) {
  final items = <MediaHubItem>[];

  // Keep newest entry per unique normalized mediaPath
  final sortedMedia = List<MessageModel>.from(mediaMessages)
    ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  final seenMediaPaths = <String>{};

  for (final msg in sortedMedia) {
    final path = msg.mediaPath?.trim();
    if (path == null || path.isEmpty) continue;
    final normPath = path.toLowerCase();
    if (!seenMediaPaths.add(normPath)) continue;

    final category = classifyMediaPath(path, messageText: msg.message);
    if (category == null) continue;

    int? fileSize;
    if (resolveFileSizes) {
      try {
        final f = File(path);
        if (f.existsSync()) {
          fileSize = f.lengthSync();
        }
      } catch (_) {}
    }

    items.add(
      MediaHubItem(
        message: msg,
        category: category,
        mediaPath: path,
        fileName: p.basename(path),
        fileExtension: _extractExtension(path),
        fileSizeBytes: fileSize,
      ),
    );
  }

  final sortedLinks = List<MessageModel>.from(linkMessages)
    ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  final seenLinkKeys = <String>{};

  for (final msg in sortedLinks) {
    final urls = extractUrlsFromText(msg.message);
    if (urls.isEmpty) continue;
    final msgKey = msg.id?.toString() ?? '${msg.sender}_${msg.app}_${msg.timestamp.millisecondsSinceEpoch}';

    for (final rawUrl in urls) {
      final fullUrl = normalizeUrl(rawUrl);
      final dedupKey = '${msgKey}_${fullUrl.toLowerCase()}';
      if (!seenLinkKeys.add(dedupKey)) continue;

      final domain = extractDomain(rawUrl);
      items.add(
        MediaHubItem(
          message: msg,
          category: MediaHubCategory.links,
          url: fullUrl,
          displayUrl: rawUrl,
          domain: domain,
          fileName: domain.isNotEmpty ? domain : rawUrl,
          fileExtension: '',
        ),
      );
    }
  }

  items.sort((a, b) => b.message.timestamp.compareTo(a.message.timestamp));
  return items;
}

/// Filters [items] by category, search query, app, inclusive local-day date
/// range, and saved status.
List<MediaHubItem> filterMediaHubItems(
  List<MediaHubItem> items, {
  MediaHubCategory category = MediaHubCategory.all,
  String query = '',
  String? appFilter,
  DateTime? startDate,
  DateTime? endDate,
  bool savedOnly = false,
}) {
  final q = query.trim().toLowerCase();
  final appFilterLower = appFilter?.trim().toLowerCase();
  final startFloor = startDate != null
      ? DateTime(startDate.year, startDate.month, startDate.day)
      : null;
  final endCeil = endDate != null
      ? DateTime(endDate.year, endDate.month, endDate.day, 23, 59, 59, 999)
      : null;

  return items.where((item) {
    if (category != MediaHubCategory.all && item.category != category) {
      return false;
    }

    if (appFilterLower != null && appFilterLower.isNotEmpty) {
      if (!item.message.app.toLowerCase().contains(appFilterLower)) {
        return false;
      }
    }

    if (savedOnly && item.message.isSaved != true) {
      return false;
    }

    final ts = item.message.timestamp;
    if (startFloor != null && ts.isBefore(startFloor)) {
      return false;
    }
    if (endCeil != null && ts.isAfter(endCeil)) {
      return false;
    }

    if (q.isNotEmpty) {
      final matches =
          item.fileName.toLowerCase().contains(q) ||
          item.fileExtension.toLowerCase().contains(q) ||
          item.message.sender.toLowerCase().contains(q) ||
          (item.message.senderName ?? '').toLowerCase().contains(q) ||
          item.message.message.toLowerCase().contains(q) ||
          (item.url ?? '').toLowerCase().contains(q) ||
          (item.domain ?? '').toLowerCase().contains(q);
      if (!matches) return false;
    }

    return true;
  }).toList();
}

/// Counts items per [MediaHubCategory], including `all`.
Map<MediaHubCategory, int> countByCategory(List<MediaHubItem> items) {
  final counts = <MediaHubCategory, int>{
    for (final cat in MediaHubCategory.values) cat: 0,
  };
  counts[MediaHubCategory.all] = items.length;
  for (final item in items) {
    counts[item.category] = (counts[item.category] ?? 0) + 1;
  }
  return counts;
}
