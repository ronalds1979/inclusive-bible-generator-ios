import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'image_validation.dart';
import 'temp_file_cleanup.dart';

typedef VideoMuxCallback = Future<String?> Function({
  required String imagePath,
  required String audioPath,
  required String outputPath,
});

typedef ShareFilesCallback = Future<void> Function(
  List<XFile> files,
  String text,
);

typedef SaveMediaCallback = Future<void> Function(String path);

class MediaExportService {
  static const MethodChannel _muxerChannel = MethodChannel(
    'com.ronalds1979.inclusivebible/media_muxer',
  );

  static const MethodChannel _defaultSharerChannel = MethodChannel(
    'com.ronalds1979.inclusivebible/media_sharer',
  );

  /// Fallback non-zero popover anchor for iPadOS `UIActivityViewController`
  /// when no explicit widget render box is supplied.
  static const ui.Rect defaultShareOrigin = ui.Rect.fromLTWH(0, 0, 1, 1);

  static const int maxValidImageBytes = 20 * 1024 * 1024;

  /// Minimum valid WAV file length (44-byte RIFF/WAVE header + audio data).
  static const int _minValidWavBytes = 44;
  static const int maxValidWavBytes = 50 * 1024 * 1024;

  /// Minimum valid MP4 file length to confirm muxing produced media data.
  static const int _minValidMp4Bytes = 1024;
  static const int maxValidMp4Bytes = 100 * 1024 * 1024;

  static Future<bool> _isRegularFileWithinBounds(
    String path, {
    required int minBytesExclusive,
    required int maxBytesInclusive,
  }) async {
    try {
      // 🛡️ Sentinel: Reject symlinks in lineage and non-files via followLinks: false and enforce upper byte caps
      if (await hasSymbolicLinkInLineage(path)) return false;
      final FileSystemEntityType type = await FileSystemEntity.type(
        path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file) return false;
      final int len = await File(path).length();
      return len > minBytesExclusive && len <= maxBytesInclusive;
    } catch (_) {
      return false;
    }
  }

  final VideoMuxCallback? _muxVideoOverride;
  final ShareFilesCallback? _shareFilesOverride;
  final SaveMediaCallback? _saveImageOverride;
  final SaveMediaCallback? _saveVideoOverride;
  final Future<Directory> Function()? _tempDirProvider;
  final bool? _isMobileOverride;
  final bool? _isIosOverride;
  final MethodChannel _sharerChannel;

  const MediaExportService({
    @visibleForTesting VideoMuxCallback? muxVideoOverride,
    @visibleForTesting ShareFilesCallback? shareFilesOverride,
    @visibleForTesting SaveMediaCallback? saveImageOverride,
    @visibleForTesting SaveMediaCallback? saveVideoOverride,
    @visibleForTesting Future<Directory> Function()? tempDirProvider,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting bool? isSupportedPlatformOverride,
    @visibleForTesting bool? isIosOverride,
    @visibleForTesting MethodChannel? sharerChannelOverride,
  }) : _muxVideoOverride = muxVideoOverride,
       _shareFilesOverride = shareFilesOverride,
       _saveImageOverride = saveImageOverride,
       _saveVideoOverride = saveVideoOverride,
       _tempDirProvider = tempDirProvider,
       _isMobileOverride = isSupportedPlatformOverride ?? isAndroidOverride,
       _isIosOverride = isIosOverride,
       _sharerChannel = sharerChannelOverride ?? _defaultSharerChannel;

  bool get _supportsNativeMuxing =>
      _isMobileOverride ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

  bool get _isIos => _isIosOverride ?? (!kIsWeb && Platform.isIOS);

  /// Composes the share payload text so the shared result ALWAYS includes both
  /// the complete [altText] and [caption], regardless of mode or overrides.
  static String composeShareText({
    required String altText,
    required String caption,
    String? shareMessageOverride,
  }) {
    final String cleanAlt = altText.trim();
    final String cleanCaption = caption.trim();
    final String cleanOverride = shareMessageOverride?.trim() ?? '';

    final String lowerAlt = cleanAlt.toLowerCase();
    final String labeledAlt = cleanAlt.isEmpty
        ? ''
        : (lowerAlt.startsWith('#') || lowerAlt.startsWith('alt-text')
              ? cleanAlt
              : 'Alt-Text: $cleanAlt');

    String combined = cleanOverride.isNotEmpty ? cleanOverride : cleanCaption;

    if (cleanAlt.isNotEmpty && !combined.contains(cleanAlt)) {
      combined = combined.isEmpty ? labeledAlt : '$combined\n\n$labeledAlt';
    }

    if (cleanCaption.isNotEmpty &&
        cleanOverride.isEmpty &&
        !combined.contains(cleanCaption)) {
      combined = combined.isEmpty
          ? cleanCaption
          : '$cleanCaption\n\n$combined';
    }

    return combined;
  }

