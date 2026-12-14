import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../widgets/verse_preview_card.dart';
import 'image_validation.dart';

/// Reading surface theme options for the Bible reader tab.
enum BibleReadingTheme {
  system(id: 'system', localeKey: 'bible_theme_system'),
  sepia(id: 'sepia', localeKey: 'bible_theme_sepia');

  final String id;
  final String localeKey;

  const BibleReadingTheme({required this.id, required this.localeKey});

  static BibleReadingTheme fromId(String? id) {
    for (final BibleReadingTheme value in BibleReadingTheme.values) {
      if (value.id == id) return value;
    }
    return BibleReadingTheme.system;
  }
}

/// Persisted typography & comfort preferences for the minimalist Bible reader tab.
class BibleReaderTypography {
  static const double minFontSize = 13.0;
  static const double maxFontSize = 30.0;
  static const double defaultFontSize = 17.5;
  static const double minDyslexiaFontSize = 18.0;
  static const VerseFontFamily defaultFontFamily = VerseFontFamily.sans;

  final VerseFontFamily fontFamily;
  final double fontSize;
  final bool dyslexiaFriendly;
  final BibleReadingTheme readingTheme;
  final bool readingRulerEnabled;
  final bool reduceAutoScroll;
  final String ttsGender;

  const BibleReaderTypography({
    this.fontFamily = defaultFontFamily,
    this.fontSize = defaultFontSize,
    this.dyslexiaFriendly = false,
    this.readingTheme = BibleReadingTheme.system,
    this.readingRulerEnabled = false,
    this.reduceAutoScroll = false,
    this.ttsGender = 'Female',
  });

  /// Effective font family (uses Braille Institute's Atkinson Hyperlegible in dyslexia mode).
  VerseFontFamily get effectiveFontFamily =>
      dyslexiaFriendly ? VerseFontFamily.atkinsonHyperlegible : fontFamily;

  /// Effective font size (guarantees comfortable >= 18pt in dyslexia mode).
  double get effectiveFontSize => dyslexiaFriendly
      ? (fontSize < minDyslexiaFontSize ? minDyslexiaFontSize : fontSize)
      : fontSize;

  /// Generous line height in dyslexia mode to prevent line-tracking crowding.
  double get effectiveLineHeight => dyslexiaFriendly ? 1.85 : 1.65;

  /// Extra character spacing in dyslexia mode per British Dyslexia Association / WCAG guidance.
  double get effectiveLetterSpacing => dyslexiaFriendly ? 0.65 : 0.0;

  /// Extra word spacing in dyslexia mode to prevent word-merging rivers.
  double? get effectiveWordSpacing => dyslexiaFriendly ? 2.5 : null;

  bool get isDefault =>
      !dyslexiaFriendly &&
      readingTheme == BibleReadingTheme.system &&
      !readingRulerEnabled &&
      !reduceAutoScroll &&
      fontFamily == defaultFontFamily &&
      (fontSize - defaultFontSize).abs() < 0.1;

  BibleReaderTypography copyWith({
    VerseFontFamily? fontFamily,
    double? fontSize,
    bool? dyslexiaFriendly,
    BibleReadingTheme? readingTheme,
    bool? readingRulerEnabled,
    bool? reduceAutoScroll,
    String? ttsGender,
  }) {
    return BibleReaderTypography(
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: (fontSize ?? this.fontSize).clamp(minFontSize, maxFontSize),
      dyslexiaFriendly: dyslexiaFriendly ?? this.dyslexiaFriendly,
      readingTheme: readingTheme ?? this.readingTheme,
      readingRulerEnabled: readingRulerEnabled ?? this.readingRulerEnabled,
      reduceAutoScroll: reduceAutoScroll ?? this.reduceAutoScroll,
      ttsGender: ttsGender == 'Male'
          ? 'Male'
          : (ttsGender == 'Female' ? 'Female' : this.ttsGender),
    );
  }
}

