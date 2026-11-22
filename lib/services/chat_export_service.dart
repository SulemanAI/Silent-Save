import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../models/message_model.dart';
import '../utils/text_sanitizer.dart';
import 'database_helper.dart';

/// Exports any conversation history to UTF-8 `.txt` or pure-Dart `.pdf` (A4 with
/// embedded image/video previews) and shares via `SharePlus`.
class ChatExportService {
  ChatExportService._();
  static final ChatExportService instance = ChatExportService._();

  static const Set<String> _imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'bmp',
    'gif',
  };
  static const Set<String> _videoExtensions = {
    'mp4',
    '3gp',
    'mkv',
    'mov',
    'webm',
  };

  /// Excludes soft-deleted messages, sorts chronologically, and collapses
  /// duplicates captured within the same ±2-second window while preserving
  /// rows that carry a media attachment path.
  List<MessageModel> deduplicateMessages(Iterable<MessageModel> messages) {
    final active = messages
        .where((m) => m.isDeleted != true)
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final result = <MessageModel>[];
    final keyToIndices = <String, List<int>>{};

    for (final m in active) {
      final rawSender =
          (m.senderName != null && m.senderName!.trim().isNotEmpty)
          ? m.senderName!
          : m.sender;
      final normSender = rawSender.trim().toLowerCase();
      final normText = sanitizeText(m.message).trim();
      final key = '$normSender||$normText';
      final tsMs = m.timestamp.millisecondsSinceEpoch;
      final mMedia = (m.mediaPath ?? '').trim();

      int? duplicateIdx;
      final indices = keyToIndices[key];
      if (indices != null) {
        for (final idx in indices) {
          final kept = result[idx];
          if ((kept.timestamp.millisecondsSinceEpoch - tsMs).abs() <= 2000) {
            final keptMedia = (kept.mediaPath ?? '').trim();
            if (mMedia == keptMedia || mMedia.isEmpty || keptMedia.isEmpty) {
              duplicateIdx = idx;
              break;
            }
          }
        }
      }

      if (duplicateIdx != null) {
        final kept = result[duplicateIdx];
        final keptMedia = (kept.mediaPath ?? '').trim();
        if (keptMedia.isEmpty && mMedia.isNotEmpty) {
          result[duplicateIdx] = m;
        }
        continue;
      }

      result.add(m);
      (keyToIndices[key] ??= <int>[]).add(result.length - 1);
    }

    return result;
  }

  bool _isGenericMediaPlaceholder(String text) {
    final cleaned = text
        .replaceAll(
          RegExp(
            r'[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE00}-\u{FE0F}\u{200D}]',
            unicode: true,
          ),
          '',
        )
        .trim()
        .toLowerCase();
    return const {
      'photo',
      'image',
      'picture',
      'video',
      'audio',
      'voice message',
      'document',
      'sticker',
      'gif',
      'media',
    }.contains(cleaned);
  }

  String _safeFileStem(String input) {
    final cleaned = input
        .replaceAll(RegExp(r'[^\w\s-]'), '_')
        .replaceAll(RegExp(r'\s+'), '_')
        .trim();
    if (cleaned.isEmpty) return 'Chat';
    return cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
  }

  String _friendlyAppName(String appPackage) {
    final lower = appPackage.toLowerCase();
    if (lower.contains('whatsapp')) return 'WhatsApp';
    if (lower.contains('instagram')) return 'Instagram';
    return appPackage.isEmpty ? 'Messaging App' : appPackage;
  }

  Future<Directory> _getExportDir({Directory? overrideDir}) async {
    if (overrideDir != null) {
      if (!overrideDir.existsSync()) overrideDir.createSync(recursive: true);
      return overrideDir;
    }
    final tempDir = await getTemporaryDirectory();
    final exportDir = Directory('${tempDir.path}/chat_exports');
    if (!exportDir.existsSync()) {
      exportDir.createSync(recursive: true);
    }
    return exportDir;
  }

  /// Generates a chronologically ordered UTF-8 `.txt` transcript of [messages].
  Future<File> generateTxtExport({
    required String sender,
    required String app,
    required List<MessageModel> messages,
    bool isGroupChat = false,
    Directory? outputDir,
  }) async {
    final sorted = deduplicateMessages(messages);

    final mediaFilesCount = sorted
        .where((m) => m.mediaPath != null && m.mediaPath!.isNotEmpty)
        .length;

    final buf = StringBuffer();
    buf.writeln('SilentSave Chat Export');
    buf.writeln('Chat: ${sanitizeText(sender)}');
    buf.writeln('App: ${_friendlyAppName(app)}');
    buf.writeln(
      'Exported: ${DateFormat('yyyy-MM-dd HH:mm:ss').format(DateTime.now())}',
    );
    buf.writeln('Messages: ${sorted.length} | Media items: $mediaFilesCount');
    buf.writeln('=' * 56);
    buf.writeln();

    final dtFormat = DateFormat('yyyy-MM-dd HH:mm:ss');
    for (final msg in sorted) {
      final tsStr = dtFormat.format(msg.timestamp);
      final who = sanitizeText(
        (msg.senderName != null && msg.senderName!.trim().isNotEmpty)
            ? msg.senderName!
            : msg.sender,
      );
      final body = sanitizeText(msg.message).replaceAll('\r\n', '\n').trim();
      final prefix = isGroupChat || who != sender ? '$who: ' : '';
      buf.writeln('[$tsStr] $prefix$body');

      if (msg.mediaPath != null && msg.mediaPath!.isNotEmpty) {
        final fileName = msg.mediaPath!.split(Platform.pathSeparator).last;
        final exists = File(msg.mediaPath!).existsSync();
        buf.writeln(
          '    [Media attached: $fileName${exists ? '' : ' (file missing)'}]',
        );
      }
    }

    final dir = await _getExportDir(overrideDir: outputDir);
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    final outFile = File(
      '${dir.path}/SilentSave_${_safeFileStem(sender)}_$stamp.txt',
    );
    await outFile.writeAsString(buf.toString(), encoding: utf8, flush: true);
    return outFile;
  }

  /// Generates an A4 PDF 1.4 document of [messages], optionally embedding photo
  /// and video previews inline (`embedImages = true`).
  Future<File> generatePdfExport({
    required String sender,
    required String app,
    required List<MessageModel> messages,
    bool isGroupChat = false,
    bool embedImages = true,
    Directory? outputDir,
  }) async {
    final sorted = deduplicateMessages(messages);

    final writer = _SimplePdfWriter();
    writer.writeHeaderBlock(
      title: 'SilentSave Chat Export',
      subtitle:
          'Chat: ${_toPdfAscii(sanitizeText(sender))} | ${_friendlyAppName(app)}',
      meta:
          'Exported ${DateFormat('yyyy-MM-dd HH:mm').format(DateTime.now())} - ${sorted.length} messages',
    );

    final dtFormat = DateFormat('yyyy-MM-dd HH:mm');
    for (final msg in sorted) {
      final tsStr = dtFormat.format(msg.timestamp);
      final who = sanitizeText(
        (msg.senderName != null && msg.senderName!.trim().isNotEmpty)
            ? msg.senderName!
            : msg.sender,
      );
      final rawText = sanitizeText(msg.message).trim();
      final senderTag = (isGroupChat || who != sender) ? ' $who' : '';
      writer.writeLine(
        '[$tsStr]$senderTag',
        fontSize: 9.0,
        bold: true,
        spaceBefore: 6,
      );

      final hasMediaPath = msg.mediaPath != null && msg.mediaPath!.isNotEmpty;
      if (rawText.isNotEmpty &&
          !(hasMediaPath && _isGenericMediaPlaceholder(rawText))) {
        for (final paragraph in rawText.split('\n')) {
          writer.writeWrappedText(paragraph, fontSize: 10.5);
        }
      }

      if (hasMediaPath) {
        final mediaFile = File(msg.mediaPath!);
        final fileName = mediaFile.path.split(Platform.pathSeparator).last;
        final ext = fileName.contains('.')
            ? fileName.split('.').last.toLowerCase()
            : '';

        if (embedImages &&
            mediaFile.existsSync() &&
            _imageExtensions.contains(ext)) {
          final embedded = await writer.tryWriteImageFile(mediaFile);
          if (!embedded) {
            writer.writeLine(
              '[Media: $fileName]',
              fontSize: 9.0,
              bold: true,
              spaceBefore: 2,
            );
          }
        } else if (embedImages &&
            mediaFile.existsSync() &&
            _videoExtensions.contains(ext)) {
          bool embeddedThumb = false;
          try {
            final thumbBytes = await VideoThumbnail.thumbnailData(
              video: mediaFile.path,
              imageFormat: ImageFormat.JPEG,
              maxWidth: 360,
              quality: 75,
            );
            if (thumbBytes.isNotEmpty) {
              embeddedThumb = writer.tryWriteJpegBytes(thumbBytes);
            }
          } catch (_) {}
          writer.writeLine(
            '[Video: $fileName]',
            fontSize: 9.0,
            bold: true,
            spaceBefore: embeddedThumb ? 0 : 2,
          );
        } else {
          writer.writeLine(
            '[Media: $fileName${mediaFile.existsSync() ? '' : ' (missing)'}]',
            fontSize: 9.0,
            bold: true,
            spaceBefore: 2,
          );
        }
      }
    }

    final pdfBytes = writer.finalize();
    final dir = await _getExportDir(overrideDir: outputDir);
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    final outFile = File(
      '${dir.path}/SilentSave_${_safeFileStem(sender)}_$stamp.pdf',
    );
    await outFile.writeAsBytes(pdfBytes, flush: true);
    return outFile;
  }

  /// Exports a conversation from SQLite and invokes the OS share sheet cleanly:
  /// - For PDF: shares only the generated PDF (photos & video previews are
  ///   embedded inside when [includeMedia] is enabled).
  /// - For TXT: shares the `.txt` transcript first, then (if [includeMedia] is
  ///   enabled and the TXT share was not dismissed) opens a media-only share
  ///   sheet for existing media attachments.
  Future<int> exportAndShareChat({
    required BuildContext context,
    required String sender,
    required String app,
    required bool asPdf,
    required bool includeMedia,
    bool isGroupChat = false,
    Set<String>? senderFilter,
  }) async {
    var messages = await DatabaseHelper.instance.getMessagesBySender(sender);
    if (app.isNotEmpty) {
      messages = messages
          .where((m) => m.app == app || m.app.isEmpty)
          .toList(growable: false);
    }
    if (senderFilter != null && senderFilter.isNotEmpty) {
      messages = messages
          .where((m) {
            final name = (m.senderName ?? m.sender).trim();
            return senderFilter.contains(name);
          })
          .toList(growable: false);
    }
    messages = deduplicateMessages(messages);

    if (messages.isEmpty) {
      throw StateError('No messages found to export for "$sender".');
    }

    final File docFile = asPdf
        ? await generatePdfExport(
            sender: sender,
            app: app,
            messages: messages,
            isGroupChat: isGroupChat,
            embedImages: includeMedia,
          )
        : await generateTxtExport(
            sender: sender,
            app: app,
            messages: messages,
            isGroupChat: isGroupChat,
          );

    if (asPdf) {
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(docFile.path, mimeType: 'application/pdf')],
          subject: 'Chat Export - ${sanitizeText(sender)}',
        ),
      );
      return 1;
    }

    final docResult = await SharePlus.instance.share(
      ShareParams(
        files: [XFile(docFile.path, mimeType: 'text/plain')],
        subject: 'Chat Export - ${sanitizeText(sender)}',
      ),
    );

    if (!includeMedia) {
      return 1;
    }

    final seenPaths = <String>{};
    final mediaXFiles = <XFile>[];
    for (final msg in messages) {
      final path = msg.mediaPath;
      if (path == null || path.isEmpty || !seenPaths.add(path)) continue;
      final file = File(path);
      if (file.existsSync() && file.lengthSync() > 0) {
        mediaXFiles.add(XFile(file.path));
      }
    }

    if (mediaXFiles.isNotEmpty &&
        docResult.status != ShareResultStatus.dismissed) {
      await Future.delayed(const Duration(milliseconds: 400));
      await SharePlus.instance.share(ShareParams(files: mediaXFiles));
    }
    return 1 + mediaXFiles.length;
  }
}

