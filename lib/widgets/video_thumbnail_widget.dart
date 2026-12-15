import 'dart:collection';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';

class VideoThumbnailWidget extends StatefulWidget {
  final String videoPath;
  final BoxFit fit;

  const VideoThumbnailWidget({
    super.key,
    required this.videoPath,
    this.fit = BoxFit.cover,
  });

  static void clearCache() => _VideoThumbnailWidgetState.clearCache();

  @override
  State<VideoThumbnailWidget> createState() => _VideoThumbnailWidgetState();
}

class _VideoThumbnailWidgetState extends State<VideoThumbnailWidget> {
  static const int _maxCacheEntries = 25;
  static final LinkedHashMap<String, Uint8List> _thumbnailCache =
      LinkedHashMap<String, Uint8List>();

  static void clearCache() => _thumbnailCache.clear();

  static Uint8List? _getCached(String path) {
    final existing = _thumbnailCache.remove(path);
    if (existing != null) {
      _thumbnailCache[path] = existing;
    }
    return existing;
  }

  static void _putCached(String path, Uint8List bytes) {
    _thumbnailCache.remove(path);
    while (_thumbnailCache.length >= _maxCacheEntries) {
      _thumbnailCache.remove(_thumbnailCache.keys.first);
    }
    _thumbnailCache[path] = bytes;
  }

  Uint8List? _thumbnailBytes;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    final cached = _getCached(widget.videoPath);
    if (cached != null) {
      _thumbnailBytes = cached;
      _isLoading = false;
    } else {
      _generateThumbnail();
    }
  }

  @override
  void didUpdateWidget(covariant VideoThumbnailWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoPath != widget.videoPath) {
      final cached = _getCached(widget.videoPath);
      if (cached != null) {
        setState(() {
          _thumbnailBytes = cached;
          _isLoading = false;
        });
      } else {
        setState(() {
          _thumbnailBytes = null;
          _isLoading = true;
        });
        _generateThumbnail();
      }
    }
  }

  Future<void> _generateThumbnail() async {
    try {
      final uint8list = await VideoThumbnail.thumbnailData(
        video: widget.videoPath,
        imageFormat: ImageFormat.JPEG,
        maxWidth: 400, // Reasonable max width for chat thumb
        quality: 50,
      );
      if (uint8list.isNotEmpty) {
        _putCached(widget.videoPath, uint8list);
      }
      if (mounted) {
        setState(() {
          _thumbnailBytes = uint8list.isNotEmpty ? uint8list : null;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Container(
        color: Colors.blue.withValues(alpha: 0.2),
        child: const Center(
          child: CircularProgressIndicator(color: Colors.blue),
        ),
      );
    }

    if (_thumbnailBytes != null) {
      return Image.memory(
        _thumbnailBytes!,
        fit: widget.fit,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 400,
      );
    }

    // Fallback if extraction failed
    return Container(
      color: Colors.blue.withValues(alpha: 0.15),
      child: const Center(
        child: Icon(Icons.videocam, color: Colors.blue, size: 32),
      ),
    );
  }
}