/// Available highlighter colors for Bible reader verses, each paired with a
/// distinct non-color geometric symbol and high-contrast accent border for
/// color-blindness / daltonism accessibility (WCAG 1.4.1 Use of Color).
enum BibleHighlightColor {
  yellow(
    id: 'yellow',
    localeKey: 'highlight_yellow',
    symbol: Icons.wb_sunny_outlined,
    swatchColor: Color(0xFFFDD835),
    accentColor: Color(0xFFB28704),
    lightTint: Color(0x66FFF176),
    darkTint: Color(0x52FBC02D),
  ),
  green(
    id: 'green',
    localeKey: 'highlight_green',
    symbol: Icons.eco_outlined,
    swatchColor: Color(0xFF66BB6A),
    accentColor: Color(0xFF2E7D32),
    lightTint: Color(0x59A5D6A7),
    darkTint: Color(0x4D43A047),
  ),
  pink(
    id: 'pink',
    localeKey: 'highlight_pink',
    symbol: Icons.favorite_outline,
    swatchColor: Color(0xFFF06292),
    accentColor: Color(0xFFC2185B),
    lightTint: Color(0x59F48FB1),
    darkTint: Color(0x4DD81B60),
  ),
  blue(
    id: 'blue',
    localeKey: 'highlight_blue',
    symbol: Icons.water_drop_outlined,
    swatchColor: Color(0xFF42A5F5),
    accentColor: Color(0xFF1565C0),
    lightTint: Color(0x5990CAF9),
    darkTint: Color(0x4D1E88E5),
  );

  final String id;
  final String localeKey;
  final IconData symbol;
  final Color swatchColor;
  final Color accentColor;
  final Color lightTint;
  final Color darkTint;

  const BibleHighlightColor({
    required this.id,
    required this.localeKey,
    required this.symbol,
    required this.swatchColor,
    required this.accentColor,
    required this.lightTint,
    required this.darkTint,
  });

  Color tintForBrightness(Brightness brightness) {
    return brightness == Brightness.dark ? darkTint : lightTint;
  }

  static BibleHighlightColor? fromId(String? id) {
    if (id == null) return null;
    for (final BibleHighlightColor value in BibleHighlightColor.values) {
      if (value.id == id) return value;
    }
    return null;
  }
}

/// Persists verse highlights locally on-device keyed by canonical
/// `bookNr:chapter:verse` so highlights remain intact across translations and
/// app restarts.
class BibleHighlightService {
  static const String _fileName = 'bible_highlights.json';
  static const String _typographyFileName = 'bible_reader_typography.json';
  static const int maxTypographyFileBytes = 16 * 1024;
  static const int maxHighlightsFileBytes = 512 * 1024;
  static const int _maxEntries = 10000;
  static final RegExp _keyRegExp = RegExp(r'^\d{1,2}:\d{1,3}:\d{1,3}$');

  final Future<Directory> Function()? _directoryProvider;

