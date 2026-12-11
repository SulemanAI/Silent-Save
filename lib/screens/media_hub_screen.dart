import 'dart:async';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';
import 'package:gal/gal.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import '../models/media_hub_item.dart';
import '../services/database_helper.dart';
import '../services/notification_service.dart';
import '../widgets/full_screen_media_viewer.dart';
import '../widgets/video_thumbnail_widget.dart';
import 'conversation_screen.dart';

/// Unified hub to browse, search, and filter all archived photos, videos,
/// voice notes, documents, and extracted URLs across every conversation.
class MediaHubScreen extends StatefulWidget {
  final Future<List<MediaHubItem>> Function()? loadItemsOverride;
  final MediaHubCategory initialCategory;

  const MediaHubScreen({
    super.key,
    this.loadItemsOverride,
    this.initialCategory = MediaHubCategory.all,
  });

  @override
  State<MediaHubScreen> createState() => _MediaHubScreenState();
}

class _MediaHubScreenState extends State<MediaHubScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  Timer? _refreshDebounce;

  bool _isLoading = true;
  int _loadSeq = 0;

  List<MediaHubItem> _allItems = const [];
  String _searchQuery = '';
  String? _appFilter; // null = All Apps, 'whatsapp', 'instagram'
  MediaHubDatePreset _datePreset = MediaHubDatePreset.allTime;
  DateTimeRange? _customRange;
  bool _savedOnly = false;

  // Lazy inline audio playback state for Voice Notes
  AudioPlayer? _audioPlayer;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<void>? _playerCompleteSub;
  String? _playingItemKey;
  bool _isAudioPlaying = false;
  Duration _audioPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;

  static const List<MediaHubCategory> _categories = MediaHubCategory.values;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: _categories.length,
      vsync: this,
      initialIndex: widget.initialCategory.index,
    );
    _tabController.addListener(_onTabChanged);
    if (widget.loadItemsOverride == null) {
      NotificationService.instance.newMessageNotifier.addListener(
        _onNewMessage,
      );
    }
    _loadItems();
  }

  @override
  void dispose() {
    if (widget.loadItemsOverride == null) {
      NotificationService.instance.newMessageNotifier.removeListener(
        _onNewMessage,
      );
    }
    _searchDebounce?.cancel();
    _refreshDebounce?.cancel();
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _searchController.dispose();
    _disposeAudioPlayer();
    super.dispose();
  }

  void _onTabChanged() {
    if (_tabController.indexIsChanging) return;
    final activeCategory = _categories[_tabController.index];
    if (activeCategory != MediaHubCategory.voiceNotes &&
        activeCategory != MediaHubCategory.all &&
        _playingItemKey != null) {
      _stopAudio();
    }
  }

  void _onNewMessage() {
    _refreshDebounce?.cancel();
    _refreshDebounce = Timer(const Duration(milliseconds: 600), () {
      if (mounted) {
        _loadItems(silent: true);
      }
    });
  }

  Future<void> _loadItems({bool silent = false}) async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    if (!silent) {
      setState(() => _isLoading = true);
    }

    try {
      final List<MediaHubItem> loaded;
      if (widget.loadItemsOverride != null) {
        loaded = await widget.loadItemsOverride!();
      } else {
        final mediaMsgs = await DatabaseHelper.instance.getAllMediaMessages();
        final linkMsgs = await DatabaseHelper.instance
            .getAllLinkCandidateMessages();
        loaded = buildMediaHubItems(
          mediaMessages: mediaMsgs,
          linkMessages: linkMsgs,
        );
      }
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _allItems = loaded;
        _isLoading = false;
      });
    } catch (e) {
      debugPrint('[MediaHubScreen] Failed to load items: $e');
      if (mounted && seq == _loadSeq) {
        setState(() => _isLoading = false);
      }
    }
  }

  (DateTime?, DateTime?) _resolvedDateRange() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    switch (_datePreset) {
      case MediaHubDatePreset.allTime:
        return (null, null);
      case MediaHubDatePreset.today:
        return (today, today);
      case MediaHubDatePreset.last7Days:
        return (today.subtract(const Duration(days: 6)), today);
      case MediaHubDatePreset.last30Days:
        return (today.subtract(const Duration(days: 29)), today);
      case MediaHubDatePreset.custom:
        if (_customRange == null) return (null, null);
        return (_customRange!.start, _customRange!.end);
    }
  }

  bool get _hasActiveFilters =>
      _searchQuery.trim().isNotEmpty ||
      _appFilter != null ||
      _datePreset != MediaHubDatePreset.allTime ||
      _savedOnly;

  void _resetFilters() {
    _searchDebounce?.cancel();
    _searchController.clear();
    setState(() {
      _searchQuery = '';
      _appFilter = null;
      _datePreset = MediaHubDatePreset.allTime;
      _customRange = null;
      _savedOnly = false;
    });
  }

  Future<void> _pickCustomDateRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(now.year, now.month, now.day),
      initialDateRange:
          _customRange ??
          DateTimeRange(
            start: now.subtract(const Duration(days: 6)),
            end: DateTime(now.year, now.month, now.day),
          ),
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: ColorScheme.dark(
              primary: Colors.deepPurpleAccent,
              onPrimary: Colors.white,
              surface: Colors.grey.shade900,
              onSurface: Colors.white,
            ),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
    );

    if (picked != null && mounted) {
      setState(() {
        _customRange = picked;
        _datePreset = MediaHubDatePreset.custom;
      });
    }
  }

  // ── Audio Playback (Lazy) ─────────────────────────────────────────────────

  void _ensureAudioPlayer() {
    if (_audioPlayer != null) return;
    final player = AudioPlayer();
    _durationSub = player.onDurationChanged.listen((d) {
      if (mounted) setState(() => _audioDuration = d);
    });
    _positionSub = player.onPositionChanged.listen((p) {
      if (mounted) setState(() => _audioPosition = p);
    });
    _playerStateSub = player.onPlayerStateChanged.listen((state) {
      if (mounted) {
        setState(() => _isAudioPlaying = state == PlayerState.playing);
      }
    });
    _playerCompleteSub = player.onPlayerComplete.listen((_) {
      if (mounted) {
        setState(() {
          _isAudioPlaying = false;
          _audioPosition = Duration.zero;
        });
      }
    });
    _audioPlayer = player;
  }

  Future<void> _toggleVoiceNote(MediaHubItem item) async {
    final path = item.mediaPath;
    if (path == null || !File(path).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }

    _ensureAudioPlayer();
    final player = _audioPlayer!;

    if (_playingItemKey == item.uniqueKey) {
      if (_isAudioPlaying) {
        await player.pause();
      } else {
        await player.resume();
      }
      return;
    }

    try {
      await player.stop();
      setState(() {
        _playingItemKey = item.uniqueKey;
        _audioPosition = Duration.zero;
        _audioDuration = Duration.zero;
      });
      await player.play(DeviceFileSource(path));
    } catch (e) {
      _showSnack('Unable to play voice note: $e');
    }
  }

  Future<void> _stopAudio() async {
    try {
      await _audioPlayer?.stop();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _playingItemKey = null;
        _isAudioPlaying = false;
        _audioPosition = Duration.zero;
        _audioDuration = Duration.zero;
      });
    }
  }

  void _disposeAudioPlayer() {
    _durationSub?.cancel();
    _positionSub?.cancel();
    _playerStateSub?.cancel();
    _playerCompleteSub?.cancel();
    _audioPlayer?.dispose();
    _audioPlayer = null;
  }

  // ── Item Actions ──────────────────────────────────────────────────────────

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _jumpToChat(MediaHubItem item) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ConversationScreen(
          sender: item.message.sender,
          app: item.message.app,
          initialAvatarPath: item.message.avatarPath,
          initialMessageId: item.message.id,
        ),
      ),
    );
  }

  void _openMediaViewer(
    MediaHubItem tappedItem,
    List<MediaHubItem> groupItems,
  ) {
    final tappedPath = tappedItem.mediaPath;
    if (tappedPath == null || !File(tappedPath).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }

    final validItems = groupItems
        .where((i) => i.mediaPath != null && File(i.mediaPath!).existsSync())
        .toList();
    if (validItems.isEmpty) {
      _showSnack('File is no longer available on device');
      return;
    }

    final initialIndex = validItems.indexWhere(
      (i) => i.uniqueKey == tappedItem.uniqueKey,
    );
    Navigator.of(context).push(
      PageRouteBuilder(
        opaque: false,
        barrierColor: Colors.black.withValues(alpha: 0.92),
        pageBuilder: (ctx, animation, _) {
          return FadeTransition(
            opacity: animation,
            child: FullScreenMediaViewer(
              paths: validItems.map((i) => i.mediaPath!).toList(),
              heroTags: validItems
                  .map((i) => 'hub_${i.uniqueKey}')
                  .toList(),
              initialIndex: initialIndex >= 0 ? initialIndex : 0,
              type: tappedItem.category == MediaHubCategory.videos
                  ? 'video'
                  : 'image',
              reverseOrder: false,
            ),
          );
        },
      ),
    );
  }

  Future<void> _openDocument(MediaHubItem item) async {
    final path = item.mediaPath;
    if (path == null || !File(path).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }
    final opened = await NotificationService.instance.openFile(path);
    if (!opened) {
      _showSnack('No app found to open ${item.fileName}');
    }
  }

  Future<void> _openLink(MediaHubItem item) async {
    final url = item.url;
    if (url == null || url.isEmpty) return;
    final opened = await NotificationService.instance.openUrl(url);
    if (!opened) {
      await Clipboard.setData(ClipboardData(text: url));
      _showSnack('Could not open browser • Link copied to clipboard');
    }
  }

  Future<void> _shareItem(MediaHubItem item) async {
    if (item.category == MediaHubCategory.links) {
      final url = item.url;
      if (url == null || url.isEmpty) return;
      await SharePlus.instance.share(ShareParams(text: url));
      return;
    }

    final path = item.mediaPath;
    if (path == null || !File(path).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }
    await SharePlus.instance.share(ShareParams(files: [XFile(path)]));
  }

  Future<void> _copyItem(MediaHubItem item) async {
    if (item.category == MediaHubCategory.links) {
      final url = item.url;
      if (url == null || url.isEmpty) return;
      await Clipboard.setData(ClipboardData(text: url));
      _showSnack('Link copied');
      return;
    }

    final path = item.mediaPath;
    if (path == null || !File(path).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }
    final copied = await NotificationService.instance.copyMediaToClipboard(
      filePath: path,
    );
    _showSnack(copied ? 'Copied to clipboard' : 'Could not copy file');
  }

  Future<void> _saveMediaItem(MediaHubItem item) async {
    final path = item.mediaPath;
    if (path == null || !File(path).existsSync()) {
      _showSnack('File is no longer available on device');
      return;
    }

    try {
      if (item.category == MediaHubCategory.voiceNotes) {
        final downloads = Directory('/storage/emulated/0/Download/SilentSave');
        if (!await downloads.exists()) {
          await downloads.create(recursive: true);
        }
        await File(path).copy('${downloads.path}/${item.fileName}');
        _showSnack('Audio saved to Downloads/SilentSave');
        return;
      }

      final hasAccess = await Gal.hasAccess();
      if (!hasAccess) {
        await Gal.requestAccess();
      }
      if (item.category == MediaHubCategory.videos) {
        await Gal.putVideo(path);
        _showSnack('Video saved to Gallery');
      } else {
        await Gal.putImage(path);
        _showSnack('Image saved to Gallery');
      }
    } catch (e) {
      _showSnack('Error saving file: $e');
    }
  }

  void _showMediaOptionsSheet(MediaHubItem item) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.grey.shade900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  item.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                subtitle: Text(
                  '${item.displaySender} • ${_formatTimestamp(item.message.timestamp)} • ${item.formatRetentionLeft()}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              ListTile(
                leading: const Icon(
                  Icons.chat_bubble_outline,
                  color: Colors.deepPurpleAccent,
                ),
                title: const Text(
                  'Jump to Chat',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _jumpToChat(item);
                },
              ),
              ListTile(
                leading: const Icon(Icons.share, color: Colors.tealAccent),
                title: const Text(
                  'Share',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _shareItem(item);
                },
              ),
              ListTile(
                leading: const Icon(Icons.copy, color: Colors.cyanAccent),
                title: const Text(
                  'Copy to Clipboard',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _copyItem(item);
                },
              ),
              if (item.category == MediaHubCategory.photos ||
                  item.category == MediaHubCategory.videos ||
                  item.category == MediaHubCategory.voiceNotes)
                ListTile(
                  leading: const Icon(
                    Icons.download_rounded,
                    color: Colors.amberAccent,
                  ),
                  title: Text(
                    item.category == MediaHubCategory.voiceNotes
                        ? 'Save to Downloads'
                        : 'Save to Gallery',
                    style: const TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _saveMediaItem(item);
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  // ── Formatting Helpers ────────────────────────────────────────────────────

  String _formatTimestamp(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(dt.year, dt.month, dt.day);
    final timeStr = DateFormat('h:mm a').format(dt);
    if (day == today) return 'Today, $timeStr';
    if (day == today.subtract(const Duration(days: 1))) {
      return 'Yesterday, $timeStr';
    }
    return '${DateFormat('MMM d').format(dt)}, $timeStr';
  }

  String _formatDateHeader(DateTime dt) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(dt.year, dt.month, dt.day);
    if (day == today) return 'Today';
    if (day == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return DateFormat('MMM d, yyyy').format(dt);
  }

  String _formatDuration(Duration d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.inMinutes.remainder(60))}:${two(d.inSeconds.remainder(60))}';
  }

  Widget _buildAppBadge(String app, {double size = 14}) {
    final lower = app.toLowerCase();
    if (lower.contains('whatsapp')) {
      return FaIcon(
        FontAwesomeIcons.whatsapp,
        size: size,
        color: Colors.greenAccent,
      );
    }
    if (lower.contains('instagram')) {
      return FaIcon(
        FontAwesomeIcons.instagram,
        size: size,
        color: Colors.pinkAccent,
      );
    }
    return Icon(Icons.message_rounded, size: size, color: Colors.grey.shade400);
  }

  IconData _categoryIcon(MediaHubCategory cat) {
    switch (cat) {
      case MediaHubCategory.all:
        return Icons.perm_media_rounded;
      case MediaHubCategory.photos:
        return Icons.photo_library_rounded;
      case MediaHubCategory.videos:
        return Icons.videocam_rounded;
      case MediaHubCategory.voiceNotes:
        return Icons.graphic_eq_rounded;
      case MediaHubCategory.documents:
        return Icons.description_rounded;
      case MediaHubCategory.links:
        return Icons.link_rounded;
    }
  }

  Color _docBadgeColor(String ext) {
    switch (ext) {
      case 'pdf':
        return Colors.redAccent;
      case 'doc':
      case 'docx':
      case 'rtf':
      case 'odt':
        return Colors.blueAccent;
      case 'xls':
      case 'xlsx':
      case 'csv':
      case 'ods':
        return Colors.greenAccent.shade700;
      case 'ppt':
      case 'pptx':
        return Colors.deepOrangeAccent;
      case 'zip':
      case 'rar':
      case '7z':
        return Colors.amber.shade700;
      default:
        return Colors.deepPurpleAccent;
    }
  }

  Widget _buildRetentionBadge(MediaHubItem item, {bool compact = false}) {
    final isSaved = item.message.isSaved == true;
    final Color color;
    final IconData icon;
    if (isSaved) {
      color = Colors.amberAccent;
      icon = Icons.star_rounded;
    } else if (item.isExpiringUrgent()) {
      color = Colors.redAccent;
      icon = Icons.timer_outlined;
    } else if (item.isExpiringSoon()) {
      color = Colors.amberAccent;
      icon = Icons.timer_outlined;
    } else {
      color = Colors.tealAccent;
      icon = Icons.schedule_rounded;
    }

    final label = item.formatRetentionLeft(compact: compact);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 8,
        vertical: compact ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: compact
            ? Colors.black.withValues(alpha: 0.72)
            : color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: color.withValues(alpha: compact ? 0.55 : 0.4),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: compact ? 11 : 12, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: compact ? 10 : 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  // ── Build UI ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final (startDate, endDate) = _resolvedDateRange();
    final filteredBase = filterMediaHubItems(
      _allItems,
      category: MediaHubCategory.all,
      query: _searchQuery,
      appFilter: _appFilter,
      startDate: startDate,
      endDate: endDate,
      savedOnly: _savedOnly,
    );
    final counts = countByCategory(filteredBase);

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Media & Links Hub',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.deepPurple.shade800,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: () => _loadItems(),
          ),
        ],
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black87],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: Column(
          children: [
            _buildSearchAndFilters(filteredBase.length, _allItems.length),
            _buildTabBar(counts),
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(
                        color: Colors.deepPurpleAccent,
                      ),
                    )
                  : TabBarView(
                      controller: _tabController,
                      children: _categories.map((cat) {
                        final catItems = cat == MediaHubCategory.all
                            ? filteredBase
                            : filteredBase
                                .where((i) => i.category == cat)
                                .toList();
                        return _buildCategoryView(cat, catItems);
                      }).toList(),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchAndFilters(int filteredCount, int totalCount) {
    final customLabel =
        _datePreset == MediaHubDatePreset.custom && _customRange != null
        ? '${DateFormat('MMM d').format(_customRange!.start)} – ${DateFormat('MMM d').format(_customRange!.end)}'
        : MediaHubDatePreset.custom.label;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _searchController,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            decoration: InputDecoration(
              hintText: 'Search files, links, senders, captions...',
              hintStyle: TextStyle(color: Colors.grey.shade500, fontSize: 13),
              prefixIcon: Icon(Icons.search, color: Colors.grey.shade400),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      icon: Icon(Icons.close, color: Colors.grey.shade400),
                      onPressed: () {
                        _searchDebounce?.cancel();
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                    )
                  : null,
              isDense: true,
              filled: true,
              fillColor: Colors.grey.shade800.withValues(alpha: 0.65),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
            ),
            onChanged: (value) {
              _searchDebounce?.cancel();
              _searchDebounce = Timer(const Duration(milliseconds: 220), () {
                if (mounted) {
                  setState(() => _searchQuery = value);
                }
              });
            },
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _buildFilterChip(
                  label: 'All Apps',
                  selected: _appFilter == null,
                  onSelected: () => setState(() => _appFilter = null),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: 'WhatsApp',
                  selected: _appFilter == 'whatsapp',
                  selectedColor: Colors.green.shade700,
                  onSelected: () => setState(() => _appFilter = 'whatsapp'),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: 'Instagram',
                  selected: _appFilter == 'instagram',
                  selectedColor: Colors.pink.shade700,
                  onSelected: () => setState(() => _appFilter = 'instagram'),
                ),
                const SizedBox(width: 10),
                Container(width: 1, height: 22, color: Colors.white24),
                const SizedBox(width: 10),
                _buildFilterChip(
                  label: MediaHubDatePreset.allTime.label,
                  selected: _datePreset == MediaHubDatePreset.allTime,
                  onSelected: () =>
                      setState(() => _datePreset = MediaHubDatePreset.allTime),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: MediaHubDatePreset.today.label,
                  selected: _datePreset == MediaHubDatePreset.today,
                  onSelected: () =>
                      setState(() => _datePreset = MediaHubDatePreset.today),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: MediaHubDatePreset.last7Days.label,
                  selected: _datePreset == MediaHubDatePreset.last7Days,
                  onSelected: () => setState(
                    () => _datePreset = MediaHubDatePreset.last7Days,
                  ),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: MediaHubDatePreset.last30Days.label,
                  selected: _datePreset == MediaHubDatePreset.last30Days,
                  onSelected: () => setState(
                    () => _datePreset = MediaHubDatePreset.last30Days,
                  ),
                ),
                const SizedBox(width: 6),
                _buildFilterChip(
                  label: customLabel,
                  icon: Icons.date_range_rounded,
                  selected: _datePreset == MediaHubDatePreset.custom,
                  onSelected: _pickCustomDateRange,
                ),
                const SizedBox(width: 10),
                Container(width: 1, height: 22, color: Colors.white24),
                const SizedBox(width: 10),
                FilterChip(
                  avatar: Icon(
                    Icons.star_rounded,
                    size: 16,
                    color: _savedOnly ? Colors.amber : Colors.grey.shade400,
                  ),
                  label: const Text('Saved'),
                  selected: _savedOnly,
                  onSelected: (v) => setState(() => _savedOnly = v),
                  selectedColor: Colors.amber.shade900.withValues(alpha: 0.6),
                  backgroundColor: Colors.grey.shade800.withValues(alpha: 0.6),
                  labelStyle: TextStyle(
                    color: _savedOnly ? Colors.amberAccent : Colors.white70,
                    fontSize: 12,
                  ),
                  visualDensity: VisualDensity.compact,
                  side: BorderSide.none,
                ),
              ],
            ),
          ),
          if (_hasActiveFilters) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Showing $filteredCount of $totalCount items',
                    style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
                  ),
                ),
                TextButton.icon(
                  onPressed: _resetFilters,
                  icon: const Icon(Icons.clear_all, size: 16),
                  label: const Text('Reset'),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.cyanAccent,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterChip({
    required String label,
    required bool selected,
    required VoidCallback onSelected,
    Color? selectedColor,
    IconData? icon,
  }) {
    return ChoiceChip(
      avatar: icon != null
          ? Icon(
              icon,
              size: 15,
              color: selected ? Colors.white : Colors.grey.shade400,
            )
          : null,
      label: Text(label),
      selected: selected,
      onSelected: (_) => onSelected(),
      selectedColor: selectedColor ?? Colors.deepPurpleAccent,
      backgroundColor: Colors.grey.shade800.withValues(alpha: 0.6),
      labelStyle: TextStyle(
        color: selected ? Colors.white : Colors.white70,
        fontSize: 12,
        fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
      ),
      visualDensity: VisualDensity.compact,
      side: BorderSide.none,
      showCheckmark: false,
    );
  }

  Widget _buildTabBar(Map<MediaHubCategory, int> counts) {
    return Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Colors.white12)),
      ),
      child: TabBar(
        controller: _tabController,
        isScrollable: true,
        tabAlignment: TabAlignment.start,
        indicatorColor: Colors.cyanAccent,
        labelColor: Colors.cyanAccent,
        unselectedLabelColor: Colors.grey.shade400,
        tabs: _categories.map((cat) {
          final count = counts[cat] ?? 0;
          return Tab(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(_categoryIcon(cat), size: 16),
                const SizedBox(width: 6),
                Text('${cat.label} ($count)'),
              ],
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildCategoryView(
    MediaHubCategory category,
    List<MediaHubItem> items,
  ) {
    if (items.isEmpty) {
      return _buildEmptyState(category);
    }

    switch (category) {
      case MediaHubCategory.all:
        return _buildAllList(items);
      case MediaHubCategory.photos:
        return _buildPhotosGrid(items);
      case MediaHubCategory.videos:
        return _buildVideosGrid(items);
      case MediaHubCategory.voiceNotes:
        return _buildVoiceNotesList(items);
      case MediaHubCategory.documents:
        return _buildDocumentsList(items);
      case MediaHubCategory.links:
        return _buildLinksList(items);
    }
  }

  Widget _buildEmptyState(MediaHubCategory category) {
    final isFiltered = _hasActiveFilters;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _categoryIcon(category),
              size: 56,
              color: Colors.grey.shade600,
            ),
            const SizedBox(height: 12),
            Text(
              isFiltered
                  ? 'No ${category == MediaHubCategory.all ? 'items' : category.label.toLowerCase()} match your filters'
                  : 'No archived ${category == MediaHubCategory.all ? 'media or links' : category.label.toLowerCase()} yet',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              isFiltered
                  ? 'Try adjusting your search query, app, or date range.'
                  : 'Archived media and URLs from your chats will appear here.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade500, fontSize: 13),
            ),
            if (isFiltered) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: _resetFilters,
                icon: const Icon(Icons.clear_all),
                label: const Text('Clear Filters'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.cyanAccent,
                  side: const BorderSide(color: Colors.cyanAccent),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ── All Tab ───────────────────────────────────────────────────────────────

  Widget _buildAllList(List<MediaHubItem> items) {
    final photos = items
        .where((i) => i.category == MediaHubCategory.photos)
        .toList();
    final videos = items
        .where((i) => i.category == MediaHubCategory.videos)
        .toList();

    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final header = _formatDateHeader(item.message.timestamp);
        final prevHeader = index > 0
            ? _formatDateHeader(items[index - 1].message.timestamp)
            : null;
        final showHeader = index == 0 || header != prevHeader;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showHeader)
              Padding(
                padding: EdgeInsets.only(top: index == 0 ? 0 : 10, bottom: 6),
                child: Text(
                  header,
                  style: TextStyle(
                    color: Colors.grey.shade400,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            _buildUnifiedCard(item, photos: photos, videos: videos),
          ],
        );
      },
    );
  }

  Widget _buildUnifiedCard(
    MediaHubItem item, {
    required List<MediaHubItem> photos,
    required List<MediaHubItem> videos,
  }) {
    final onTap = switch (item.category) {
      MediaHubCategory.photos => () => _openMediaViewer(item, photos),
      MediaHubCategory.videos => () => _openMediaViewer(item, videos),
      MediaHubCategory.voiceNotes => () => _toggleVoiceNote(item),
      MediaHubCategory.documents => () => _openDocument(item),
      MediaHubCategory.links => () => _openLink(item),
      MediaHubCategory.all => () {},
    };

    return Card(
      color: Colors.grey.shade800.withValues(alpha: 0.55),
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        leading: _buildLeadingPreview(item),
        title: Row(
          children: [
            Expanded(
              child: Text(
                item.category == MediaHubCategory.links
                    ? (item.displayUrl ?? item.url ?? item.fileName)
                    : item.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: item.category == MediaHubCategory.links
                      ? Colors.cyanAccent
                      : Colors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
            ),
            if (item.message.isSaved == true)
              const Padding(
                padding: EdgeInsets.only(left: 4),
                child: Icon(Icons.star_rounded, color: Colors.amber, size: 16),
              ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _buildAppBadge(item.message.app, size: 12),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${item.displaySender} • ${DateFormat('h:mm a').format(item.message.timestamp)}${item.formattedSize.isNotEmpty ? ' • ${item.formattedSize}' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.grey.shade400, fontSize: 12),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              _buildRetentionBadge(item),
            ],
          ),
        ),
        trailing: _buildItemPopupMenu(item),
        onTap: onTap,
      ),
    );
  }

  Widget _buildLeadingPreview(MediaHubItem item) {
    final path = item.mediaPath;
    switch (item.category) {
      case MediaHubCategory.photos:
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 48,
            height: 48,
            child: path != null && File(path).existsSync()
                ? Image.file(
                    File(path),
                    fit: BoxFit.cover,
                    cacheWidth: 160,
                    errorBuilder: (_, _, _) => _iconBox(Icons.broken_image),
                  )
                : _iconBox(Icons.photo_outlined),
          ),
        );
      case MediaHubCategory.videos:
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 48,
            height: 48,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (path != null && File(path).existsSync())
                  VideoThumbnailWidget(videoPath: path)
                else
                  _iconBox(Icons.videocam_outlined),
                Container(
                  color: Colors.black38,
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
              ],
            ),
          ),
        );
      case MediaHubCategory.voiceNotes:
        final isActive = _playingItemKey == item.uniqueKey && _isAudioPlaying;
        return CircleAvatar(
          radius: 22,
          backgroundColor: Colors.deepPurple.shade700,
          child: Icon(
            isActive ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: Colors.white,
          ),
        );
      case MediaHubCategory.documents:
        final extLabel = item.fileExtension.isEmpty
            ? 'DOC'
            : item.fileExtension.toUpperCase();
        return Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: _docBadgeColor(item.fileExtension).withValues(alpha: 0.22),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: _docBadgeColor(item.fileExtension).withValues(alpha: 0.6),
            ),
          ),
          alignment: Alignment.center,
          child: Text(
            extLabel.length > 4 ? extLabel.substring(0, 4) : extLabel,
            style: TextStyle(
              color: _docBadgeColor(item.fileExtension),
              fontWeight: FontWeight.bold,
              fontSize: 11,
            ),
          ),
        );
      case MediaHubCategory.links:
        return CircleAvatar(
          radius: 22,
          backgroundColor: Colors.cyan.shade900.withValues(alpha: 0.6),
          child: const Icon(Icons.link_rounded, color: Colors.cyanAccent),
        );
      case MediaHubCategory.all:
        return _iconBox(Icons.perm_media_rounded);
    }
  }

  Widget _iconBox(IconData icon) {
    return Container(
      color: Colors.grey.shade900,
      alignment: Alignment.center,
      child: Icon(icon, color: Colors.white54, size: 22),
    );
  }

  Widget _buildItemPopupMenu(MediaHubItem item) {
    return PopupMenuButton<String>(
      icon: Icon(Icons.more_vert, color: Colors.grey.shade400),
      color: Colors.grey.shade900,
      onSelected: (action) {
        switch (action) {
          case 'open':
            if (item.category == MediaHubCategory.documents) {
              _openDocument(item);
            } else if (item.category == MediaHubCategory.links) {
              _openLink(item);
            }
            break;
          case 'chat':
            _jumpToChat(item);
            break;
          case 'share':
            _shareItem(item);
            break;
          case 'copy':
            _copyItem(item);
            break;
          case 'save':
            _saveMediaItem(item);
            break;
        }
      },
      itemBuilder: (ctx) => [
        if (item.category == MediaHubCategory.documents ||
            item.category == MediaHubCategory.links)
          const PopupMenuItem(
            value: 'open',
            child: Row(
              children: [
                Icon(Icons.open_in_new, size: 18, color: Colors.cyanAccent),
                SizedBox(width: 10),
                Text('Open', style: TextStyle(color: Colors.white)),
              ],
            ),
          ),
        const PopupMenuItem(
          value: 'chat',
          child: Row(
            children: [
              Icon(
                Icons.chat_bubble_outline,
                size: 18,
                color: Colors.deepPurpleAccent,
              ),
              SizedBox(width: 10),
              Text('Jump to Chat', style: TextStyle(color: Colors.white)),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'share',
          child: Row(
            children: [
              Icon(Icons.share, size: 18, color: Colors.tealAccent),
              SizedBox(width: 10),
              Text('Share', style: TextStyle(color: Colors.white)),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'copy',
          child: Row(
            children: [
              Icon(Icons.copy, size: 18, color: Colors.white70),
              SizedBox(width: 10),
              Text('Copy', style: TextStyle(color: Colors.white)),
            ],
          ),
        ),
        if (item.category == MediaHubCategory.photos ||
            item.category == MediaHubCategory.videos ||
            item.category == MediaHubCategory.voiceNotes)
          PopupMenuItem(
            value: 'save',
            child: Row(
              children: [
                const Icon(
                  Icons.download_rounded,
                  size: 18,
                  color: Colors.amberAccent,
                ),
                const SizedBox(width: 10),
                Text(
                  item.category == MediaHubCategory.voiceNotes
                      ? 'Save to Downloads'
                      : 'Save to Gallery',
                  style: const TextStyle(color: Colors.white),
                ),
              ],
            ),
          ),
      ],
    );
  }

  // ── Photos Tab ────────────────────────────────────────────────────────────

  Widget _buildPhotosGrid(List<MediaHubItem> items) {
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final path = item.mediaPath;
        final exists = path != null && File(path).existsSync();

        return GestureDetector(
          onTap: () => _openMediaViewer(item, items),
          onLongPress: () => _showMediaOptionsSheet(item),
          child: Hero(
            tag: 'hub_${item.uniqueKey}',
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (exists)
                    Image.file(
                      File(path),
                      fit: BoxFit.cover,
                      cacheWidth: 360,
                      errorBuilder: (_, _, _) => Container(
                        color: Colors.grey.shade900,
                        child: const Icon(
                          Icons.broken_image,
                          color: Colors.white54,
                        ),
                      ),
                    )
                  else
                    Container(
                      color: Colors.grey.shade900,
                      child: const Icon(
                        Icons.image_not_supported_outlined,
                        color: Colors.white38,
                      ),
                    ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Colors.transparent, Colors.black87],
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                        ),
                      ),
                      child: Text(
                        item.message.sender,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 4,
                    left: 4,
                    child: _buildRetentionBadge(item, compact: true),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── Videos Tab ────────────────────────────────────────────────────────────

  Widget _buildVideosGrid(List<MediaHubItem> items) {
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final path = item.mediaPath;
        final exists = path != null && File(path).existsSync();

        return GestureDetector(
          onTap: () => _openMediaViewer(item, items),
          onLongPress: () => _showMediaOptionsSheet(item),
          child: Hero(
            tag: 'hub_${item.uniqueKey}',
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (exists)
                    VideoThumbnailWidget(videoPath: path)
                  else
                    Container(
                      color: Colors.grey.shade900,
                      child: const Icon(
                        Icons.videocam_off_outlined,
                        color: Colors.white38,
                      ),
                    ),
                  Container(color: Colors.black26),
                  const Center(
                    child: CircleAvatar(
                      radius: 18,
                      backgroundColor: Colors.black54,
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 24,
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Colors.transparent, Colors.black87],
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                        ),
                      ),
                      child: Text(
                        item.message.sender,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 4,
                    left: 4,
                    child: _buildRetentionBadge(item, compact: true),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── Voice Notes Tab ───────────────────────────────────────────────────────

  Widget _buildVoiceNotesList(List<MediaHubItem> items) {
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final isActive = _playingItemKey == item.uniqueKey;
        final maxMs = _audioDuration.inMilliseconds > 0
            ? _audioDuration.inMilliseconds.toDouble()
            : 1.0;
        final posMs = isActive
            ? _audioPosition.inMilliseconds.toDouble().clamp(0.0, maxMs)
            : 0.0;

        return Card(
          color: Colors.grey.shade800.withValues(alpha: 0.55),
          margin: const EdgeInsets.only(bottom: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    IconButton(
                      iconSize: 38,
                      padding: EdgeInsets.zero,
                      color: Colors.deepPurpleAccent,
                      icon: Icon(
                        isActive && _isAudioPlaying
                            ? Icons.pause_circle_filled
                            : Icons.play_circle_filled,
                      ),
                      onPressed: () => _toggleVoiceNote(item),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              _buildAppBadge(item.message.app, size: 12),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '${item.displaySender} • ${_formatTimestamp(item.message.timestamp)}${item.formattedSize.isNotEmpty ? ' • ${item.formattedSize}' : ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.grey.shade400,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          _buildRetentionBadge(item),
                        ],
                      ),
                    ),
                    _buildItemPopupMenu(item),
                  ],
                ),
                if (isActive) ...[
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Text(
                        _formatDuration(_audioPosition),
                        style: TextStyle(
                          color: Colors.grey.shade300,
                          fontSize: 11,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          value: posMs,
                          min: 0,
                          max: maxMs,
                          activeColor: Colors.deepPurpleAccent,
                          inactiveColor: Colors.white24,
                          onChanged: (v) {
                            _audioPlayer?.seek(
                              Duration(milliseconds: v.toInt()),
                            );
                          },
                        ),
                      ),
                      Text(
                        _formatDuration(_audioDuration),
                        style: TextStyle(
                          color: Colors.grey.shade300,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  // ── Documents Tab ─────────────────────────────────────────────────────────

  Widget _buildDocumentsList(List<MediaHubItem> items) {
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final badgeColor = _docBadgeColor(item.fileExtension);
        final extLabel = item.fileExtension.isEmpty
            ? 'FILE'
            : item.fileExtension.toUpperCase();

        return Card(
          color: Colors.grey.shade800.withValues(alpha: 0.55),
          margin: const EdgeInsets.only(bottom: 8),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 6,
            ),
            leading: Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: badgeColor.withValues(alpha: 0.6)),
              ),
              alignment: Alignment.center,
              child: Text(
                extLabel.length > 4 ? extLabel.substring(0, 4) : extLabel,
                style: TextStyle(
                  color: badgeColor,
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                ),
              ),
            ),
            title: Text(
              item.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                fontSize: 14,
              ),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _buildAppBadge(item.message.app, size: 12),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '${item.displaySender} • ${_formatTimestamp(item.message.timestamp)}${item.formattedSize.isNotEmpty ? ' • ${item.formattedSize}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.grey.shade400,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  _buildRetentionBadge(item),
                ],
              ),
            ),
            trailing: _buildItemPopupMenu(item),
            onTap: () => _openDocument(item),
          ),
        );
      },
    );
  }

  // ── Links Tab ─────────────────────────────────────────────────────────────

  Widget _buildLinksList(List<MediaHubItem> items) {
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final rawText = item.message.message.trim();
        final urlText = item.displayUrl ?? item.url ?? '';
        final showSnippet = rawText.isNotEmpty && rawText != urlText;

        return Card(
          color: Colors.grey.shade800.withValues(alpha: 0.55),
          margin: const EdgeInsets.only(bottom: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _openLink(item),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      CircleAvatar(
                        radius: 16,
                        backgroundColor: Colors.cyan.shade900.withValues(
                          alpha: 0.65,
                        ),
                        child: const Icon(
                          Icons.link_rounded,
                          color: Colors.cyanAccent,
                          size: 18,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.cyan.shade900.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            item.domain ?? 'link',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.cyanAccent,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _buildRetentionBadge(item),
                      const Spacer(),
                      _buildAppBadge(item.message.app, size: 13),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    urlText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.lightBlueAccent,
                      fontSize: 13,
                      decoration: TextDecoration.underline,
                      decorationColor: Colors.lightBlueAccent,
                    ),
                  ),
                  if (showSnippet) ...[
                    const SizedBox(height: 6),
                    Text(
                      rawText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.grey.shade300,
                        fontSize: 12,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${item.displaySender} • ${_formatTimestamp(item.message.timestamp)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.grey.shade400,
                            fontSize: 11,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.open_in_new, size: 18),
                        color: Colors.cyanAccent,
                        tooltip: 'Open link',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _openLink(item),
                      ),
                      IconButton(
                        icon: const Icon(Icons.copy, size: 18),
                        color: Colors.white70,
                        tooltip: 'Copy link',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _copyItem(item),
                      ),
                      IconButton(
                        icon: const Icon(Icons.share, size: 18),
                        color: Colors.tealAccent,
                        tooltip: 'Share link',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _shareItem(item),
                      ),
                      IconButton(
                        icon: const Icon(Icons.chat_bubble_outline, size: 18),
                        color: Colors.deepPurpleAccent,
                        tooltip: 'Jump to Chat',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _jumpToChat(item),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
