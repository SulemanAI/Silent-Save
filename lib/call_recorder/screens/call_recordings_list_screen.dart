import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';
import '../controller/call_recorder_controller.dart';
import '../models/call_recording.dart';
import '../repositories/call_recording_repository.dart';
import 'call_recordings_trash_screen.dart';

/// Full Call Recordings list screen:
/// - Lists recordings synced between `silentsave.db` (`call_recordings`) and `MediaStore`
/// - Shows date, duration, and file size
/// - Supports Play (inline M4A audio bar + full-screen MP4 video player), Share, Rename, and Delete
class CallRecordingsListScreen extends StatefulWidget {
  final CallRecorderController controller;

  const CallRecordingsListScreen({super.key, required this.controller});

  @override
  State<CallRecordingsListScreen> createState() =>
      _CallRecordingsListScreenState();
}

class _CallRecordingsListScreenState extends State<CallRecordingsListScreen> {
  final TextEditingController _searchController = TextEditingController();
  final AudioPlayer _audioPlayer = AudioPlayer();

  CallRecordingMode? _modeFilter; // null = All
  String _searchQuery = '';

  // Inline voice playback state
  int? _playingRecordingId;
  String? _playingTitle;
  bool _isAudioPlaying = false;
  Duration _audioPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;

  @override
  void initState() {
    super.initState();
    _audioPlayer.onDurationChanged.listen((d) {
      if (mounted) setState(() => _audioDuration = d);
    });
    _audioPlayer.onPositionChanged.listen((p) {
      if (mounted) setState(() => _audioPosition = p);
    });
    _audioPlayer.onPlayerStateChanged.listen((s) {
      if (mounted) setState(() => _isAudioPlaying = s == PlayerState.playing);
    });
    _audioPlayer.onPlayerComplete.listen((_) {
      if (mounted) {
        setState(() {
          _isAudioPlaying = false;
          _audioPosition = Duration.zero;
        });
      }
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _audioPlayer.dispose();
    super.dispose();
  }

  List<CallRecording> _filtered(List<CallRecording> all) {
    return all.where((rec) {
      if (_modeFilter != null && rec.mode != _modeFilter) return false;
      if (_searchQuery.isNotEmpty) {
        final q = _searchQuery.toLowerCase();
        final matchesName = rec.displayName.toLowerCase().contains(q);
        final matchesNote = (rec.note ?? '').toLowerCase().contains(q);
        if (!matchesName && !matchesNote) return false;
      }
      return true;
    }).toList(growable: false);
  }

  Future<void> _playRecording(CallRecording rec) async {
    try {
      final path = await widget.controller.getReadableFilePath(rec.id);
      if (!mounted) return;

      if (rec.mode == CallRecordingMode.video) {
        await _audioPlayer.pause();
        if (!mounted) return;
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => CallVideoPlayerScreen(
              videoPath: path,
              title: rec.displayName,
            ),
          ),
        );
      } else {
        if (_playingRecordingId == rec.id) {
          if (_isAudioPlaying) {
            await _audioPlayer.pause();
          } else {
            await _audioPlayer.resume();
          }
          return;
        }
        await _audioPlayer.stop();
        setState(() {
          _playingRecordingId = rec.id;
          _playingTitle = rec.displayName;
          _audioPosition = Duration.zero;
          _audioDuration = rec.duration;
        });
        await _audioPlayer.play(DeviceFileSource(path));
      }
    } catch (e) {
      _showSnack('Playback error: $e', isError: true);
    }
  }