  Future<String?> _muxImageAndAudio({
    required String imagePath,
    required String audioPath,
    required String outputPath,
    String? accessibilityDescription,
    String? title,
    String? languageCode,
    String? spokenCaption,
  }) async {
    if (_muxVideoOverride != null) {
      return _muxVideoOverride(
        imagePath: imagePath,
        audioPath: audioPath,
        outputPath: outputPath,
      );
    }
    if (!_supportsNativeMuxing) {
      return null;
    }
    try {
      final String? result = await _muxerChannel.invokeMethod<String>(
        'muxImageAndAudio',
        {
          'imagePath': imagePath,
          'audioPath': audioPath,
          'outputPath': outputPath,
          if (accessibilityDescription != null &&
              accessibilityDescription.trim().isNotEmpty)
            'accessibilityDescription': accessibilityDescription.trim(),
          if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
          if (languageCode != null && languageCode.trim().isNotEmpty)
            'languageCode': languageCode.trim(),
          if (spokenCaption != null && spokenCaption.trim().isNotEmpty)
            'spokenCaption': spokenCaption.trim(),
        },
      );
      return result;
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error muxing image + TTS audio into MP4: $e");
      }
      return null;
    }
  }

  Future<void> _embedPngMetadataOnIos({
    required String imagePath,
    required String altText,
    required String caption,
    String? title,
  }) async {
    if (!_isIos || altText.trim().isEmpty) return;
    try {
      await _sharerChannel.invokeMethod<bool>('embedPngAccessibilityMetadata', {
        'imagePath': imagePath,
        'altText': altText.trim(),
        if (caption.trim().isNotEmpty) 'caption': caption.trim(),
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
      });
    } catch (_) {
      // Best-effort metadata embedding; never fail export.
    }
  }

  /// Prepares the single media attachment to share alongside [altText] and
  /// [caption].
  ///
  /// Messaging apps on iOS and Android (WhatsApp, Instagram, Telegram, iMessage)
  /// handle a single H.264/AAC MP4 (`video/mp4`) cleanly so creators share the
  /// visual verse card, spoken narration, and text caption together. If muxing
  /// is unavailable or fails, it falls back to sharing the PNG image alone.
  @visibleForTesting
  Future<List<XFile>> buildShareFiles({
    required String imagePath,
    required Directory tempDir,
    String? audioPath,
    int? timestamp,
    String? accessibilityDescription,
    String? title,
    String? languageCode,
    String? spokenCaption,
  }) async {
    // 🛡️ Sentinel: Validate imagePath as a non-symlink regular file within bounds before muxing or sharing
    if (!await _isRegularFileWithinBounds(
      imagePath,
      minBytesExclusive: 0,
      maxBytesInclusive: maxValidImageBytes,
    )) {
      return const [];
    }

    if (audioPath != null) {
      if (await _isRegularFileWithinBounds(
        audioPath,
        minBytesExclusive: _minValidWavBytes,
        maxBytesInclusive: maxValidWavBytes,
      )) {
        final int ts = timestamp ?? DateTime.now().millisecondsSinceEpoch;
        final String videoPath = '${tempDir.path}/verse_video_$ts.mp4';
        final String? muxedPath = await _muxImageAndAudio(
          imagePath: imagePath,
          audioPath: audioPath,
          outputPath: videoPath,
          accessibilityDescription: accessibilityDescription,
          title: title,
          languageCode: languageCode,
          spokenCaption: spokenCaption,
        );
        if (muxedPath != null) {
          if (await _isRegularFileWithinBounds(
            muxedPath,
            minBytesExclusive: _minValidMp4Bytes,
            maxBytesInclusive: maxValidMp4Bytes,
          )) {
            try {
              if (_saveVideoOverride != null) {
                await _saveVideoOverride(muxedPath);
              } else {
                await Gal.putVideo(muxedPath, album: 'Inclusive Bible');
              }
            } catch (e) {
              if (kDebugMode) {
                debugPrint("Error saving video to Photos library: $e");
              }
            }
            return [XFile(muxedPath, mimeType: 'video/mp4')];
          }
        }
      }
    }

    return [XFile(imagePath, mimeType: 'image/png')];
  }

  Future<bool> captureSaveAndShareImage({
    required GlobalKey boundaryKey,
    required String altText,
    required String caption,
    String? shareMessageOverride,
    String? referenceTitle,
    String? languageCode,
    String? spokenCaption,
    bool copyAltTextToClipboard = false,
    String? audioPath,
    ui.Rect? sharePositionOrigin,
  }) async {
    try {
      final RenderObject? renderObject = boundaryKey.currentContext
          ?.findRenderObject();
      if (renderObject is! RenderRepaintBoundary) return false;

      final ui.Image image = await renderObject.toImage(pixelRatio: 3.0);
      final ByteData? byteData;
      try {
        byteData = await image.toByteData(
          format: ui.ImageByteFormat.png,
        );
      } finally {
        // ⚡ Bolt: Release native GPU/Impeller image buffer immediately after PNG encoding
        image.dispose();
      }
      if (byteData == null) return false;
      final Uint8List pngBytes = byteData.buffer.asUint8List();

      final Directory tempDir =
          await (_tempDirProvider ?? getTemporaryDirectory)();
      final int timestamp = DateTime.now().millisecondsSinceEpoch;
      final File imgFile = File(
        '${tempDir.path}/verse_$timestamp.png',
      );
      await imgFile.writeAsBytes(pngBytes);

      await _embedPngMetadataOnIos(
        imagePath: imgFile.path,
        altText: altText,
        caption: caption,
        title: referenceTitle,
      );

      if (_saveImageOverride != null) {
        await _saveImageOverride(imgFile.path);
      } else {
        final bool hasAccess = await Gal.hasPermission(toAlbum: true);
        if (!hasAccess) {
          await Gal.requestPermission(toAlbum: true);
        }
        await Gal.putImage(imgFile.path, album: 'Inclusive Bible');
      }

      final String shareText = composeShareText(
        altText: altText,
        caption: caption,
        shareMessageOverride: shareMessageOverride,
      );

      final String clipboardPayload =
          (copyAltTextToClipboard && altText.trim().isNotEmpty)
          ? altText.trim()
          : (_isIos ? shareText : '');
      if (clipboardPayload.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: clipboardPayload));
      }

      final List<XFile> filesToShare = await buildShareFiles(
        imagePath: imgFile.path,
        tempDir: tempDir,
        audioPath: audioPath,
        timestamp: timestamp,
        accessibilityDescription: altText,
        title: referenceTitle,
        languageCode: languageCode,
        spokenCaption: spokenCaption,
      );
      if (filesToShare.isEmpty) return false;

      final ui.Rect origin = sharePositionOrigin ?? defaultShareOrigin;
      if (_shareFilesOverride != null) {
        await _shareFilesOverride(filesToShare, shareText);
      } else if (_isIos) {
        bool sharedNatively = false;
        try {
          final XFile primary = filesToShare.first;
          final bool? ok = await _sharerChannel
              .invokeMethod<bool>('shareMediaWithText', {
                'filePath': primary.path,
                'mimeType': primary.mimeType ?? 'image/png',
                'text': shareText,
                'altText': altText.trim(),
                'caption': caption.trim(),
                if (referenceTitle != null && referenceTitle.trim().isNotEmpty)
                  'title': referenceTitle.trim(),
                if (clipboardPayload.isNotEmpty)
                  'clipboardText': clipboardPayload,
                'skipMetadataEmbed': true,
                'originX': origin.left,
                'originY': origin.top,
                'originWidth': origin.width,
                'originHeight': origin.height,
              });
          sharedNatively = ok == true;
        } on MissingPluginException {
          sharedNatively = false;
        } on PlatformException {
          sharedNatively = false;
        }
        if (!sharedNatively) {
          await SharePlus.instance.share(
            ShareParams(
              files: filesToShare,
              text: shareText,
              subject: referenceTitle,
              sharePositionOrigin: origin,
            ),
          );
        }
      } else {
        await SharePlus.instance.share(
          ShareParams(
            files: filesToShare,
            text: shareText,
            subject: referenceTitle,
            sharePositionOrigin: origin,
          ),
        );
      }

      // ⚡ Bolt: Defer transient file cleanup until after share sheet opens so directory I/O is off the critical path
      await Future.wait([
        pruneTransientFiles(
          tempDir,
          prefix: 'verse_',
          suffix: '.png',
          excludePath: imgFile.path,
        ),
        pruneTransientFiles(
          tempDir,
          prefix: 'verse_video_',
          suffix: '.mp4',
          excludePath: filesToShare.first.path,
        ),
      ]);
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error capturing image: $e");
      }
      return false;
    }
  }
}
