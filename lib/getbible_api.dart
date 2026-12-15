import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'book_mapping.dart';
import 'rvr1960_psalm_superscriptions.dart';

class BibleSearchResult {
  final String bookName;
  final int bookNumber;
  final int chapter;
  final int verse;
  final String reference;
  final String text;

  const BibleSearchResult({
    required this.bookName,
    required this.bookNumber,
    required this.chapter,
    required this.verse,
    required this.reference,
    required this.text,
  });
}

class _CachedChapter {
  final Map<int, String> byVerse;
  final String fullChapterText;

  const _CachedChapter({
    required this.byVerse,
    required this.fullChapterText,
  });

  String? extractRange(String? startVerse, String? endVerse) {
    if (startVerse == null) {
      return fullChapterText.isNotEmpty ? fullChapterText : null;
    }
    final int? startV = int.tryParse(startVerse);
    final int? endV = endVerse != null ? int.tryParse(endVerse) : startV;
    if (startV == null || endV == null || endV < startV) return null;

    if (startV == endV) {
      final String? single = byVerse[startV];
      return (single != null && single.isNotEmpty) ? single : null;
    }

    final StringBuffer sb = StringBuffer();
    for (int v = startV; v <= endV; v++) {
      final String? verseText = byVerse[v];
      if (verseText != null && verseText.isNotEmpty) {
        if (sb.isNotEmpty) sb.write(' ');
        sb.write(verseText);
      }
    }
    return sb.isNotEmpty ? sb.toString() : null;
  }
}

class GetBibleAPI {
  static const String baseUrl = "https://api.getbible.net/v2";
  static const String bollsBaseUrl = "https://bolls.life/get-text";
  static const String youVersionBaseUrl = "https://api.youversion.com/v1";
  static const String youVersionPortalUrl = "https://platform.youversion.com/";
  static const int maxResponseBytes = 2 * 1024 * 1024;
  static const int maxPassageChars = 5000;
  static const int _maxYouVersionCacheEntries = 16;
  static const String defaultYouVersionApiKey = String.fromEnvironment(
    'YOUVERSION_API_KEY',
  );
  static const String _yvSecureKeyName = "youversion_api_key";
  static const String _legacyYvKeyFileName = ".youversion_api_key";
  static const FlutterSecureStorage _defaultSecureStorage =
      FlutterSecureStorage();