/// Sanitizes arbitrary Unicode into printable WinAnsi/ASCII characters so PDF
/// Type1 Helvetica text strings render cleanly without invalid encoding gaps.
String _toPdfAscii(String input) {
  final out = StringBuffer();
  for (final rune in input.runes) {
    if ((rune >= 0x1F000 && rune <= 0x1FAFF) ||
        (rune >= 0x2600 && rune <= 0x27BF) ||
        (rune >= 0xFE00 && rune <= 0xFE0F) ||
        rune == 0x200D) {
      continue;
    }
    if (rune == 0x09 || (rune >= 0x20 && rune <= 0x7E)) {
      out.writeCharCode(rune);
    } else if (rune == 0x2022) {
      out.write('-');
    } else if (rune == 0x2018 || rune == 0x2019) {
      out.write("'");
    } else if (rune == 0x201C || rune == 0x201D) {
      out.write('"');
    } else if (rune == 0x2013 || rune == 0x2014) {
      out.write('-');
    } else if (rune == 0xA0) {
      out.write(' ');
    } else if (rune > 0x7E) {
      out.write('?');
    }
  }
  return out.toString();
}

String _escapePdfText(String input) {
  return _toPdfAscii(input)
      .replaceAll(r'\', r'\\')
      .replaceAll('(', r'\(')
      .replaceAll(')', r'\)');
}

class _PdfImageRef {
  final String name;
  final Uint8List dataBytes;
  final int width;
  final int height;
  final String colorSpace;
  final String filter;

  _PdfImageRef({
    required this.name,
    required this.dataBytes,
    required this.width,
    required this.height,
    required this.colorSpace,
    this.filter = '/DCTDecode',
  });
}

class _SimplePdfWriter {
  static const double pageWidth = 595.0;
  static const double pageHeight = 842.0;
  static const double margin = 40.0;
  static const double contentWidth = pageWidth - margin * 2;

  final List<StringBuffer> _pages = [];
  final List<List<_PdfImageRef>> _pageImages = [];
  double _cursorY = pageHeight - margin;
  int _imgCounter = 0;

  _SimplePdfWriter() {
    _startNewPage();
  }

  void _startNewPage() {
    _pages.add(StringBuffer());
    _pageImages.add([]);
    _cursorY = pageHeight - margin;
  }

  StringBuffer get _cur => _pages.last;

  void _ensureSpace(double neededHeight) {
    if (_cursorY - neededHeight < margin) {
      _startNewPage();
    }
  }

  void writeHeaderBlock({
    required String title,
    required String subtitle,
    required String meta,
  }) {
    writeLine(title, fontSize: 16, bold: true);
    writeLine(subtitle, fontSize: 11, bold: true, spaceBefore: 3);
    writeLine(meta, fontSize: 9, spaceBefore: 2);
    _ensureSpace(14);
    _cursorY -= 8;
    _cur.writeln(
      '0.6 w 0.4 0.4 0.4 RG $margin ${_cursorY.toStringAsFixed(1)} m '
      '${pageWidth - margin} ${_cursorY.toStringAsFixed(1)} l S 0 0 0 RG',
    );
    _cursorY -= 10;
  }

  void writeLine(
    String text, {
    double fontSize = 10.5,
    bool bold = false,
    double spaceBefore = 0,
  }) {
    final lineHeight = fontSize * 1.38;
    _ensureSpace(lineHeight + spaceBefore);
    _cursorY -= spaceBefore + fontSize;
    final fontRef = bold ? '/F2' : '/F1';
    final safe = _escapePdfText(text);
    _cur.writeln(
      'BT $fontRef ${fontSize.toStringAsFixed(1)} Tf '
      '${margin.toStringAsFixed(1)} ${_cursorY.toStringAsFixed(1)} Td ($safe) Tj ET',
    );
    _cursorY -= (lineHeight - fontSize);
  }

  void writeWrappedText(String text, {double fontSize = 10.5}) {
    final clean = _toPdfAscii(text).trim();
    if (clean.isEmpty) {
      _cursorY -= fontSize * 0.6;
      return;
    }
    final maxChars = (contentWidth / (fontSize * 0.52)).floor().clamp(20, 120);
    final words = clean.split(RegExp(r'\s+'));
    final line = StringBuffer();
    for (final w in words) {
      if (w.length > maxChars) {
        if (line.isNotEmpty) {
          writeLine(line.toString(), fontSize: fontSize);
          line.clear();
        }
        for (int i = 0; i < w.length; i += maxChars) {
          final end = (i + maxChars < w.length) ? i + maxChars : w.length;
          writeLine(w.substring(i, end), fontSize: fontSize);
        }
        continue;
      }
      if (line.isEmpty) {
        line.write(w);
      } else if (line.length + 1 + w.length <= maxChars) {
        line.write(' $w');
      } else {
        writeLine(line.toString(), fontSize: fontSize);
        line.clear();
        line.write(w);
      }
    }
    if (line.isNotEmpty) {
      writeLine(line.toString(), fontSize: fontSize);
    }
  }

  void _addImageToPage(
    Uint8List dataBytes,
    int width,
    int height,
    String colorSpace, {
    String filter = '/DCTDecode',
  }) {
    const maxW = 240.0;
    const maxH = 180.0;
    final scaleW = maxW / width;
    final scaleH = maxH / height;
    final scale = [scaleW, scaleH, 1.0].reduce((a, b) => a < b ? a : b);
    final drawW = (width * scale).clamp(24.0, maxW);
    final drawH = (height * scale).clamp(24.0, maxH);

    _ensureSpace(drawH + 10);
    _cursorY -= 4;
    final imgY = _cursorY - drawH;
    final imgName = '/Im${++_imgCounter}';

    _pageImages.last.add(
      _PdfImageRef(
        name: imgName,
        dataBytes: dataBytes,
        width: width,
        height: height,
        colorSpace: colorSpace,
        filter: filter,
      ),
    );

    _cur.writeln(
      'q ${drawW.toStringAsFixed(1)} 0 0 ${drawH.toStringAsFixed(1)} '
      '${margin.toStringAsFixed(1)} ${imgY.toStringAsFixed(1)} cm $imgName Do Q',
    );
    _cursorY = imgY - 6;
  }

  /// Embeds raw JPEG bytes cleanly into the PDF stream without decoding pixels.
  bool tryWriteJpegBytes(Uint8List bytes) {
    try {
      final info = _parseJpegHeader(bytes);
      if (info == null) return false;
      _addImageToPage(
        bytes,
        info.width,
        info.height,
        info.colorSpace,
        filter: '/DCTDecode',
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Embeds a raw JPEG file cleanly into the PDF stream without decoding pixels.
  /// Returns `false` if the file is not a valid JPEG.
  bool tryWriteJpegImage(File file) {
    try {
      return tryWriteJpegBytes(file.readAsBytesSync());
    } catch (_) {
      return false;
    }
  }

  /// Embeds any image file supported by Flutter's image codec (JPEG directly via
  /// `/DCTDecode`, or PNG/WebP/BMP/GIF transcoded to `/FlateDecode` RGB).
  Future<bool> tryWriteImageFile(File file) async {
    try {
      final bytes = await file.readAsBytes();
      if (tryWriteJpegBytes(bytes)) {
        return true;
      }

      final codec = await ui.instantiateImageCodec(bytes, targetWidth: 480);
      try {
        final frame = await codec.getNextFrame();
        final image = frame.image;
        try {
          if (image.width <= 0 || image.height <= 0) return false;
          final byteData = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          if (byteData == null) return false;
          final rgba = byteData.buffer.asUint8List();
          final pixelCount = image.width * image.height;
          final rgb = Uint8List(pixelCount * 3);
          int src = 0;
          int dst = 0;
          while (src + 3 < rgba.length && dst + 2 < rgb.length) {
            final a = rgba[src + 3];
            if (a == 255) {
              rgb[dst++] = rgba[src];
              rgb[dst++] = rgba[src + 1];
              rgb[dst++] = rgba[src + 2];
            } else if (a == 0) {
              rgb[dst++] = 255;
              rgb[dst++] = 255;
              rgb[dst++] = 255;
            } else {
              final invA = 255 - a;
              rgb[dst++] = (rgba[src] * a + 255 * invA) ~/ 255;
              rgb[dst++] = (rgba[src + 1] * a + 255 * invA) ~/ 255;
              rgb[dst++] = (rgba[src + 2] * a + 255 * invA) ~/ 255;
            }
            src += 4;
          }
          final compressed = Uint8List.fromList(zlib.encode(rgb));
          _addImageToPage(
            compressed,
            image.width,
            image.height,
            '/DeviceRGB',
            filter: '/FlateDecode',
          );
          return true;
        } finally {
          image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return false;
    }
  }

  ({int width, int height, String colorSpace})? _parseJpegHeader(
    Uint8List bytes,
  ) {
    if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      return null;
    }
    int i = 2;
    while (i + 3 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      while (i < bytes.length && bytes[i] == 0xFF) {
        i++;
      }
      if (i >= bytes.length) break;
      final marker = bytes[i++];
      if (marker == 0xD8 || marker == 0xD9 || marker == 0x00) continue;
      if (marker >= 0xD0 && marker <= 0xD7) continue;
      if (i + 1 >= bytes.length) break;

      final segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2 || i + segLen > bytes.length) break;

      // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15 contain frame info
      final isSof =
          (marker >= 0xC0 && marker <= 0xC3) ||
          (marker >= 0xC5 && marker <= 0xC7) ||
          (marker >= 0xC9 && marker <= 0xCB) ||
          (marker >= 0xCD && marker <= 0xCF);
      if (isSof) {
        if (segLen >= 8) {
          final height = (bytes[i + 3] << 8) | bytes[i + 4];
          final width = (bytes[i + 5] << 8) | bytes[i + 6];
          final components = bytes[i + 7];
          if (width > 0 && height > 0) {
            final cs = components == 1
                ? '/DeviceGray'
                : (components == 4 ? '/DeviceCMYK' : '/DeviceRGB');
            return (width: width, height: height, colorSpace: cs);
          }
        }
        return null;
      }
      i += segLen;
    }
    return null;
  }

  Uint8List finalize() {
    final out = BytesBuilder();
    final offsets = <int>[0]; // index 0 is unused object 0

    void writeStr(String s) => out.add(latin1.encode(s));

    int allocObj() {
      offsets.add(0);
      return offsets.length - 1;
    }

    final catalogId = allocObj(); // 1
    final pagesId = allocObj(); // 2
    final fontRegularId = allocObj(); // 3
    final fontBoldId = allocObj(); // 4

    final pageIds = <int>[];
    final contentIds = <int>[];
    final imageObjIdsByPage = <List<int>>[];

    for (int p = 0; p < _pages.length; p++) {
      pageIds.add(allocObj());
      contentIds.add(allocObj());
      final imgs = <int>[];
      for (int k = 0; k < _pageImages[p].length; k++) {
        imgs.add(allocObj());
      }
      imageObjIdsByPage.add(imgs);
    }

    writeStr('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n');

    void beginObj(int id) {
      offsets[id] = out.length;
      writeStr('$id 0 obj\n');
    }

    beginObj(catalogId);
    writeStr('<< /Type /Catalog /Pages $pagesId 0 R >>\nendobj\n');

    beginObj(pagesId);
    final kids = pageIds.map((id) => '$id 0 R').join(' ');
    writeStr('<< /Type /Pages /Kids [$kids] /Count ${pageIds.length} >>\nendobj\n');

    beginObj(fontRegularId);
    writeStr(
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>\nendobj\n',
    );

    beginObj(fontBoldId);
    writeStr(
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>\nendobj\n',
    );

    for (int p = 0; p < _pages.length; p++) {
      final xobjEntries = <String>[];
      for (int k = 0; k < _pageImages[p].length; k++) {
        final img = _pageImages[p][k];
        final imgId = imageObjIdsByPage[p][k];
        xobjEntries.add('${img.name} $imgId 0 R');

        beginObj(imgId);
        writeStr(
          '<< /Type /XObject /Subtype /Image /Width ${img.width} '
          '/Height ${img.height} /ColorSpace ${img.colorSpace} '
          '/BitsPerComponent 8 /Filter ${img.filter} /Length ${img.dataBytes.length} >>\nstream\n',
        );
        out.add(img.dataBytes);
        writeStr('\nendstream\nendobj\n');
      }

      final xobjDict = xobjEntries.isEmpty
          ? ''
          : ' /XObject << ${xobjEntries.join(' ')} >>';

      beginObj(pageIds[p]);
      writeStr(
        '<< /Type /Page /Parent $pagesId 0 R '
        '/MediaBox [0 0 ${pageWidth.toInt()} ${pageHeight.toInt()}] '
        '/Resources << /Font << /F1 $fontRegularId 0 R /F2 $fontBoldId 0 R >>$xobjDict >> '
        '/Contents ${contentIds[p]} 0 R >>\nendobj\n',
      );

      final contentBytes = latin1.encode(_pages[p].toString());
      beginObj(contentIds[p]);
      writeStr('<< /Length ${contentBytes.length} >>\nstream\n');
      out.add(contentBytes);
      writeStr('\nendstream\nendobj\n');
    }

    final xrefOffset = out.length;
    writeStr('xref\n0 ${offsets.length}\n');
    writeStr('0000000000 65535 f \n');
    for (int id = 1; id < offsets.length; id++) {
      writeStr('${offsets[id].toString().padLeft(10, '0')} 00000 n \n');
    }
    writeStr(
      'trailer\n<< /Size ${offsets.length} /Root $catalogId 0 R >>\n'
      'startxref\n$xrefOffset\n%%EOF\n',
    );

    return out.toBytes();
  }
}
