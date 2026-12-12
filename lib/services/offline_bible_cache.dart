import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Persists Bible chapters locally on-device so users with poor or costly
/// connectivity can read saved chapters offline.
class OfflineBibleCache {
  static const String _dirName = 'offline_bible_chapters';
  static final RegExp _safeBibleIdRegExp = RegExp(r'^[a-zA-Z0-9_-]{1,32}$');

  final Future<Directory> Function()? _directoryProvider;

  const OfflineBibleCache({
    @visibleForTesting Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider;

  static String _sanitizeBibleId(String bibleId) {
    final String cleaned = bibleId.trim().toLowerCase().replaceAll(':', '_');
    return _safeBibleIdRegExp.hasMatch(cleaned) ? cleaned : 'default';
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
        await folder.create(recursive: true);
      }
      final String safeId = _sanitizeBibleId(bibleId);
      return File('${folder.path}/${safeId}_${bookNr}_$chapter.json');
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
    try {
      return await file.exists();
    } catch (_) {
      return false;
    }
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
      if (!await file.exists()) return null;
      final dynamic decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final Map<int, String> verses = <int, String>{};
      for (final MapEntry<dynamic, dynamic> entry in decoded.entries) {
        final int? vNum = int.tryParse(entry.key.toString());
        final String text = (entry.value ?? '').toString().trim();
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
      final Map<String, String> payload = <String, String>{
        for (final MapEntry<int, String> e in verses.entries)
          if (e.key >= 1 && e.key <= 200 && e.value.trim().isNotEmpty)
            '${e.key}': e.value.trim(),
      };
      if (payload.isEmpty) return false;
      await file.writeAsString(jsonEncode(payload));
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
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