  static final RegExp _yvKeyRegExp = RegExp(r'^[A-Za-z0-9\-_.:]{8,128}$');
  // 🛡️ Sentinel: Only allow `yv:<digits>` or safe alphanumeric slugs so colons and negative IDs are rejected up front
  static final RegExp _bibleIdRegExp = RegExp(
    r'^(?:yv:\d{1,12}|[a-zA-Z0-9_-]{1,32})$',
  );
  // ⚡ Bolt: Hoist validation and control-character RegExps to static finals so hot loops avoid recompiling patterns
  static final RegExp _isoLangRegExp = RegExp(r'^[a-z]{2}$');
  static final RegExp _youVersionIdRegExp = RegExp(r'^\d{1,12}$');
  static final RegExp _usfmDigitsRegExp = RegExp(r'^\d{1,3}$');
  static final RegExp _unsafeTextCharsRegExp = RegExp(
    r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F\u200E\u200F\u202A-\u202E\u2066-\u2069]',
  );

  static final RegExp _referenceRegExp = RegExp(
    r'^((?:\d\s+)?[a-zA-ZáéíóúâêîôûãõçñÁÉÍÓÚÂÊÎÔÛÃÕÇÑ]+(?:\s+[a-zA-ZáéíóúâêîôûãõçñÁÉÍÓÚÂÊÎÔÛÃÕÇÑ]+)*)\s+(\d+)(?::(\d+)(?:-(\d+))?)?$',
  );
  // ⚡ Bolt: Pre-compile verse cleanup patterns once and reuse a persistent HTTP client
  // 🛡️ Sentinel: Use negated character classes [^<>]* / [^<]* so unclosed `<sup` tags run in O(N) linear time without ReDoS backtracking
  static final RegExp _footnoteTagRegExp = RegExp(
    r'<(sup|S)\b[^<>]*>[^<]*</\1>',
    caseSensitive: false,
  );
  static final RegExp _htmlTagRegExp = RegExp(r'<[^<>]+>');
  static final RegExp _circledMarkerRegExp = RegExp(r'[\u24B6-\u24E9\u2460-\u2473]');
  static final RegExp _bracketNumberRegExp = RegExp(r'\[\d+\]');
  static final RegExp _whitespaceRegExp = RegExp(r'\s+');
  static final http.Client _sharedHttpClient = http.Client();

  // ⚡ Bolt: Pre-compute lowercase and diacritic-stripped book mappings once so
  // case-insensitive and accent-insensitive fallback lookups are O(1).
  static String _stripDiacritics(String input) {
    const String accented = 'áàâãäéèêëíìîïóòôõöúùûüçñ';
    const String plain = 'aaaaaeeeeiiiiooooouuuucn';
    final String lower = input.toLowerCase();
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < lower.length; i++) {
      final String ch = lower[i];
      final int idx = accented.indexOf(ch);
      sb.write(idx >= 0 ? plain[idx] : ch);
    }
    return sb.toString();
  }

  static final Map<String, Map<String, int>> _lowercaseBookMapping = {
    for (final langEntry in bookMapping.entries)
      langEntry.key: {
        for (final bookEntry in langEntry.value.entries)
          bookEntry.key.toLowerCase(): bookEntry.value,
      },
  };

  static final Map<String, Map<String, int>> _asciiBookMapping = {
    for (final langEntry in bookMapping.entries)
      langEntry.key: {
        for (final bookEntry in langEntry.value.entries)
          _stripDiacritics(bookEntry.key): bookEntry.value,
      },
  };

  /// Maps version IDs to `bolls.life` translation codes that return verified, clean Scripture text.
  static const Map<String, String> _bollsVersionMap = {
    // Portuguese (pt)
    "naa": "NAA",
    "ara": "ARA",
    "nvt": "NVT",
    "ntlh": "NTLH",
    "acf": "ACF11",
    "arc": "ARC09",
    "kja": "KJA",
    "vfl": "VFL",
    "cnbb": "CNBB",
    "alm21": "ALM21",
    // English (en)
    "web": "WEB",
    "bsb": "BSB",
    "esv": "ESV",
    "nlt": "NLT",
    "nkjv": "NKJV",
    "csb": "CSB17",
    "nasb": "NASB",
    // Spanish (es)
    "rv1960": "RV1960",
    "ntv": "NTV",
    "lbla": "LBLA",
    "pdt": "PDT",
    "btx3": "BTX3",
    "rv2004": "RV2004",
  };

  /// Maps version IDs to official YouVersion Platform Bible IDs.
  static const Map<String, int> _youVersionIdMap = {
    "blt": 3254,
    "bsb": 3034,
    "web": 206,
    "asv": 12,
    "cpdv": 42,
    "fbv": 1932,
    "gnv": 2163,
    "lsv": 2660,
    "wmb": 1209,
    "pddpt": 3365,
    "rves": 147,
    "vbl": 3291,
  };

  /// Curated inspiring USFM passages for Verse of the Day fallback.
  static const List<String> _curatedVotdUsfms = [
    "JHN.3.16",
    "PSA.23.1-4",
    "PHP.4.13",
    "JER.29.11",
    "ROM.8.28",
    "ISA.41.10",
    "MAT.11.28-30",
    "PRO.3.5-6",
    "JOS.1.9",
    "PSA.119.105",
    "1CO.13.4-7",
    "GAL.5.22-23",
    "PSA.46.1",
    "ISA.40.31",
    "ROM.12.2",
    "PSA.27.1",
    "JHN.14.27",
    "HEB.11.1",
    "MAT.5.14-16",
    "PSA.91.1-2",
    "2TI.1.7",
    "1PE.5.7",
    "PSA.34.8",
    "LAM.3.22-23",
    "EPH.2.8-9",
    "PSA.121.1-2",
    "ROM.15.13",
    "MIC.6.8",
    "JHN.8.12",
    "PSA.37.4-5",
    "COL.3.14",
  ];

  static Future<File> _getLegacyYvKeyFile() async {
    final dir = await getApplicationSupportDirectory();
    return File("${dir.path}/$_legacyYvKeyFileName");
  }

  static Future<void> _deleteLegacyYvKeyFile() async {
    try {
      final file = await _getLegacyYvKeyFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static String? normalizeYouVersionApiKey(String? text) {
    if (text == null) return null;
    final String trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    if (_yvKeyRegExp.hasMatch(trimmed)) return trimmed;
    return null;
  }

  static Future<void> _cancelStreamQuietly(
    StreamSubscription<List<int>>? subscription,
  ) async {
    if (subscription == null) return;
    try {
      await subscription
          .cancel()
          .catchError((_) {})
          .timeout(const Duration(seconds: 2), onTimeout: () {});
    } catch (_) {}
  }

  static Future<({int statusCode, String body})> _getBoundedResponse(
    http.Client client,
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final http.Request request = http.Request('GET', uri)..followRedirects = false;
    if (headers != null) {
      request.headers.addAll(headers);
    }
    final http.StreamedResponse streamed = await client
        .send(request)
        .timeout(timeout);
    final int? contentLength = streamed.contentLength;
    if (contentLength != null && contentLength > maxResponseBytes) {
      // 🛡️ Sentinel: Cancel oversized streams with a short timeout instead of draining
      // so advertised multi-GB payloads abort immediately without hanging or wasting bandwidth.
      await _cancelStreamQuietly(
        streamed.stream.listen((_) {}, onError: (_) {}, cancelOnError: true),
      );
      throw const HttpException('Response exceeded maximum allowed size.');
    }
    final BytesBuilder builder = BytesBuilder(copy: false);
    final Completer<void> completer = Completer<void>();
    StreamSubscription<List<int>>? subscription;
    bool streamFinished = false;
    try {
      subscription = streamed.stream.listen(
        (List<int> chunk) {
          if (completer.isCompleted) return;
          if (builder.length + chunk.length > maxResponseBytes) {
            completer.completeError(
              const HttpException('Response exceeded maximum allowed size.'),
            );
            return;
          }
          builder.add(chunk);
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!completer.isCompleted) {
            completer.completeError(error, stackTrace);
          }
        },
        onDone: () {
          streamFinished = true;
          if (!completer.isCompleted) {
            completer.complete();
          }
        },
        cancelOnError: true,
      );
      // 🛡️ Sentinel: Ensure stalled chunked streams are explicitly cancelled when timeout fires
      await completer.future.timeout(timeout);
    } finally {
      if (!streamFinished) {
        await _cancelStreamQuietly(subscription);
      }
    }
    return (
      statusCode: streamed.statusCode,
      body: utf8.decode(builder.takeBytes(), allowMalformed: true),
    );
  }

  @visibleForTesting
  static Future<({int statusCode, String body})> getBoundedResponseForTest(
    http.Client client,
    Uri uri, {
    Duration timeout = const Duration(seconds: 10),
  }) => _getBoundedResponse(client, uri, timeout: timeout);

  static Future<String?> loadYouVersionApiKey({
    FlutterSecureStorage? secureStorage,
  }) async {
    final storage = secureStorage ?? _defaultSecureStorage;
    try {
      final stored = await storage.read(key: _yvSecureKeyName);
      final validStored = normalizeYouVersionApiKey(stored);
      if (validStored != null) {
        await _deleteLegacyYvKeyFile();
        return validStored;
      }
      if (stored != null) {
        await storage.delete(key: _yvSecureKeyName);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error loading YouVersion API key from secure storage: $e");
      }
    }

    // One-time migration from legacy plaintext file
    try {
      final file = await _getLegacyYvKeyFile();
      if (await file.exists()) {
        final raw = (await file.readAsString()).trim();
        final validKey = normalizeYouVersionApiKey(raw);
        await file.delete();
        if (validKey != null) {
          await storage.write(key: _yvSecureKeyName, value: validKey);
          return validKey;
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error migrating legacy YouVersion API key: $e");
      }
    }
    return defaultYouVersionApiKey.isNotEmpty ? defaultYouVersionApiKey : null;
  }

  static Future<void> saveYouVersionApiKey(
    String apiKey, {
    FlutterSecureStorage? secureStorage,
  }) async {
    _youVersionBiblesCache.clear();
    final storage = secureStorage ?? _defaultSecureStorage;
    try {
      final String trimmed = apiKey.trim();
      final String? normalized = normalizeYouVersionApiKey(trimmed);
      if (trimmed.isEmpty || normalized == null) {
        await storage.delete(key: _yvSecureKeyName);
      } else {
        await storage.write(key: _yvSecureKeyName, value: normalized);
      }
      await _deleteLegacyYvKeyFile();
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error saving YouVersion API key: $e");
      }
    }
  }

  static Future<String?> detectYouVersionKeyFromClipboard() async {
    try {
      final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
      return normalizeYouVersionApiKey(data?.text);
    } catch (_) {}
    return null;
  }

  static List<Map<String, String>> _getBuiltInVersions(String langPrefix) {
    if (langPrefix == "pt") {
      return [
        {"id": "naa", "name": "Nova Almeida Atualizada (NAA)"},
        {"id": "ara", "name": "Almeida Revista e Atualizada (ARA)"},
        {"id": "nvt", "name": "Nova Versão Transformadora (NVT)"},
        {"id": "ntlh", "name": "Nova Tradução na Linguagem de Hoje (NTLH)"},
        {"id": "yv:3254", "name": "Bíblia Livre Para Todos (BLT • YouVersion)"},
        {"id": "acf", "name": "Almeida Corrigida Fiel (ACF)"},
        {"id": "arc", "name": "Almeida Revista e Corrigida (ARC)"},
        {"id": "kja", "name": "Bíblia King James Atualizada (KJA)"},
        {"id": "vfl", "name": "Versão Fácil de Ler (VFL)"},
        {"id": "cnbb", "name": "Bíblia CNBB"},
        {"id": "alm21", "name": "Almeida Século 21 (A21)"},
        {"id": "almeida", "name": "Almeida Atualizada (Clássica)"},
        {"id": "livre", "name": "Bíblia Livre"},
      ];
    } else if (langPrefix == "en") {
      return [
        {"id": "web", "name": "World English Bible"},
        {"id": "bsb", "name": "Berean Standard Bible (BSB • YouVersion)"},
        {"id": "esv", "name": "English Standard Version (ESV)"},
        {"id": "nlt", "name": "New Living Translation (NLT)"},
        {"id": "nkjv", "name": "New King James Version (NKJV)"},
        {"id": "csb", "name": "Christian Standard Bible (CSB)"},
        {"id": "nasb", "name": "New American Standard Bible (NASB)"},
        {"id": "yv:1932", "name": "Free Bible Version (FBV • YouVersion)"},
        {"id": "yv:2163", "name": "Geneva Bible (GNV • YouVersion)"},
        {"id": "yv:2660", "name": "Literal Standard Version (LSV • YouVersion)"},
        {"id": "yv:42", "name": "Catholic Public Domain Version (CPDV • YouVersion)"},
        {"id": "yv:1209", "name": "World Messianic Bible (WMB • YouVersion)"},
        {"id": "kjv", "name": "King James Version"},
        {"id": "asv", "name": "American Standard Version"},
        {"id": "bbe", "name": "Bible in Basic English"},
      ];
    } else if (langPrefix == "es") {
      return [
        {"id": "rv1960", "name": "Reina-Valera 1960 (RVR1960)"},
        {"id": "ntv", "name": "Nueva Traducción Viviente (NTV)"},
        {"id": "lbla", "name": "La Biblia de las Américas (LBLA)"},
        {"id": "pdt", "name": "Palabra de Dios para Todos (PDT)"},
        {"id": "yv:3291", "name": "Versión Biblia Libre (VBL • YouVersion)"},
        {"id": "yv:3365", "name": "Palabra de Dios para ti (PdDpt • YouVersion)"},
        {"id": "yv:147", "name": "Reina-Valera Antigua (RVES • YouVersion)"},
        {"id": "btx3", "name": "La Biblia Textual (BTX3)"},
        {"id": "rv2004", "name": "Reina Valera Gómez (RV2004)"},
        {"id": "valera", "name": "Reina Valera (1909)"},
        {"id": "sse", "name": "Sagradas Escrituras (1569)"},
      ];
    }
    return [];
  }

  static List<Map<String, String>> getBuiltInVersions(String lang) {
    if (lang.length < 2) return [];
    return _getBuiltInVersions(lang.substring(0, 2).toLowerCase());
  }

  // ⚡ Bolt: Bounded LRU in-memory pre-cleaned & indexed chapter cache for O(1) verse lookups
  static const int _maxCachedChapters = 30;
  static final Map<String, _CachedChapter> _chapterCache = {};
  static final Map<String, List<Map<String, String>>> _youVersionBiblesCache =
      {};

  @visibleForTesting
  static int get cachedYouVersionBiblesCount => _youVersionBiblesCache.length;

  @visibleForTesting
  static void clearChapterCache() => _chapterCache.clear();

  static _CachedChapter? _getCachedChapter(String key) {
    final _CachedChapter? hit = _chapterCache.remove(key);
    if (hit != null) {
      _chapterCache[key] = hit;
    }
    return hit;
  }

  static void _cacheChapter(String key, _CachedChapter chapter) {
    _chapterCache.remove(key);
    if (_chapterCache.length >= _maxCachedChapters) {
      _chapterCache.remove(_chapterCache.keys.first);
    }
    _chapterCache[key] = chapter;
  }

  static Future<List<Map<String, String>>> getVersions({
    String lang = "en",
    String? youVersionApiKey,
    http.Client? httpClient,
  }) async {
    try {
      if (lang.length < 2) return [];
      final String langPrefix = lang.substring(0, 2).toLowerCase();
      final List<Map<String, String>> builtIn = _getBuiltInVersions(langPrefix);
      final String effectiveKey =
          normalizeYouVersionApiKey(youVersionApiKey) ??
          normalizeYouVersionApiKey(defaultYouVersionApiKey) ??
          "";

      if (effectiveKey.isNotEmpty) {
        final List<Map<String, String>> yvVersions =
            await fetchYouVersionBibles(
              langPrefix: langPrefix,
              apiKey: effectiveKey,
              httpClient: httpClient,
            );
        if (yvVersions.isNotEmpty) {
          final Set<String> seenIds = {};
          final Set<String> seenNames = {};
          final List<Map<String, String>> combined = [];
          for (final v in [...builtIn, ...yvVersions]) {
            if (seenIds.add(v["id"]!) && seenNames.add(v["name"]!)) {
              combined.add(v);
            }
          }
          return combined;
        }
      }
      return builtIn;
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error fetching versions: $e");
      }
      return [];
    }
  }

  static String _keyFingerprint(String apiKey) {
    int h1 = 0x811c9dc5;
    int h2 = 0x01000193;
    for (final int unit in apiKey.codeUnits) {
      h1 = ((h1 ^ unit) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 ^ (unit + 31)) * 0x85ebca6b) & 0xFFFFFFFF;
    }
    return "${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}";
  }

  /// Queries `GET https://api.youversion.com/v1/bibles?language_ranges[]={lang}`
  /// using the `X-YVP-App-Key` header.
  static Future<List<Map<String, String>>> fetchYouVersionBibles({
    required String langPrefix,
    required String apiKey,
    http.Client? httpClient,
  }) async {
    final String? safeApiKey = normalizeYouVersionApiKey(apiKey);
    final String safeLang = langPrefix.trim().toLowerCase();
    // 🛡️ Sentinel: Enforce strict 2-letter ISO language code allowlist before cache-key or URL interpolation
    if (safeApiKey == null || !_isoLangRegExp.hasMatch(safeLang)) {
      return [];
    }

    final String cacheKey = "$safeLang:${_keyFingerprint(safeApiKey)}";
    if (httpClient == null) {
      final List<Map<String, String>>? cached = _youVersionBiblesCache[cacheKey];
      if (cached != null) return cached;
    }

    final client = httpClient ?? _sharedHttpClient;
    final String iso3 = safeLang == "pt"
        ? "por"
        : (safeLang == "es" ? "spa" : "eng");
    final Uri uri = Uri.parse(
      "$youVersionBaseUrl/bibles?language_ranges%5B%5D=$safeLang&language_ranges%5B%5D=$iso3&page_size=50",
    );

    try {
      final response = await _getBoundedResponse(
        client,
        uri,
        headers: {
          "X-YVP-App-Key": safeApiKey,
          "Accept": "application/json",
        },
        timeout: const Duration(seconds: 10),
      );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        final List<dynamic> items = (decoded is Map<String, dynamic> && decoded["data"] is List)
            ? decoded["data"] as List<dynamic>
            : (decoded is List ? decoded : []);

        final List<Map<String, String>> result = [];
        for (final item in items) {
          if (item is Map<String, dynamic> && item["id"] != null) {
            final String id = item["id"].toString().trim();
            // 🛡️ Sentinel: Validate remote YouVersion ID and sanitize display metadata against Bidi/control/HTML injection
            if (!_youVersionIdRegExp.hasMatch(id)) continue;
            final String abbr = cleanVerseText(
              (item["abbreviation"] ?? item["local_abbreviation"] ?? "")
                  .toString(),
            );
            final String title = cleanVerseText(
              (item["title"] ?? item["name"] ?? item["local_title"] ?? "Bible $id")
                  .toString(),
            );
            final String safeTitle = title.isEmpty ? "Bible $id" : title;
            final String displayName =
                abbr.isNotEmpty && !safeTitle.contains(abbr)
                ? "$safeTitle ($abbr • YouVersion)"
                : "$safeTitle (YouVersion)";
            result.add({"id": "yv:$id", "name": displayName});
          }
        }
        if (httpClient == null && result.isNotEmpty) {
          if (_youVersionBiblesCache.length >= _maxYouVersionCacheEntries) {
            _youVersionBiblesCache.remove(_youVersionBiblesCache.keys.first);
          }
          _youVersionBiblesCache[cacheKey] = List<Map<String, String>>.unmodifiable(result);
        }
        return result;
      } else {
        if (kDebugMode) {
          debugPrint(
            "YouVersion /v1/bibles status (${response.statusCode})",
          );
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error calling YouVersion /v1/bibles: $e");
      }
    }
    return [];
  }

  static Map<String, String?> parseReference(
    String reference, {
    String lang = "en",
  }) => _parseReference(reference, lang: lang);

  static Map<String, String?> _parseReference(
    String reference, {
    String lang = "en",
  }) {
    final String trimmedRef = reference.trim();
    if (trimmedRef.isEmpty || trimmedRef.length > 100) {
      return {
        "book_nr": null,
        "chapter": null,
        "start_verse": null,
        "end_verse": null,
      };
    }

    String langPrefix = lang.length >= 2
        ? lang.substring(0, 2).toLowerCase()
        : "en";
    Map<String, int> mapping = bookMapping[langPrefix] ?? bookMapping["en"]!;

    Match? match = _referenceRegExp.firstMatch(trimmedRef);

    if (match == null) {
      return {
        "book_nr": null,
        "chapter": null,
        "start_verse": null,
        "end_verse": null,
      };
    }

    String bookName = match.group(1)!.trim();
    String chapter = match.group(2)!;
    String? startVerse = match.group(3);
    String? endVerse = match.group(4);

    final int? chapterNum = int.tryParse(chapter);
    if (chapterNum == null || chapterNum < 1 || chapterNum > 150) {
      return {
        "book_nr": null,
        "chapter": null,
        "start_verse": null,
        "end_verse": null,
      };
    }
    if (startVerse != null) {
      final int? startNum = int.tryParse(startVerse);
      if (startNum == null || startNum < 1 || startNum > 200) {
        return {
          "book_nr": null,
          "chapter": null,
          "start_verse": null,
          "end_verse": null,
        };
      }
    }
    if (endVerse != null) {
      final int? endNum = int.tryParse(endVerse);
      if (endNum == null || endNum < 1 || endNum > 200) {
        return {
          "book_nr": null,
          "chapter": null,
          "start_verse": null,
          "end_verse": null,
        };
      }
    }

    int? bookNr = mapping[bookName];
    if (bookNr == null) {
      final String lowerBook = bookName.toLowerCase();
      // Check across all languages so a user can type or switch languages seamlessly
      for (final prefix in [langPrefix, "pt", "en", "es"]) {
        final Map<String, int>? lowerMap = _lowercaseBookMapping[prefix];
        if (lowerMap != null) {
          bookNr = lowerMap[lowerBook];
          if (bookNr != null) break;
        }
      }
    }
    if (bookNr == null) {
      final String asciiBook = _stripDiacritics(bookName);
      for (final prefix in [langPrefix, "pt", "en", "es"]) {
        final Map<String, int>? asciiMap = _asciiBookMapping[prefix];
        if (asciiMap != null) {
          bookNr = asciiMap[asciiBook];
          if (bookNr != null) break;
        }
      }
    }

    return {
      "book_nr": bookNr?.toString(),
      "chapter": chapter,
      "start_verse": startVerse,
      "end_verse": endVerse,
    };
  }

  /// Cleans footnote tags (`<sup>...</sup>`), Strong's numbers (`<S>...</S>`),
  /// and HTML markup from verse text.
  static String cleanVerseText(String raw) {
    if (raw.isEmpty) return raw;
    String text = raw;
    // ⚡ Bolt: Fast-path skip HTML/tag regex passes (~41% faster chapter parsing) when no '<' or '[' markers exist
    if (text.contains('<')) {
      // Remove footnote and Strong's number tags along with their inner content
      text = text.replaceAll(_footnoteTagRegExp, '');
      // Remove remaining HTML tags
      text = text.replaceAll(_htmlTagRegExp, ' ');
    }
    // Remove stray circled footnote markers or bracketed numbers if any remain
    text = text.replaceAll(_circledMarkerRegExp, '');
    if (text.contains('[')) {
      text = text.replaceAll(_bracketNumberRegExp, '');
    }
    // 🛡️ Sentinel: Strip C0/C1 control chars and Unicode Bidi override/isolate chars to prevent text spoofing
    text = text.replaceAll(_unsafeTextCharsRegExp, '');
    // Collapse multiple spaces
    return text.replaceAll(_whitespaceRegExp, ' ').trim();
  }

  static Future<String?> getPassage(
    String bibleId,
    String reference, {
    String lang = "en",
    String? youVersionApiKey,
    http.Client? httpClient,
  }) async {
    final String safeBibleId = bibleId.trim();
    if (!_bibleIdRegExp.hasMatch(safeBibleId)) {
      return null;
    }

    final Map<String, String?> parsed = _parseReference(reference, lang: lang);
    final String? bookNrStr = parsed["book_nr"];
    final String? chapter = parsed["chapter"];
    final String? startVerse = parsed["start_verse"];
    final String? endVerse = parsed["end_verse"];

    if (bookNrStr == null || chapter == null) {
      return null;
    }

    final int? bookNr = int.tryParse(bookNrStr);
    if (bookNr == null || bookNr < 1 || bookNr > 66) return null;

    // Validate range early to prevent invalid start > end requests
    if (startVerse != null && endVerse != null) {
      final int? s = int.tryParse(startVerse);
      final int? e = int.tryParse(endVerse);
      if (s != null && e != null && e < s) {
        return null;
      }
    }

    final client = httpClient ?? _sharedHttpClient;
    final String normalizedId = safeBibleId.toLowerCase();
    final String effectiveYvKey =
        normalizeYouVersionApiKey(youVersionApiKey) ??
        normalizeYouVersionApiKey(defaultYouVersionApiKey) ??
        "";

    // 1. Try YouVersion Platform API (`/v1/bibles/{id}/passages/{usfm}?format=text`)
    // if `bibleId` is a `yv:<id>` version OR if `effectiveYvKey` is set for a mapped version
    int? yvBibleId;
    if (normalizedId.startsWith("yv:")) {
      final int? parsedYvId = int.tryParse(normalizedId.substring(3));
      if (parsedYvId == null || parsedYvId <= 0) return null;
      yvBibleId = parsedYvId;
    } else if (effectiveYvKey.isNotEmpty &&
        _youVersionIdMap.containsKey(normalizedId)) {
      yvBibleId = _youVersionIdMap[normalizedId];
    }

    if (yvBibleId != null && effectiveYvKey.isNotEmpty) {
      final String? usfmRef = buildUsfmReference(
        bookNr: bookNr,
        chapter: chapter,
        startVerse: startVerse,
        endVerse: endVerse,
      );
      if (usfmRef != null) {
        final String? yvText = await _fetchFromYouVersion(
          bibleId: yvBibleId,
          usfmRef: usfmRef,
          apiKey: effectiveYvKey,
          client: client,
        );
        if (yvText != null && yvText.isNotEmpty) {
          return yvText;
        }
      }
    }

    // 2. Try verified high-accuracy translations via `bolls.life`
    final String? bollsCode = _bollsVersionMap[normalizedId];
    if (bollsCode != null) {
      final String? bollsText = await _fetchFromBolls(
        translationCode: bollsCode,
        bookNr: bookNr,
        chapter: chapter,
        startVerse: startVerse,
        endVerse: endVerse,
        client: client,
      );
      if (bollsText != null && bollsText.isNotEmpty) {
        return bollsText;
      }
    }

    // 3. Fallback to GetBible v2 (`api.getbible.net/v2`)
    return _fetchFromGetBible(
      bibleId: safeBibleId,
      bookNr: bookNrStr,
      chapter: chapter,
      startVerse: startVerse,
      endVerse: endVerse,
      client: client,
    );
  }

  /// Parses a user-entered reference (e.g. `John 3:16`, `Salmos 23`) into
  /// canonical navigation coordinates for the Bible reader search.
  static ({int bookNr, int chapter, int? verse})? parseReferenceForNavigation(
    String reference, {
    String lang = "en",
  }) {
    final Map<String, String?> parsed = _parseReference(reference, lang: lang);
    final int? bookNr = int.tryParse(parsed["book_nr"] ?? "");
    final int? chapter = int.tryParse(parsed["chapter"] ?? "");
    if (bookNr == null || bookNr < 1 || bookNr > 66 || chapter == null) {
      return null;
    }
    final int maxChapters = bookChapterVerseCounts[bookNr]?.length ?? 150;
    if (chapter < 1 || chapter > maxChapters) return null;
    final int? startVerse = int.tryParse(parsed["start_verse"] ?? "");
    return (bookNr: bookNr, chapter: chapter, verse: startVerse);
  }

  /// Fetches all numbered verses for an entire Bible chapter (1-indexed).
  /// Reuses the shared chapter LRU cache populated by Bolls.life and GetBible v2.
  static Future<Map<int, String>?> getChapterVerses({
    required String bibleId,
    required int bookNr,
    required int chapter,
    String lang = "en",
    http.Client? httpClient,
  }) async {
    final String safeBibleId = bibleId.trim();
    if (!_bibleIdRegExp.hasMatch(safeBibleId) ||
        bookNr < 1 ||
        bookNr > 66 ||
        chapter < 1 ||
        chapter > 150) {
      return null;
    }

    final http.Client client = httpClient ?? _sharedHttpClient;
    final String normalizedId = safeBibleId.toLowerCase();
    final String chapterStr = chapter.toString();

    // 1. Try verified translations via Bolls.life
    String? bollsCode = _bollsVersionMap[normalizedId];
    if (bollsCode == null && normalizedId.startsWith("yv:")) {
      final String lowerLang = lang.trim().toLowerCase();
      bollsCode = lowerLang.startsWith("pt")
          ? "NAA"
          : (lowerLang.startsWith("es") ? "RV1960" : "WEB");
    }
    if (bollsCode != null) {
      await _fetchFromBolls(
        translationCode: bollsCode,
        bookNr: bookNr,
        chapter: chapterStr,
        startVerse: null,
        endVerse: null,
        client: client,
      );
      final _CachedChapter? cached = _getCachedChapter(
        "bolls:$bollsCode:$bookNr:$chapterStr",
      );
      if (cached != null && cached.byVerse.isNotEmpty) {
        return Map<int, String>.unmodifiable(cached.byVerse);
      }
    }

    // 2. Fallback to GetBible v2
    if (!normalizedId.startsWith("yv:")) {
      await _fetchFromGetBible(
        bibleId: safeBibleId,
        bookNr: bookNr.toString(),
        chapter: chapterStr,
        startVerse: null,
        endVerse: null,
        client: client,
      );
      final _CachedChapter? cached = _getCachedChapter(
        "getbible:$safeBibleId:$bookNr:$chapterStr",
      );
      if (cached != null && cached.byVerse.isNotEmpty) {
        return Map<int, String>.unmodifiable(cached.byVerse);
      }
    }

    return null;
  }

  static String _boundPassageLength(String text) {
    return text.length > maxPassageChars
        ? text.substring(0, maxPassageChars)
        : text;
  }

  static Future<String?> _fetchFromYouVersion({
    required int bibleId,
    required String usfmRef,
    required String apiKey,
    required http.Client client,
  }) async {
    final Uri uri = Uri.parse(
      "$youVersionBaseUrl/bibles/$bibleId/passages/${Uri.encodeComponent(usfmRef)}?format=text",
    );
    try {
      final response = await _getBoundedResponse(
        client,
        uri,
        headers: {
          "X-YVP-App-Key": apiKey,
          "Accept": "application/json",
        },
        timeout: const Duration(seconds: 10),
      );

      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          final dynamic content =
              decoded["content"] ??
              (decoded["data"] is Map<String, dynamic>
                  ? (decoded["data"] as Map<String, dynamic>)["content"]
                  : null);
          if (content is String && content.trim().isNotEmpty) {
            return _boundPassageLength(cleanVerseText(content));
          }
        }
      } else {
        if (kDebugMode) {
          debugPrint(
            "YouVersion passage error (${response.statusCode})",
          );
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error fetching YouVersion passage: $e");
      }
    }
    return null;
  }

  static Future<String?> _fetchFromBolls({
    required String translationCode,
    required int bookNr,
    required String chapter,
    required String? startVerse,
    required String? endVerse,
    required http.Client client,
  }) async {
    final String cacheKey = "bolls:$translationCode:$bookNr:$chapter";
    _CachedChapter? cached = _getCachedChapter(cacheKey);
    if (cached == null) {
      final Uri uri = Uri.parse(
        "$bollsBaseUrl/${Uri.encodeComponent(translationCode)}/$bookNr/${Uri.encodeComponent(chapter)}/",
      );
      try {
        final response = await _getBoundedResponse(
          client,
          uri,
          timeout: const Duration(seconds: 10),
        );
        if (response.statusCode == 200) {
          final parsed = jsonDecode(response.body);
          if (parsed is List && parsed.isNotEmpty) {
            final int? chapterNum = int.tryParse(chapter);
            final String? rvr1960Superscription =
                (translationCode == "RV1960" &&
                    bookNr == 19 &&
                    chapterNum != null)
                ? rvr1960PsalmSuperscriptions[chapterNum]
                : null;
            final Map<int, String> byVerse = {};
            final StringBuffer fullBuf = StringBuffer();
            for (final item in parsed) {
              if (item is Map<String, dynamic>) {
                final int? vNum = (item["verse"] is int)
                    ? item["verse"] as int
                    : int.tryParse(item["verse"]?.toString() ?? "");
                final String cleaned = cleanVerseText(
                  (item["text"] ?? "").toString(),
                );
                if (cleaned.isNotEmpty) {
                  final String verseText =
                      (vNum == 1 &&
                          rvr1960Superscription != null &&
                          !cleaned.toLowerCase().startsWith(
                            rvr1960Superscription.toLowerCase(),
                          ))
                      ? "$rvr1960Superscription\n$cleaned"
                      : cleaned;
                  if (vNum != null && vNum >= 1 && vNum <= 200) {
                    byVerse[vNum] = verseText;
                  }
                  if (fullBuf.isNotEmpty) fullBuf.write(' ');
                  fullBuf.write(verseText);
                }
              }
            }
            cached = _CachedChapter(
              byVerse: byVerse,
              fullChapterText: fullBuf.toString(),
            );
            _cacheChapter(cacheKey, cached);
          }
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint("Error fetching Bolls passage ($translationCode): $e");
        }
      }
    }

    if (cached != null) {
      final String? extracted = cached.extractRange(startVerse, endVerse);
      return extracted != null ? _boundPassageLength(extracted) : null;
    }
    return null;
  }

  static Future<String?> _fetchFromGetBible({
    required String bibleId,
    required String bookNr,
    required String chapter,
    required String? startVerse,
    required String? endVerse,
    required http.Client client,
  }) async {
    final String cacheKey = "getbible:$bibleId:$bookNr:$chapter";
    _CachedChapter? cached = _getCachedChapter(cacheKey);
    if (cached == null) {
      String safeBibleId = Uri.encodeComponent(bibleId);
      String safeBookNr = Uri.encodeComponent(bookNr);
      String safeChapter = Uri.encodeComponent(chapter);
      String url = "$baseUrl/$safeBibleId/$safeBookNr/$safeChapter.json";

      try {
        final response = await _getBoundedResponse(
          client,
          Uri.parse(url),
          timeout: const Duration(seconds: 10),
        );
        if (response.statusCode == 200) {
          final dynamic data = jsonDecode(response.body);
          final dynamic parsedVerses = data is Map ? data["verses"] : null;
          if (parsedVerses is List && parsedVerses.isNotEmpty) {
            final Map<int, String> byVerse = {};
            final StringBuffer fullBuf = StringBuffer();
            for (int i = 0; i < parsedVerses.length; i++) {
              final dynamic v = parsedVerses[i];
              if (v is! Map) continue;
              final String cleaned = cleanVerseText(
                (v["text"] ?? "").toString(),
              );
              if (cleaned.isNotEmpty) {
                byVerse[i + 1] = cleaned;
                if (fullBuf.isNotEmpty) fullBuf.write(' ');
                fullBuf.write(cleaned);
              }
            }
            cached = _CachedChapter(
              byVerse: byVerse,
              fullChapterText: fullBuf.toString(),
            );
            _cacheChapter(cacheKey, cached);
          }
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint("Error fetching GetBible passage: $e");
        }
      }
    }

    if (cached != null) {
      final String? extracted = cached.extractRange(startVerse, endVerse);
      return extracted != null ? _boundPassageLength(extracted) : null;
    }
    return null;
  }

  /// Fetches the YouVersion Verse of the Day (`GET /v1/verse-of-the-days/{day}`)
  /// or resolves a daily curated passage in the requested language and Bible version.
  static Future<Map<String, String>?> getVerseOfTheDay({
    required String lang,
    required String bibleId,
    String? youVersionApiKey,
    http.Client? httpClient,
  }) async {
    final client = httpClient ?? _sharedHttpClient;
    final DateTime now = DateTime.now();
    final int dayOfYear =
        now.difference(DateTime(now.year, 1, 1)).inDays + 1;

    String? usfmPassage;

    final String effectiveYvKey =
        normalizeYouVersionApiKey(youVersionApiKey) ??
        normalizeYouVersionApiKey(defaultYouVersionApiKey) ??
        "";

    // 1. Query YouVersion `/v1/verse-of-the-days/{day}` using the embedded/configured API key
    if (effectiveYvKey.isNotEmpty) {
      final Uri votdUri = Uri.parse(
        "$youVersionBaseUrl/verse-of-the-days/${dayOfYear.clamp(1, 366)}",
      );
      try {
        final response = await _getBoundedResponse(
          client,
          votdUri,
          headers: {
            "X-YVP-App-Key": effectiveYvKey,
            "Accept": "application/json",
          },
          timeout: const Duration(seconds: 8),
        );
        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            final dynamic rawUsfm =
                decoded["passage_id"] ??
                decoded["usfm"] ??
                (decoded["data"] is Map<String, dynamic>
                    ? (decoded["data"] as Map<String, dynamic>)["passage_id"]
                    : null);
            if (rawUsfm is String && rawUsfm.trim().isNotEmpty) {
              usfmPassage = rawUsfm.trim();
            } else if (rawUsfm is List && rawUsfm.isNotEmpty) {
              usfmPassage = rawUsfm.first.toString().trim();
            }
          }
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint("Error fetching YouVersion VOTD: $e");
        }
      }
    }

    // 2. Fallback to curated daily USFM if YouVersion VOTD wasn't returned
    usfmPassage ??=
        _curatedVotdUsfms[(dayOfYear - 1) % _curatedVotdUsfms.length];

    // Parse USFM e.g. "JHN.3.16" or "PSA.23.1-4" or "PSA.23.1-PSA.23.4"
    final Map<String, String>? resolved = resolveUsfmToLocalizedReference(
      usfmPassage,
      lang: lang,
    );
    if (resolved == null) return null;

    final String localizedReference = resolved["reference"]!;
    final String? text = await getPassage(
      bibleId,
      localizedReference,
      lang: lang,
      youVersionApiKey: youVersionApiKey,
      httpClient: client,
    );
    if (text == null || text.isEmpty) return null;

    return {
      "book": resolved["book"]!,
      "chapter": resolved["chapter"]!,
      "verse": resolved["verse"]!,
      "reference": localizedReference,
      "text": text,
    };
  }

  /// Converts a USFM passage ID like `JHN.3.16` or `PSA.23.1-4` into a localized
  /// book name, chapter, verse string, and human-readable reference.
  static Map<String, String>? resolveUsfmToLocalizedReference(
    String usfmPassage, {
    String lang = "pt",
  }) {
    final String cleaned = usfmPassage.trim().toUpperCase();
    // Handle ranges like "PSA.23.1-PSA.23.4" or "PSA.23.1-4" or single "JHN.3.16"
    final List<String> rangeParts = cleaned.split('-');
    final List<String> startTokens = rangeParts.first.split('.');
    if (startTokens.length < 2) return null;

    final String bookUsfm = startTokens[0];
    final int? bookNr = usfmToBookNr[bookUsfm];
    if (bookNr == null) return null;

    final String? bookName = getBookNameByNumber(bookNr, lang);
    if (bookName == null) return null;

    final String chapter = startTokens[1].trim();
    if (!_usfmDigitsRegExp.hasMatch(chapter)) return null;
    String versePart = startTokens.length >= 3 ? startTokens[2].trim() : "1";
    if (!_usfmDigitsRegExp.hasMatch(versePart)) return null;

    if (rangeParts.length > 1) {
      final List<String> endTokens = rangeParts.last.split('.');
      final String endVerse = endTokens.last.trim();
      if (endVerse.isNotEmpty &&
          _usfmDigitsRegExp.hasMatch(endVerse) &&
          endVerse != versePart) {
        versePart = "$versePart-$endVerse";
      }
    }

    final String reference = "$bookName $chapter:$versePart";
    return {
      "book": bookName,
      "chapter": chapter,
      "verse": versePart,
      "reference": reference,
    };
  }

  /// Searches Bible verses matching a keyword, phrase, or theme using
  /// Bolls.life's keyless semantic/lexical search endpoint (`/v2/find`).
  static Future<List<BibleSearchResult>> searchVerses({
    required String query,
    required String versionId,
    required String lang,
    int limit = 12,
    http.Client? client,
  }) async {
    final String trimmed = query.trim();
    if (trimmed.length < 2 || trimmed.length > 160) {
      return const [];
    }

    final String lowerLang = lang.trim().toLowerCase();
    final String langPrefix = lowerLang.startsWith('pt')
        ? 'pt'
        : (lowerLang.startsWith('es') ? 'es' : 'en');
    final String normalizedVersion = versionId.trim().toLowerCase();
    final String translation =
        _bollsVersionMap[normalizedVersion] ??
        (langPrefix == 'pt'
            ? 'NAA'
            : (langPrefix == 'es' ? 'RV1960' : 'WEB'));

    final Uri uri = Uri.parse(
      'https://bolls.life/v2/find/$translation'
      '?search=${Uri.encodeQueryComponent(trimmed)}'
      '&limit=${limit.clamp(1, 25)}&page=1',
    );

    final http.Client httpClient = client ?? _sharedHttpClient;
    try {
      final response = await _getBoundedResponse(
        httpClient,
        uri,
        headers: const {'Accept': 'application/json'},
      );
      if (response.statusCode != 200) {
        return const [];
      }
      final dynamic decoded = json.decode(response.body);
      final List<dynamic> rawResults;
      if (decoded is Map && decoded['results'] is List) {
        rawResults = decoded['results'] as List<dynamic>;
      } else if (decoded is List) {
        rawResults = decoded;
      } else {
        return const [];
      }

      // 🛡️ Sentinel: Enforce chapter/verse bounds and cap output size regardless of upstream payload length
      final int maxMatches = limit.clamp(1, 25);
      final List<String> canonicalBooks = getCanonicalBooks(langPrefix);
      final List<BibleSearchResult> matches = [];
      for (final item in rawResults) {
        if (matches.length >= maxMatches) break;
        if (item is! Map) continue;
        final int? bookNr = item['book'] is int
            ? item['book'] as int
            : int.tryParse('${item['book']}');
        final int? chapter = item['chapter'] is int
            ? item['chapter'] as int
            : int.tryParse('${item['chapter']}');
        final int? verse = item['verse'] is int
            ? item['verse'] as int
            : int.tryParse('${item['verse']}');
        final String cleaned = cleanVerseText('${item['text'] ?? ''}');
        if (bookNr == null ||
            bookNr < 1 ||
            bookNr > canonicalBooks.length ||
            chapter == null ||
            chapter < 1 ||
            chapter > 150 ||
            verse == null ||
            verse < 1 ||
            verse > 200 ||
            cleaned.isEmpty) {
          continue;
        }
        final String bookName = canonicalBooks[bookNr - 1];
        matches.add(
          BibleSearchResult(
            bookName: bookName,
            bookNumber: bookNr,
            chapter: chapter,
            verse: verse,
            reference: '$bookName $chapter:$verse',
            text: cleaned,
          ),
        );
      }
      return matches;
    } catch (e) {
      if (kDebugMode) {
        debugPrint("Error searching verses: $e");
      }
      return const [];
    }
  }
}
