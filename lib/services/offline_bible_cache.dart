import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../generator.dart';
import '../getbible_api.dart';
import 'image_validation.dart';

/// Persists Bible chapters locally on-device so users with poor or costly
/// connectivity can read saved chapters offline.
class OfflineBibleCache {
  static const String _dirName = 'offline_bible_chapters';
  static const int maxChapterFileBytes = 512 * 1024;
  static const int maxVerseTextChars = 2000;
  static final RegExp _safeBibleIdRegExp = RegExp(r'^[a-zA-Z0-9_-]{1,32}$');

  final Future<Directory> Function()? _directoryProvider;

  const OfflineBibleCache({
    @visibleForTesting Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider;

  static String _sanitizeBibleId(String bibleId) {
    final String cleaned = bibleId.trim().toLowerCase().replaceAll(':', '_');
    return _safeBibleIdRegExp.hasMatch(cleaned) ? cleaned : 'default';
  }

  static Future<bool> _isSafeRegularCacheFile(File file) async {
    try {
      // 🛡️ Sentinel: Reject symlinks across ancestor lineage, non-regular files, and oversized cache files
      if (await hasSymbolicLinkInLineage(file.path)) return false;
      final FileSystemEntityType type = await FileSystemEntity.type(
        file.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file) return false;
      final int len = await file.length();
      return len > 0 && len <= maxChapterFileBytes;
    } catch (_) {
      return false;
    }
  }

  Future<File?> _chapterFile({
    required String bibleId,
    required int bookNr,
    required int chapter,
    bool createDir = false,
  }) async {
    if (bookNr < 1 || bookNr > 66 || chapter < 1 || chapter > 150) {
      return null;
    }
    try {
      final Directory root =
          await (_directoryProvider ?? getApplicationSupportDirectory)();
      final Directory folder = Directory('${root.path}/$_dirName');
      if (createDir && !await folder.exists()) {
        if (await hasSymbolicLinkInLineage(root.path)) return null;
        await folder.create(recursive: true);
      }
      if (await hasSymbolicLinkInLineage(folder.path)) return null;
      final String safeId = _sanitizeBibleId(bibleId);
      final String path = '${folder.path}/${safeId}_${bookNr}_$chapter.json';
      if (await hasSymbolicLinkInLineage(path)) return null;
      return File(path);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('OfflineBibleCache directory unavailable: $e');
      }
      return null;
    }
  }

  Future<bool> hasChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async {
    final File? file = await _chapterFile(
      bibleId: bibleId,
      bookNr: bookNr,
      chapter: chapter,
    );
    if (file == null) return false;
    return _isSafeRegularCacheFile(file);
  }

  Future<Map<int, String>?> loadChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async {
    final File? file = await _chapterFile(
      bibleId: bibleId,
      bookNr: bookNr,
      chapter: chapter,
    );
    if (file == null) return null;
    try {
      if (!await _isSafeRegularCacheFile(file)) return null;
      final dynamic decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final Map<int, String> verses = <int, String>{};
      for (final MapEntry<dynamic, dynamic> entry in decoded.entries) {
        final int? vNum = int.tryParse(entry.key.toString());
        // 🛡️ Sentinel: Strip HTML, control chars, and Bidi overrides and cap length on persisted verses
        final String text = Generator.sanitizeText(
          GetBibleAPI.cleanVerseText((entry.value ?? '').toString()),
          maxLength: maxVerseTextChars,
        ).trim();
        if (vNum != null && vNum >= 1 && vNum <= 200 && text.isNotEmpty) {
          verses[vNum] = text;
        }
      }
      return verses.isEmpty ? null : Map<int, String>.unmodifiable(verses);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error reading offline chapter: $e');
      }
      return null;
    }
  }

  Future<bool> saveChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
    required Map<int, String> verses,
  }) async {
    if (verses.isEmpty) return false;
    final File? file = await _chapterFile(
      bibleId: bibleId,
      bookNr: bookNr,
      chapter: chapter,
      createDir: true,
    );
    if (file == null) return false;
    try {
      final FileSystemEntityType existingType = await FileSystemEntity.type(
        file.path,
        followLinks: false,
      );
      if (existingType != FileSystemEntityType.notFound &&
          existingType != FileSystemEntityType.file) {
        return false;
      }
      final Map<String, String> payload = <String, String>{};
      for (final MapEntry<int, String> e in verses.entries) {
        if (e.key < 1 || e.key > 200) continue;
        final String cleaned = Generator.sanitizeText(
          GetBibleAPI.cleanVerseText(e.value),
          maxLength: maxVerseTextChars,
        ).trim();
        if (cleaned.isNotEmpty) {
          payload['${e.key}'] = cleaned;
        }
      }
      if (payload.isEmpty) return false;
      final String encoded = jsonEncode(payload);
      if (utf8.encode(encoded).length > maxChapterFileBytes) return false;
      await file.writeAsString(encoded);
      return true;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error saving offline chapter: $e');
      }
      return false;
    }
  }

  Future<void> removeChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async {
    final File? file = await _chapterFile(
      bibleId: bibleId,
      bookNr: bookNr,
      chapter: chapter,
    );
    if (file == null) return;
    try {
      if (!await hasSymbolicLinkInLineage(file.path) &&
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
        await file.delete();
      }
    } catch (_) {}
  }
}