  const BibleHighlightService({
    @visibleForTesting Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider;

  static String makeKey({
    required int bookNr,
    required int chapter,
    required int verse,
  }) => '$bookNr:$chapter:$verse';

  static Future<bool> _isSafeRegularFile(File file, {required int maxBytes}) async {
    try {
      // 🛡️ Sentinel: Reject symlinks across ancestor lineage, non-regular files, and oversized JSON files
      if (await hasSymbolicLinkInLineage(file.path)) return false;
      if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file) {
        return false;
      }
      final int len = await file.length();
      return len > 0 && len <= maxBytes;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _writeSafeJsonFile(File file, String encoded, {required int maxBytes}) async {
    final FileSystemEntityType existingType = await FileSystemEntity.type(file.path, followLinks: false);
    if (existingType != FileSystemEntityType.notFound && existingType != FileSystemEntityType.file) {
      return;
    }
    if (utf8.encode(encoded).length > maxBytes) return;
    await file.writeAsString(encoded);
  }

  Future<File?> _resolveFile([String name = _fileName]) async {
    try {
      final Directory dir =
          await (_directoryProvider ?? getApplicationSupportDirectory)();
      if (await hasSymbolicLinkInLineage(dir.path)) return null;
      final String path = '${dir.path}/$name';
      if (await hasSymbolicLinkInLineage(path)) return null;
      return File(path);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('BibleHighlightService directory unavailable: $e');
      }
      return null;
    }
  }

  Future<BibleReaderTypography> loadTypography() async {
    final File? file = await _resolveFile(_typographyFileName);
    if (file == null) return const BibleReaderTypography();
    try {
      if (!await _isSafeRegularFile(file, maxBytes: maxTypographyFileBytes)) {
        return const BibleReaderTypography();
      }
      final dynamic decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const BibleReaderTypography();
      final String? familyName = decoded['fontFamily']?.toString();
      VerseFontFamily family = BibleReaderTypography.defaultFontFamily;
      if (familyName != null) {
        for (final VerseFontFamily candidate in VerseFontFamily.values) {
          if (candidate.name == familyName) {
            family = candidate;
            break;
          }
        }
      }
      final num? rawSize = decoded['fontSize'] is num
          ? decoded['fontSize'] as num
          : num.tryParse(decoded['fontSize']?.toString() ?? '');
      // 🛡️ Sentinel: Guard rawSize.isFinite so NaN/Infinity values cannot pass .clamp() into layout
      final double size = rawSize != null && rawSize.isFinite
          ? rawSize.toDouble().clamp(
              BibleReaderTypography.minFontSize,
              BibleReaderTypography.maxFontSize,
            )
          : BibleReaderTypography.defaultFontSize;
      final bool dyslexiaFriendly = decoded['dyslexiaFriendly'] == true;
      final BibleReadingTheme readingTheme = BibleReadingTheme.fromId(
        decoded['readingTheme']?.toString(),
      );
      final bool readingRulerEnabled = decoded['readingRulerEnabled'] == true;
      final bool reduceAutoScroll = decoded['reduceAutoScroll'] == true;
      final String ttsGender = decoded['ttsGender'] == 'Male'
          ? 'Male'
          : 'Female';
      return BibleReaderTypography(
        fontFamily: family,
        fontSize: size,
        dyslexiaFriendly: dyslexiaFriendly,
        readingTheme: readingTheme,
        readingRulerEnabled: readingRulerEnabled,
        reduceAutoScroll: reduceAutoScroll,
        ttsGender: ttsGender,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error loading Bible reader typography: $e');
      }
      return const BibleReaderTypography();
    }
  }

  Future<void> saveTypography(BibleReaderTypography typography) async {
    final File? file = await _resolveFile(_typographyFileName);
    if (file == null) return;
    try {
      final String encoded = jsonEncode({
        'fontFamily': typography.fontFamily.name,
        'fontSize': typography.fontSize.isFinite
            ? typography.fontSize.clamp(
                BibleReaderTypography.minFontSize,
                BibleReaderTypography.maxFontSize,
              )
            : BibleReaderTypography.defaultFontSize,
        'dyslexiaFriendly': typography.dyslexiaFriendly,
        'readingTheme': typography.readingTheme.id,
        'readingRulerEnabled': typography.readingRulerEnabled,
        'reduceAutoScroll': typography.reduceAutoScroll,
        'ttsGender': typography.ttsGender,
      });
      await _writeSafeJsonFile(file, encoded, maxBytes: maxTypographyFileBytes);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error saving Bible reader typography: $e');
      }
    }
  }

  Future<Map<String, BibleHighlightColor>> loadHighlights() async {
    final File? file = await _resolveFile();
    if (file == null) return <String, BibleHighlightColor>{};
    try {
      if (!await _isSafeRegularFile(file, maxBytes: maxHighlightsFileBytes)) {
        return <String, BibleHighlightColor>{};
      }
      final String raw = await file.readAsString();
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, BibleHighlightColor>{};
      final Map<String, BibleHighlightColor> result =
          <String, BibleHighlightColor>{};
      for (final MapEntry<dynamic, dynamic> entry in decoded.entries) {
        if (result.length >= _maxEntries) break;
        final String key = entry.key.toString();
        if (!_keyRegExp.hasMatch(key)) continue;
        final BibleHighlightColor? color = BibleHighlightColor.fromId(
          entry.value?.toString(),
        );
        if (color != null) {
          result[key] = color;
        }
      }
      return result;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error loading Bible highlights: $e');
      }
      return <String, BibleHighlightColor>{};
    }
  }

  Future<void> saveHighlights(Map<String, BibleHighlightColor> highlights) async {
    final File? file = await _resolveFile();
    if (file == null) return;
    try {
      final Map<String, String> serialized = <String, String>{};
      for (final MapEntry<String, BibleHighlightColor> entry
          in highlights.entries) {
        if (serialized.length >= _maxEntries) break;
        if (_keyRegExp.hasMatch(entry.key)) {
          serialized[entry.key] = entry.value.id;
        }
      }
      await _writeSafeJsonFile(
        file,
        jsonEncode(serialized),
        maxBytes: maxHighlightsFileBytes,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error saving Bible highlights: $e');
      }
    }
  }
}
