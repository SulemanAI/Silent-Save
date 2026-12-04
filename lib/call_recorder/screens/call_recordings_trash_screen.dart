import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import '../controller/call_recorder_controller.dart';
import '../models/call_recording.dart';
import 'call_recordings_list_screen.dart';

/// Isolated Call Recordings Trash screen, opened exclusively by long-pressing
/// the refresh icon button on [CallRecordingsListScreen].
///
/// Completely separate from [TrashScreen] (which manages Silent Capture files).
class CallRecordingsTrashScreen extends StatefulWidget {
  final CallRecorderController controller;

  const CallRecordingsTrashScreen({super.key, required this.controller});

  @override
  State<CallRecordingsTrashScreen> createState() =>
      _CallRecordingsTrashScreenState();
}

class _CallRecordingsTrashScreenState extends State<CallRecordingsTrashScreen> {
  final AudioPlayer _audioPlayer = AudioPlayer();
  final Set<int> _selectedIds = <int>{};

  bool _isLoading = true;
  List<CallRecording> _trashed = const [];
  CallRecordingMode? _modeFilter; // null = All

  int? _playingId;
  bool _isAudioPlaying = false;

  bool get _isSelectionMode => _selectedIds.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _audioPlayer.onPlayerStateChanged.listen((s) {
      if (mounted) {
        setState(() => _isAudioPlaying = s == PlayerState.playing);
      }
    });
    _audioPlayer.onPlayerComplete.listen((_) {
      if (mounted) {
        setState(() {
          _playingId = null;
          _isAudioPlaying = false;
        });
      }
    });
    _loadTrashed();
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    super.dispose();
  }

  Future<void> _loadTrashed() async {
    setState(() => _isLoading = true);
    try {
      final items = await widget.controller.getTrashedRecordings();
      if (!mounted) return;
      setState(() {
        _trashed = items;
        _selectedIds.removeWhere((id) => !items.any((r) => r.id == id));
        _isLoading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        _showSnack('Failed to load call trash: $e', isError: true);
      }
    }
  }

  List<CallRecording> get _filteredItems {
    if (_modeFilter == null) return _trashed;
    return _trashed.where((r) => r.mode == _modeFilter).toList(growable: false);
  }

  void _toggleSelection(int id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  Future<void> _stopPlaybackIfMatches(int id) async {
    if (_playingId == id) {
      await _audioPlayer.stop();
      if (mounted) {
        setState(() {
          _playingId = null;
          _isAudioPlaying = false;
        });
      }
    }
  }

  Future<void> _restoreOne(CallRecording rec) async {
    await _stopPlaybackIfMatches(rec.id);
    final ok = await widget.controller.restoreRecording(rec.id);
    if (ok) {
      _showSnack('Restored "${rec.displayName}"');
      await _loadTrashed();
    } else {
      _showSnack('Could not restore recording', isError: true);
    }
  }

  Future<void> _restoreSelected() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;

    int restored = 0;
    for (final id in ids) {
      await _stopPlaybackIfMatches(id);
      if (await widget.controller.restoreRecording(id)) {
        restored++;
      }
    }
    if (mounted) {
      setState(() => _selectedIds.clear());
      _showSnack('$restored recording(s) restored');
      await _loadTrashed();
    }
  }

  Future<void> _permanentlyDeleteOne(CallRecording rec) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Permanently?'),
        content: Text(
          'Permanently delete "${rec.displayName}" from your device and MediaStore? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete Forever'),
          ),
        ],
      ),
    );

    if (confirm != true) return;
    await _stopPlaybackIfMatches(rec.id);
    final ok = await widget.controller.permanentlyDeleteRecording(
      rec.id,
      filePath: rec.filePath,
    );
    if (ok) {
      _showSnack('Permanently deleted');
      await _loadTrashed();
    } else {
      _showSnack('Could not delete recording', isError: true);
    }
  }

  Future<void> _permanentlyDeleteSelected() async {
    final selectedRecs = _trashed
        .where((r) => _selectedIds.contains(r.id))
        .toList(growable: false);
    if (selectedRecs.isEmpty) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Selected Forever?'),
        content: Text(
          'Permanently delete ${selectedRecs.length} call recording(s)? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirm != true) return;
    for (final rec in selectedRecs) {
      await _stopPlaybackIfMatches(rec.id);
      await widget.controller.permanentlyDeleteRecording(
        rec.id,
        filePath: rec.filePath,
      );
    }
    if (mounted) {
      setState(() => _selectedIds.clear());
      _showSnack('Deleted ${selectedRecs.length} recording(s) permanently');
      await _loadTrashed();
    }
  }

  Future<void> _emptyTrash() async {
    if (_trashed.isEmpty) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Empty Call Recordings Trash?'),
        content: Text(
          'Permanently delete all ${_trashed.length} trashed recording(s)? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Empty Trash'),
          ),
        ],
      ),
    );

    if (confirm != true) return;
    await _audioPlayer.stop();
    if (mounted) {
      setState(() {
        _playingId = null;
        _isAudioPlaying = false;
        _selectedIds.clear();
      });
    }
    final count = await widget.controller.emptyTrash();
    if (mounted) {
      _showSnack('Emptied $count recording(s) from trash');
      await _loadTrashed();
    }
  }

  Future<void> _previewRecording(CallRecording rec) async {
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
        if (_playingId == rec.id) {
          if (_isAudioPlaying) {
            await _audioPlayer.pause();
          } else {
            await _audioPlayer.resume();
          }
          return;
        }
        await _audioPlayer.stop();
        setState(() => _playingId = rec.id);
        await _audioPlayer.play(DeviceFileSource(path));
      }
    } catch (e) {
      _showSnack('Unable to preview: $e', isError: true);
    }
  }

  String _formatTrashedAt(DateTime? dt) {
    if (dt == null) return '24h left';
    final remaining = dt.add(const Duration(hours: 24)).difference(DateTime.now());
    if (remaining <= Duration.zero) return 'Expiring soon';
    final hours = remaining.inHours;
    final mins = remaining.inMinutes.remainder(60);
    if (hours > 0) return '${hours}h ${mins}m left';
    if (mins > 0) return '${mins}m left';
    return '<1m left';
  }

  void _showSnack(String msg, {bool isError = false}) {
    if (!mounted) return;
    showTimedCallSnackBar(
      context,
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(msg),
      ),
      duration: const Duration(seconds: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = _filteredItems;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isSelectionMode
              ? '${_selectedIds.length} Selected'
              : 'Call Recordings Trash',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.grey.shade900,
        leading: _isSelectionMode
            ? IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() => _selectedIds.clear()),
              )
            : const BackButton(),
        actions: _isSelectionMode
            ? [
                IconButton(
                  tooltip: 'Restore selected',
                  icon: const Icon(Icons.restore),
                  onPressed: _restoreSelected,
                ),
                IconButton(
                  tooltip: 'Delete selected forever',
                  icon: const Icon(Icons.delete_forever, color: Colors.redAccent),
                  onPressed: _permanentlyDeleteSelected,
                ),
              ]
            : [
                if (_trashed.isNotEmpty)
                  TextButton(
                    onPressed: _emptyTrash,
                    child: const Text(
                      'Empty',
                      style: TextStyle(color: Colors.redAccent),
                    ),
                  ),
              ],
      ),
      body: Container(
        color: Colors.black,
        child: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  _buildFilterBar(),
                  Expanded(
                    child: items.isEmpty
                        ? _buildEmptyState()
                        : RefreshIndicator(
                            onRefresh: _loadTrashed,
                            child: ListView.builder(
                              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                              itemCount: items.length,
                              itemBuilder: (ctx, idx) =>
                                  _buildTrashCard(items[idx]),
                            ),
                          ),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _buildFilterBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: Row(
        children: [
          ChoiceChip(
            label: Text('All (${_trashed.length})'),
            selected: _modeFilter == null,
            onSelected: (_) => setState(() => _modeFilter = null),
          ),
          const SizedBox(width: 8),
          ChoiceChip(
            avatar: const Icon(Icons.videocam, size: 16),
            label: const Text('Video'),
            selected: _modeFilter == CallRecordingMode.video,
            onSelected: (_) =>
                setState(() => _modeFilter = CallRecordingMode.video),
          ),
          const SizedBox(width: 8),
          ChoiceChip(
            avatar: const Icon(Icons.mic, size: 16),
            label: const Text('Voice'),
            selected: _modeFilter == CallRecordingMode.voice,
            onSelected: (_) =>
                setState(() => _modeFilter = CallRecordingMode.voice),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.delete_outline,
              size: 64,
              color: Colors.grey.shade800,
            ),
            const SizedBox(height: 14),
            Text(
              'Call Recordings Trash is empty',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: Colors.grey.shade400,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Deleted call recordings stay here for 24 hours before being permanently removed.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrashCard(CallRecording rec) {
    final isVideo = rec.mode == CallRecordingMode.video;
    final isSelected = _selectedIds.contains(rec.id);
    final isPlayingThis = _playingId == rec.id && _isAudioPlaying;

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: isSelected ? Colors.grey.shade800 : Colors.grey.shade900,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isSelected
              ? Colors.white70
              : Colors.grey.shade800.withValues(alpha: 0.7),
          width: isSelected ? 1.5 : 1,
        ),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        leading: _isSelectionMode
            ? Icon(
                isSelected ? Icons.check_circle : Icons.circle_outlined,
                color: isSelected ? Colors.white : Colors.grey,
              )
            : GestureDetector(
                onTap: () => _previewRecording(rec),
                child: CircleAvatar(
                  backgroundColor: (isVideo ? Colors.blue : Colors.teal)
                      .withValues(alpha: 0.16),
                  child: Icon(
                    isVideo
                        ? Icons.play_arrow
                        : (isPlayingThis ? Icons.pause : Icons.mic),
                    color: isVideo ? Colors.lightBlueAccent : Colors.tealAccent,
                  ),
                ),
              ),
        title: Text(
          rec.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontWeight: FontWeight.w600,
            fontSize: 14,
            color: Colors.white,
          ),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 3),
            Text(
              '${formatRecordingDuration(rec.duration)} • ${formatRecordingBytes(rec.sizeBytes)} • ${_formatTrashedAt(rec.trashedAt)}',
              style: TextStyle(fontSize: 11.5, color: Colors.grey.shade400),
            ),
            if (rec.hasNote) ...[
              const SizedBox(height: 3),
              Text(
                'Note: ${rec.note}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: Colors.amber.shade200),
              ),
            ],
          ],
        ),
        trailing: _isSelectionMode
            ? null
            : PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, color: Colors.grey),
                onSelected: (value) {
                  switch (value) {
                    case 'preview':
                      _previewRecording(rec);
                      break;
                    case 'restore':
                      _restoreOne(rec);
                      break;
                    case 'delete':
                      _permanentlyDeleteOne(rec);
                      break;
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(
                    value: 'preview',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.play_arrow),
                      title: Text('Play'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'restore',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.restore, color: Colors.tealAccent),
                      title: Text('Restore'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_forever, color: Colors.red),
                      title: Text(
                        'Delete Permanently',
                        style: TextStyle(color: Colors.red),
                      ),
                    ),
                  ),
                ],
              ),
        onTap: () {
          if (_isSelectionMode) {
            _toggleSelection(rec.id);
          } else {
            _previewRecording(rec);
          }
        },
        onLongPress: () => _toggleSelection(rec.id),
      ),
    );
  }
}