  Future<void> _shareRecording(CallRecording rec) async {
    try {
      final path = await widget.controller.getReadableFilePath(rec.id);
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(path, mimeType: rec.mimeType)],
          subject: rec.displayName,
        ),
      );
    } catch (e) {
      _showSnack('Unable to share recording: $e', isError: true);
    }
  }

  Future<void> _renameRecording(CallRecording rec) async {
    final updated = await showRenameCallRecordingDialog(
      context,
      widget.controller,
      rec,
    );
    if (updated != null && _playingRecordingId == rec.id) {
      setState(() => _playingTitle = updated.displayName);
    }
  }

  Future<void> _editNote(CallRecording rec) async {
    await showEditCallNoteDialog(context, widget.controller, rec);
  }

  Future<void> _deleteRecording(CallRecording rec) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Move to Trash?'),
        content: Text(
          'Move "${rec.displayName}" to Call Recordings Trash?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Move to Trash'),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    try {
      if (_playingRecordingId == rec.id) {
        await _audioPlayer.stop();
        setState(() {
          _playingRecordingId = null;
          _playingTitle = null;
          _isAudioPlaying = false;
        });
      }
      final ok = await widget.controller.deleteRecording(rec.id);
      if (ok && mounted) {
        showTimedCallSnackBar(
          context,
          SnackBar(
            duration: const Duration(seconds: 3),
            content: Text('Moved "${rec.displayName}" to Trash'),
            action: SnackBarAction(
              label: 'Undo',
              onPressed: () => widget.controller.restoreRecording(rec.id),
            ),
          ),
        );
      } else {
        _showSnack('Could not move recording to trash', isError: true);
      }
    } catch (e) {
      _showSnack('Move to trash failed: $e', isError: true);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    if (!mounted) return;
    showTimedCallSnackBar(
      context,
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(msg),
        backgroundColor: isError ? Colors.red.shade800 : null,
      ),
      duration: const Duration(seconds: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Call Recordings',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.deepPurple.shade800,
        actions: [
          InkWell(
            onTap: () => widget.controller.reloadRecordings(),
            onLongPress: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      CallRecordingsTrashScreen(controller: widget.controller),
                ),
              ).then((_) => widget.controller.reloadRecordings());
            },
            borderRadius: BorderRadius.circular(50),
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
              child: Icon(Icons.refresh),
            ),
          ),
        ],
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [Colors.grey.shade900, Colors.black],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) {
            final items = _filtered(widget.controller.recordings);
            return Column(
              children: [
                _buildSearchAndFilters(),
                Expanded(
                  child: widget.controller.isLoadingRecordings
                      ? const Center(child: CircularProgressIndicator())
                      : items.isEmpty
                      ? _buildEmptyState()
                      : RefreshIndicator(
                          onRefresh: widget.controller.reloadRecordings,
                          child: ListView.builder(
                            padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                            itemCount: items.length,
                            itemBuilder: (ctx, idx) =>
                                _buildRecordingCard(items[idx]),
                          ),
                        ),
                ),
                if (_playingRecordingId != null) _buildInlineAudioBar(),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildSearchAndFilters() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(
        children: [
          CallStorageMeterCard(
            controller: widget.controller,
            compact: true,
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _searchController,
            onChanged: (v) => setState(() => _searchQuery = v.trim()),
            decoration: InputDecoration(
              hintText: 'Search recordings or notes...',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                    )
                  : null,
              filled: true,
              fillColor: Colors.grey.shade800.withValues(alpha: 0.6),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(vertical: 0),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              ChoiceChip(
                label: const Text('All'),
                selected: _modeFilter == null,
                onSelected: (_) => setState(() => _modeFilter = null),
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                avatar: const Icon(Icons.videocam, size: 16),
                label: const Text('Video (MP4)'),
                selected: _modeFilter == CallRecordingMode.video,
                onSelected: (_) =>
                    setState(() => _modeFilter = CallRecordingMode.video),
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                avatar: const Icon(Icons.mic, size: 16),
                label: const Text('Voice (M4A)'),
                selected: _modeFilter == CallRecordingMode.voice,
                onSelected: (_) =>
                    setState(() => _modeFilter = CallRecordingMode.voice),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingCard(CallRecording rec) {
    final isVideo = rec.mode == CallRecordingMode.video;
    final isPlayingThis = _playingRecordingId == rec.id && _isAudioPlaying;

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 5),
      color: Colors.grey.shade900.withValues(alpha: 0.85),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isPlayingThis
              ? Colors.deepPurpleAccent
              : Colors.grey.shade800.withValues(alpha: 0.7),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => _playRecording(rec),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: (isVideo ? Colors.blue : Colors.teal).withValues(
                    alpha: 0.18,
                  ),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isVideo
                      ? Icons.play_circle_fill
                      : (isPlayingThis ? Icons.pause_rounded : Icons.mic),
                  color: isVideo ? Colors.lightBlueAccent : Colors.tealAccent,
                  size: 26,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      rec.displayName,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                        color: Colors.white,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          formatRecordingDate(rec.createdAt),
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade400,
                          ),
                        ),
                        Text('•', style: TextStyle(color: Colors.grey.shade600)),
                        Text(
                          formatRecordingDuration(rec.duration),
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade300,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        Text('•', style: TextStyle(color: Colors.grey.shade600)),
                        Text(
                          formatRecordingBytes(rec.sizeBytes),
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade400,
                          ),
                        ),
                        if (rec.isPartial)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.orange.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: Colors.orange.withValues(alpha: 0.6),
                              ),
                            ),
                            child: const Text(
                              'Partial',
                              style: TextStyle(
                                fontSize: 10,
                                color: Colors.orangeAccent,
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (rec.hasNote) ...[
                      const SizedBox(height: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => _editNote(rec),
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: Colors.amberAccent.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Icon(
                                Icons.sticky_note_2_outlined,
                                size: 13,
                                color: Colors.amberAccent,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  rec.note!,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: Colors.amber.shade100,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: rec.hasNote ? 'Edit Note' : 'Add Note',
                icon: Icon(
                  rec.hasNote
                      ? Icons.sticky_note_2
                      : Icons.note_add_outlined,
                  size: 20,
                  color: rec.hasNote ? Colors.amberAccent : null,
                ),
                onPressed: () => _editNote(rec),
              ),
              IconButton(
                tooltip: 'Share',
                icon: const Icon(Icons.share_outlined, size: 20),
                onPressed: () => _shareRecording(rec),
              ),
              PopupMenuButton<String>(
                onSelected: (action) {
                  switch (action) {
                    case 'play':
                      _playRecording(rec);
                      break;
                    case 'note':
                      _editNote(rec);
                      break;
                    case 'share':
                      _shareRecording(rec);
                      break;
                    case 'rename':
                      _renameRecording(rec);
                      break;
                    case 'delete':
                      _deleteRecording(rec);
                      break;
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'play',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.play_arrow),
                      title: Text('Play'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'note',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.sticky_note_2_outlined),
                      title: Text(rec.hasNote ? 'Edit Note' : 'Add Note'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'rename',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.drive_file_rename_outline),
                      title: Text('Rename'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'share',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.share),
                      title: Text('Share'),
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_outline, color: Colors.red),
                      title: Text(
                        'Delete',
                        style: TextStyle(color: Colors.red),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInlineAudioBar() {
    final maxMs = _audioDuration.inMilliseconds
        .toDouble()
        .clamp(1.0, double.infinity);
    final posMs = _audioPosition.inMilliseconds.toDouble().clamp(0.0, maxMs);

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      decoration: BoxDecoration(
        color: Colors.grey.shade900,
        border: Border(
          top: BorderSide(color: Colors.deepPurple.shade400, width: 1),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                IconButton(
                  icon: Icon(
                    _isAudioPlaying
                        ? Icons.pause_circle_filled
                        : Icons.play_circle_fill,
                    size: 36,
                    color: Colors.tealAccent,
                  ),
                  onPressed: () {
                    if (_isAudioPlaying) {
                      _audioPlayer.pause();
                    } else {
                      _audioPlayer.resume();
                    }
                  },
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _playingTitle ?? 'Playing voice call',
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () async {
                    await _audioPlayer.stop();
                    setState(() {
                      _playingRecordingId = null;
                      _playingTitle = null;
                      _isAudioPlaying = false;
                    });
                  },
                ),
              ],
            ),
            Row(
              children: [
                Text(
                  formatRecordingDuration(_audioPosition),
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade400),
                ),
                Expanded(
                  child: Slider(
                    value: posMs,
                    min: 0,
                    max: maxMs,
                    activeColor: Colors.tealAccent,
                    onChanged: (v) {
                      _audioPlayer.seek(Duration(milliseconds: v.toInt()));
                    },
                  ),
                ),
                Text(
                  formatRecordingDuration(_audioDuration),
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade400),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.voicemail_rounded,
              size: 64,
              color: Colors.grey.shade700,
            ),
            const SizedBox(height: 16),
            Text(
              'No call recordings found',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: Colors.grey.shade400,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Video calls save to Movies/CallRecordings and voice calls save to Music/CallRecordings.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-screen MP4 player for recorded WhatsApp video calls.
class CallVideoPlayerScreen extends StatefulWidget {
  final String videoPath;
  final String title;

  const CallVideoPlayerScreen({
    super.key,
    required this.videoPath,
    required this.title,
  });

  @override
  State<CallVideoPlayerScreen> createState() => _CallVideoPlayerScreenState();
}

class _CallVideoPlayerScreenState extends State<CallVideoPlayerScreen> {
  late final VideoPlayerController _videoController;
  bool _initialized = false;
  String? _initError;

  @override
  void initState() {
    super.initState();
    _videoController = VideoPlayerController.file(File(widget.videoPath))
      ..initialize()
          .then((_) {
            if (!mounted) return;
            setState(() => _initialized = true);
            _videoController.play();
          })
          .catchError((Object e) {
            if (!mounted) return;
            setState(() => _initError = e.toString());
          });
    _videoController.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _videoController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pos = _videoController.value.position;
    final dur = _videoController.value.duration;
    final maxMs = dur.inMilliseconds.toDouble().clamp(1.0, double.infinity);
    final posMs = pos.inMilliseconds.toDouble().clamp(0.0, maxMs);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black87,
        title: Text(widget.title, style: const TextStyle(fontSize: 14)),
        actions: [
          IconButton(
            icon: const Icon(Icons.share),
            onPressed: () {
              SharePlus.instance.share(
                ShareParams(files: [XFile(widget.videoPath)]),
              );
            },
          ),
        ],
      ),
      body: _initError != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'Failed to load video: $_initError',
                  style: const TextStyle(color: Colors.redAccent),
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : !_initialized
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Expanded(
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: _videoController.value.aspectRatio,
                      child: VideoPlayer(_videoController),
                    ),
                  ),
                ),
                Container(
                  color: Colors.grey.shade900,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
                  child: SafeArea(
                    top: false,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Text(
                              formatRecordingDuration(pos),
                              style: const TextStyle(fontSize: 12),
                            ),
                            Expanded(
                              child: Slider(
                                value: posMs,
                                min: 0,
                                max: maxMs,
                                onChanged: (v) {
                                  _videoController.seekTo(
                                    Duration(milliseconds: v.toInt()),
                                  );
                                },
                              ),
                            ),
                            Text(
                              formatRecordingDuration(dur),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ],
                        ),
                        IconButton(
                          iconSize: 48,
                          icon: Icon(
                            _videoController.value.isPlaying
                                ? Icons.pause_circle_filled
                                : Icons.play_circle_fill,
                          ),
                          onPressed: () {
                            if (_videoController.value.isPlaying) {
                              _videoController.pause();
                            } else {
                              _videoController.play();
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

String formatRecordingDuration(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final hours = d.inHours;
  final minutes = two(d.inMinutes.remainder(60));
  final seconds = two(d.inSeconds.remainder(60));
  if (hours > 0) {
    return '${two(hours)}:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

String formatRecordingBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String formatRecordingDate(DateTime dt) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final recDay = DateTime(dt.year, dt.month, dt.day);
  final diffDays = today.difference(recDay).inDays;

  if (diffDays == 0) {
    return 'Today ${DateFormat('HH:mm').format(dt)}';
  } else if (diffDays == 1) {
    return 'Yesterday ${DateFormat('HH:mm').format(dt)}';
  }
  return DateFormat('yyyy-MM-dd HH:mm').format(dt);
}

/// Shared Storage Usage Meter card showing Voice vs. Video call recording
/// storage usage and 15-day auto-delete controls.
class CallStorageMeterCard extends StatelessWidget {
  final CallRecorderController controller;
  final bool compact;

  const CallStorageMeterCard({
    super.key,
    required this.controller,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final totalBytes = controller.totalStorageBytes;
    final voiceBytes = controller.voiceStorageBytes;
    final videoBytes = controller.videoStorageBytes;
    final expiredCount = controller.expiredRecordingCount;
    const refBytes = CallRecordingRepository.storageMeterReferenceBytes;
    final progress = controller.storageMeterProgress;

    final voiceShare = totalBytes > 0 ? voiceBytes / totalBytes : 0.0;
    final videoShare = totalBytes > 0 ? videoBytes / totalBytes : 0.0;
    final pctLabel = (progress * 100).clamp(0, 100).toStringAsFixed(0);

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 14,
        vertical: compact ? 10 : 12,
      ),
      decoration: BoxDecoration(
        color: Colors.grey.shade900.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.grey.shade800),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.sd_storage_rounded,
                size: 18,
                color: Colors.tealAccent,
              ),
              const SizedBox(width: 8),
              const Text(
                'Storage Usage',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const Spacer(),
              Text(
                '${formatRecordingBytes(totalBytes)} / ${formatRecordingBytes(refBytes)} ($pctLabel%)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: totalBytes >= refBytes * 0.85
                      ? Colors.orangeAccent
                      : Colors.grey.shade300,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, constraints) {
              final maxWidth = constraints.maxWidth;
              final filledWidth = maxWidth * progress;
              final voiceW = (filledWidth * voiceShare).clamp(0.0, filledWidth);
              final videoW = (filledWidth * videoShare).clamp(
                0.0,
                filledWidth - voiceW,
              );

              return ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  height: 8,
                  width: maxWidth,
                  color: Colors.grey.shade800,
                  child: Row(
                    children: [
                      if (voiceW > 0)
                        Container(width: voiceW, color: Colors.tealAccent),
                      if (videoW > 0)
                        Container(
                          width: videoW,
                          color: Colors.lightBlueAccent,
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _LegendItem(
                color: Colors.tealAccent,
                text:
                    'Voice: ${formatRecordingBytes(voiceBytes)} (${controller.voiceRecordingCount})',
              ),
              _LegendItem(
                color: Colors.lightBlueAccent,
                text:
                    'Video: ${formatRecordingBytes(videoBytes)} (${controller.videoRecordingCount})',
              ),
              if (compact)
                Text(
                  '• 15d auto-delete: ${controller.autoDeleteEnabled ? 'ON' : 'OFF'}',
                  style: TextStyle(
                    fontSize: 11,
                    color: controller.autoDeleteEnabled
                        ? Colors.greenAccent.shade200
                        : Colors.grey.shade400,
                  ),
                ),
            ],
          ),
          if (!compact) ...[
            const SizedBox(height: 6),
            Divider(color: Colors.grey.shade800, height: 14),
            Row(
              children: [
                Icon(
                  Icons.auto_delete_outlined,
                  size: 18,
                  color: controller.autoDeleteEnabled
                      ? Colors.tealAccent
                      : Colors.grey,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Auto-delete older than ${CallRecordingRepository.retentionDays} days',
                    style: TextStyle(fontSize: 12.5, color: Colors.grey.shade200),
                  ),
                ),
                if (expiredCount > 0)
                  TextButton(
                    onPressed: () => controller.purgeExpiredNow(force: true),
                    child: Text('Clean $expiredCount'),
                  ),
                Switch(
                  value: controller.autoDeleteEnabled,
                  activeThumbColor: Colors.tealAccent,
                  onChanged: (val) => controller.setAutoDeleteEnabled(val),
                ),
              ],
            ),
          ] else if (expiredCount > 0) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => controller.purgeExpiredNow(force: true),
                icon: const Icon(Icons.auto_delete_outlined, size: 15),
                label: Text(
                  'Clean $expiredCount older than ${CallRecordingRepository.retentionDays}d',
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _LegendItem extends StatelessWidget {
  final Color color;
  final String text;

  const _LegendItem({required this.color, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          text,
          style: TextStyle(fontSize: 11.5, color: Colors.grey.shade300),
        ),
      ],
    );
  }
}

/// Dialog allowing users to rename a call recording (and optionally edit its note)
/// from either `CallRecordingsListScreen` or `CallRecorderScreen`.
Future<CallRecording?> showRenameCallRecordingDialog(
  BuildContext context,
  CallRecorderController controller,
  CallRecording rec,
) async {
  final extSuffix = '.${rec.mode == CallRecordingMode.video ? 'mp4' : 'm4a'}';
  final stem = rec.displayName.toLowerCase().endsWith(extSuffix)
      ? rec.displayName.substring(0, rec.displayName.length - extSuffix.length)
      : rec.displayName;

  final result = await showDialog<Map<String, String>>(
    context: context,
    builder: (ctx) => _RenameCallRecordingDialog(
      initialStem: stem,
      initialNote: rec.note ?? '',
      extSuffix: extSuffix,
    ),
  );

  if (result == null) return null;

  final submittedName = result['name'] ?? '';
  final submittedNote = result['note'] ?? '';
  final oldNote = (rec.note ?? '').trim();

  CallRecording? updated;
  try {
    if (submittedName.isNotEmpty && submittedName != stem) {
      updated = await controller.renameRecording(rec.id, submittedName);
    }
    if (submittedNote != oldNote) {
      updated = await controller.updateRecordingNote(rec.id, submittedNote);
    }
    if (context.mounted && (submittedName != stem || submittedNote != oldNote)) {
      showTimedCallSnackBar(
        context,
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(
            updated != null
                ? 'Saved "${updated.displayName}"'
                : 'Recording updated',
          ),
        ),
        duration: const Duration(seconds: 2),
      );
    }
    return updated;
  } catch (e) {
    if (context.mounted) {
      showTimedCallSnackBar(
        context,
        SnackBar(
          duration: const Duration(seconds: 3),
          content: Text('Rename failed: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
    return null;
  }
}

/// Dialog for adding, editing, or clearing a note on a call recording.
Future<CallRecording?> showEditCallNoteDialog(
  BuildContext context,
  CallRecorderController controller,
  CallRecording rec,
) async {
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => _EditCallNoteDialog(rec: rec),
  );

  if (result == null) return null;

  try {
    final updated = await controller.updateRecordingNote(rec.id, result);
    if (context.mounted) {
      showTimedCallSnackBar(
        context,
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(result.isEmpty ? 'Note cleared' : 'Note saved'),
        ),
        duration: const Duration(seconds: 2),
      );
    }
    return updated;
  } catch (e) {
    if (context.mounted) {
      showTimedCallSnackBar(
        context,
        SnackBar(
          duration: const Duration(seconds: 3),
          content: Text('Failed to save note: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
    return null;
  }
}

/// Shows a [SnackBar] and enforces auto-dismissal after [duration] even when
/// Android accessibility services enable `MediaQuery.accessibleNavigation`
/// (which otherwise keeps action SnackBars open indefinitely).
void showTimedCallSnackBar(
  BuildContext context,
  SnackBar snackBar, {
  Duration duration = const Duration(seconds: 3),
}) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  messenger.clearSnackBars();
  final controller = messenger.showSnackBar(snackBar);
  Future.delayed(duration, () {
    try {
      controller.close();
    } catch (_) {}
  });
}

class _RenameCallRecordingDialog extends StatefulWidget {
  final String initialStem;
  final String initialNote;
  final String extSuffix;

  const _RenameCallRecordingDialog({
    required this.initialStem,
    required this.initialNote,
    required this.extSuffix,
  });

  @override
  State<_RenameCallRecordingDialog> createState() =>
      _RenameCallRecordingDialogState();
}

class _RenameCallRecordingDialogState
    extends State<_RenameCallRecordingDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _noteController;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.initialStem);
    _noteController = TextEditingController(text: widget.initialNote);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.pop(context, {
      'name': _nameController.text.trim(),
      'note': _noteController.text.trim(),
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename Recording'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameController,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'File name',
                suffixText: widget.extSuffix,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _noteController,
              maxLines: 3,
              minLines: 1,
              decoration: const InputDecoration(
                labelText: 'Note (optional)',
                hintText: 'Caller name, summary, or reminder...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _EditCallNoteDialog extends StatefulWidget {
  final CallRecording rec;

  const _EditCallNoteDialog({required this.rec});

  @override
  State<_EditCallNoteDialog> createState() => _EditCallNoteDialogState();
}

class _EditCallNoteDialogState extends State<_EditCallNoteDialog> {
  late final TextEditingController _noteController;

  @override
  void initState() {
    super.initState();
    _noteController = TextEditingController(text: widget.rec.note ?? '');
  }

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(
        children: [
          const Icon(
            Icons.sticky_note_2_outlined,
            color: Colors.amberAccent,
            size: 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.rec.hasNote ? 'Edit Recording Note' : 'Add Recording Note',
              style: const TextStyle(fontSize: 17),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.rec.displayName,
              style: TextStyle(fontSize: 12, color: Colors.grey.shade400),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _noteController,
              autofocus: true,
              maxLines: 4,
              minLines: 2,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Note',
                hintText: 'Add contact name, call details, or action items...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.rec.hasNote)
          TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text(
              'Clear',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _noteController.text.trim()),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

