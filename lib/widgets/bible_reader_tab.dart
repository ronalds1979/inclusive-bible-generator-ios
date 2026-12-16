import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import '../book_mapping.dart';
import '../generator.dart';
import '../getbible_api.dart';
import '../services/bible_highlight_service.dart';
import '../services/gemini_handoff_service.dart';
import '../services/offline_bible_cache.dart';
import '../services/tts_service.dart';
import '../services/voice_verse_service.dart';
import 'verse_preview_card.dart';

typedef ChapterVersesFetcher = Future<Map<int, String>?> Function({
  required String bibleId,
  required int bookNr,
  required int chapter,
  required String lang,
});

typedef BibleReaderSearchCallback = Future<List<BibleSearchResult>> Function({
  required String query,
  required String versionId,
  required String lang,
});

/// Minimalist, fluid, accessible Bible reader supporting:
/// - Book/chapter browsing, version & language switching, offline chapter saving
/// - Font type (including Atkinson Hyperlegible), text size, Dyslexia mode,
///   Sepia (low-blue) theme, Reading Ruler (line focus), and Reduce Auto-Scroll
/// - Full in-reader TTS audio controls (Play, Pause/Resume, Prev/Next verse, Speed)
///   with TalkBack overlap suppression
/// - Search by reference or topic, Voice navigation, and Hardware Keyboard shortcuts
/// - Multi-verse selection with Screen-Reader announcements, 4 CVD-safe highlighters,
///   Plain-Language Summary, Copy, and Share handoff to the Verse Image Generator.
class BibleReaderTab extends StatefulWidget {
  final Generator generator;
  final String uiLang;
  final String bibleLang;
  final Map<String, String> bibleVersionsMap;
  final String? selectedVersionName;
  final TtsService ttsService;
  final String ttsGender;
  final double ttsSpeedMultiplier;
  final bool colorBlindUiEnabled;
  final bool sermonModeEnabled;
  final ValueChanged<bool>? onSermonModeChanged;
  final bool voiceInputAvailable;
  final VoiceVerseService? voiceVerseService;
  final GeminiHandoffService geminiHandoffService;
  final BibleHighlightService highlightService;
  final OfflineBibleCache offlineCache;
  final ChapterVersesFetcher? chapterFetcherOverride;
  final BibleReaderSearchCallback? verseSearchOverride;
  final ValueChanged<String> onBibleLanguageChanged;
  final ValueChanged<String> onBibleVersionChanged;
  final ValueChanged<String>? onTtsGenderChanged;
  final void Function({
    required int bookNr,
    required int chapter,
    required List<int> verseNumbers,
    required String formattedReference,
    required String combinedText,
  })
  onShareSelectedVerses;

  const BibleReaderTab({
    super.key,
    required this.generator,
    required this.uiLang,
    required this.bibleLang,
    required this.bibleVersionsMap,
    required this.selectedVersionName,
    required this.ttsService,
    required this.ttsGender,
    required this.ttsSpeedMultiplier,
    required this.onBibleLanguageChanged,
    required this.onBibleVersionChanged,
    required this.onShareSelectedVerses,
    this.onTtsGenderChanged,
    this.colorBlindUiEnabled = false,
    this.sermonModeEnabled = false,
    this.onSermonModeChanged,
    this.voiceInputAvailable = false,
    this.voiceVerseService,
    this.geminiHandoffService = const GeminiHandoffService(),
    this.highlightService = const BibleHighlightService(),
    this.offlineCache = const OfflineBibleCache(),
    this.chapterFetcherOverride,
    this.verseSearchOverride,
  });

  @override
  State<BibleReaderTab> createState() => BibleReaderTabState();
}

class BibleReaderTabState extends State<BibleReaderTab> {
  static const List<Map<String, String>> _bibleLanguages = [
    {'code': 'pt', 'label': 'Português'},
    {'code': 'en', 'label': 'English'},
    {'code': 'es', 'label': 'Español'},
  ];

  static const List<VerseFontFamily> _readingFontFamilies = [
    VerseFontFamily.atkinsonHyperlegible,
    VerseFontFamily.sans,
    VerseFontFamily.lora,
    VerseFontFamily.playfairDisplay,
  ];

  static const List<double> _speedOptions = [0.75, 1.0, 1.5];

  static const Color sepiaSurface = Color(0xFFF6EFE0);
  static const Color sepiaOnSurface = Color(0xFF2B2118);
  static const Color sepiaOnSurfaceVariant = Color(0xFF5D4C3A);

  static final RegExp _parenVersionRegExp = RegExp(r'\(([A-Za-z0-9\-]+)\)');
  static final RegExp _trailingZeroRegExp = RegExp(r'0$');

  int _bookNr = 43; // John
  int _chapter = 3;
  Map<int, String> _verses = const <int, String>{};
  List<int> _sortedVerseNums = const <int>[];
  bool _isLoadingChapter = true;
  bool _hasLoadError = false;
  bool _isChapterSavedOffline = false;
  int _loadSeq = 0;

  final Set<int> _selectedVerses = <int>{};
  int? _focusedVerse;
  Map<String, BibleHighlightColor> _highlights =
      <String, BibleHighlightColor>{};
  BibleReaderTypography _typography = const BibleReaderTypography();

  bool _isPlayingAudio = false;
  bool _isAudioPaused = false;
  int? _playingVerse;
  int _audioSessionId = 0;
  late double _readerSpeedMultiplier = widget.ttsSpeedMultiplier;

  final ScrollController _scrollController = ScrollController();
  final Map<int, GlobalKey> _verseKeys = <int, GlobalKey>{};
  final Map<int, String> _verseHighlightKeys = <int, String>{};
  // ⚡ Bolt: Scope verse selection, highlight, and TTS-tick rebuilds to affected
  // verse tiles and action bars instead of calling setState on the whole tab.
  final ValueNotifier<int> _verseUiRevision = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    _loadHighlights();
    _loadTypography();
    _loadChapter();
  }

  @override
  void didUpdateWidget(covariant BibleReaderTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final String? oldId = oldWidget.selectedVersionName != null
        ? oldWidget.bibleVersionsMap[oldWidget.selectedVersionName!]
        : null;
    final String? newId = _currentBibleId;
    if (widget.sermonModeEnabled && !oldWidget.sermonModeEnabled) {
      unawaited(_stopChapterAudio());
    }
    if (oldWidget.bibleLang != widget.bibleLang || oldId != newId) {
      _stopChapterAudio();
      _loadChapter();
    }
  }

  @override
  void dispose() {
    _audioSessionId++;
    if (_isPlayingAudio || _isAudioPaused) {
      unawaited(widget.ttsService.stop());
    }
    _scrollController.dispose();
    _verseUiRevision.dispose();
    super.dispose();
  }

  String _t(String key) => widget.generator.getLocaleString(widget.uiLang, key);

  String? get _currentBibleId {
    if (widget.selectedVersionName != null &&
        widget.bibleVersionsMap.containsKey(widget.selectedVersionName)) {
      return widget.bibleVersionsMap[widget.selectedVersionName!];
    }
    if (widget.bibleVersionsMap.isNotEmpty) {
      return widget.bibleVersionsMap.values.first;
    }
    return widget.bibleLang == 'pt'
        ? 'almeida'
        : (widget.bibleLang == 'es' ? 'rvr1960' : 'web');
  }

  String get _currentBookName =>
      getBookNameByNumber(_bookNr, widget.bibleLang) ??
      getBookNameByNumber(_bookNr, 'en') ??
      'John';

  String get _shortVersionLabel {
    final String name = widget.selectedVersionName ?? '';
    if (name.isEmpty) return (_currentBibleId ?? 'WEB').toUpperCase();
    final RegExpMatch? paren = _parenVersionRegExp.firstMatch(name);
    if (paren != null) return paren.group(1)!;
    final String firstToken = name.split(' ').first;
    return firstToken.length <= 8
        ? firstToken.toUpperCase()
        : firstToken.substring(0, 8).toUpperCase();
  }

  void _announceToScreenReader(String message) {
    if (!mounted || message.trim().isEmpty) return;
    try {
      final TextDirection dir = Directionality.of(context);
      unawaited(SemanticsService.sendAnnouncement(View.of(context), message, dir));
    } catch (_) {}
  }

  Future<void> _loadHighlights() async {
    final Map<String, BibleHighlightColor> loaded =
        await widget.highlightService.loadHighlights();
    if (!mounted) return;
    setState(() {
      _highlights = loaded;
    });
  }

  Future<void> _loadTypography() async {
    final BibleReaderTypography loaded =
        await widget.highlightService.loadTypography();
    if (!mounted) return;
    setState(() {
      _typography = loaded;
    });
    if (loaded.ttsGender != widget.ttsGender) {
      widget.onTtsGenderChanged?.call(loaded.ttsGender);
    }
  }

  String get _activeVoiceGender => _typography.ttsGender;

  void _setVoiceGender(String nextGender) {
    final String normalized = nextGender == 'Male' ? 'Male' : 'Female';
    if (normalized == _typography.ttsGender) return;
    _updateTypography(_typography.copyWith(ttsGender: normalized));
    widget.onTtsGenderChanged?.call(normalized);
    if (_isPlayingAudio && _playingVerse != null && _sortedVerseNums.isNotEmpty) {
      final int curIdx = _sortedVerseNums.indexOf(_playingVerse!);
      unawaited(_startPlaybackFromIndex(curIdx >= 0 ? curIdx : 0));
    }
  }

  void _updateTypography(BibleReaderTypography next) {
    setState(() => _typography = next);
    unawaited(widget.highlightService.saveTypography(next));
  }

  Future<void> _loadChapter({int? focusVerse}) async {
    final int seq = ++_loadSeq;
    final String bibleId = _currentBibleId ?? 'web';
    final int bookNr = _bookNr;
    final int chapter = _chapter;
    setState(() {
      _isLoadingChapter = true;
      _hasLoadError = false;
      _selectedVerses.clear();
      _focusedVerse = focusVerse;
    });

    // ⚡ Bolt: Probe offline cache concurrently with the chapter fetch so
    // path_provider + stat latency never delays the network request.
    final Future<bool> savedOfflineFuture = widget.offlineCache.hasChapter(
      bibleId: bibleId,
      bookNr: bookNr,
      chapter: chapter,
    );

    final Future<Map<int, String>?> versesFuture =
        widget.chapterFetcherOverride != null
        ? widget.chapterFetcherOverride!(
            bibleId: bibleId,
            bookNr: bookNr,
            chapter: chapter,
            lang: widget.bibleLang,
          )
        : GetBibleAPI.getChapterVerses(
            bibleId: bibleId,
            bookNr: bookNr,
            chapter: chapter,
            lang: widget.bibleLang,
          );

    Map<int, String>? verses = await versesFuture;
    final bool savedOffline = await savedOfflineFuture;

    // Offline fallback: if network failed, load from disk-persisted offline cache.
    if ((verses == null || verses.isEmpty) && savedOffline) {
      verses = await widget.offlineCache.loadChapter(
        bibleId: bibleId,
        bookNr: bookNr,
        chapter: chapter,
      );
    }

    if (!mounted || seq != _loadSeq) return;

    if (verses == null || verses.isEmpty) {
      _verseKeys.clear();
      _verseHighlightKeys.clear();
      setState(() {
        _isLoadingChapter = false;
        _hasLoadError = true;
        _isChapterSavedOffline = savedOffline;
        _verses = const <int, String>{};
        _sortedVerseNums = const <int>[];
      });
      return;
    }

    _verseKeys.clear();
    _verseHighlightKeys.clear();
    // ⚡ Bolt: Sort verse keys and precompute highlight keys once per chapter load
    // instead of sorting/formatting on every verse tap, TTS tick, and scroll build.
    final List<int> sortedKeys = List<int>.unmodifiable(
      verses.keys.toList()..sort(),
    );
    for (final int v in sortedKeys) {
      _verseKeys[v] = GlobalKey();
      _verseHighlightKeys[v] = BibleHighlightService.makeKey(
        bookNr: bookNr,
        chapter: chapter,
        verse: v,
      );
    }

    setState(() {
      _verses = verses!;
      _sortedVerseNums = sortedKeys;
      _isLoadingChapter = false;
      _hasLoadError = false;
      _isChapterSavedOffline = savedOffline;
      _focusedVerse = (focusVerse != null && verses.containsKey(focusVerse))
          ? focusVerse
          : sortedKeys.first;
      if (focusVerse != null && verses.containsKey(focusVerse)) {
        _selectedVerses.add(focusVerse);
      }
    });

    if (focusVerse != null && verses.containsKey(focusVerse)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToVerse(focusVerse);
      });
    } else if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  Future<void> _toggleSaveChapterOffline() async {
    if (_verses.isEmpty) return;
    final String bibleId = _currentBibleId ?? 'web';
    if (_isChapterSavedOffline) {
      await widget.offlineCache.removeChapter(
        bibleId: bibleId,
        bookNr: _bookNr,
        chapter: _chapter,
      );
      if (!mounted) return;
      setState(() => _isChapterSavedOffline = false);
      final String msg = _t('bible_removed_offline_msg');
      _announceToScreenReader(msg);
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } else {
      final bool saved = await widget.offlineCache.saveChapter(
        bibleId: bibleId,
        bookNr: _bookNr,
        chapter: _chapter,
        verses: _verses,
      );
      if (!mounted || !saved) return;
      setState(() => _isChapterSavedOffline = true);
      final String msg = _t('bible_saved_offline_msg');
      _announceToScreenReader(msg);
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  void _scrollToVerse(int verseNum, {bool isAutoScroll = false}) {
    if (isAutoScroll && _typography.reduceAutoScroll) return;
    final BuildContext? ctx = _verseKeys[verseNum]?.currentContext;
    if (ctx == null || !mounted) return;
    Scrollable.ensureVisible(
      ctx,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      alignment: 0.22,
    );
  }

  void _navigateTo(int bookNr, int chapter, {int? focusVerse}) {
    _stopChapterAudio();
    setState(() {
      _bookNr = bookNr.clamp(1, 66);
      final int maxCh = bookChapterVerseCounts[_bookNr]?.length ?? 1;
      _chapter = chapter.clamp(1, maxCh);
    });
    _loadChapter(focusVerse: focusVerse);
  }

  ({int bookNr, int chapter})? get _previousChapterTarget {
    if (_chapter > 1) {
      return (bookNr: _bookNr, chapter: _chapter - 1);
    }
    if (_bookNr > 1) {
      final int prevBook = _bookNr - 1;
      final int lastCh = bookChapterVerseCounts[prevBook]?.length ?? 1;
      return (bookNr: prevBook, chapter: lastCh);
    }
    return null;
  }

  ({int bookNr, int chapter})? get _nextChapterTarget {
    final int maxCh = bookChapterVerseCounts[_bookNr]?.length ?? 1;
    if (_chapter < maxCh) {
      return (bookNr: _bookNr, chapter: _chapter + 1);
    }
    if (_bookNr < 66) {
      return (bookNr: _bookNr + 1, chapter: 1);
    }
    return null;
  }

  String _formatVerseSelectionReference(List<int> sortedVerses) {
    if (sortedVerses.isEmpty) return '$_currentBookName $_chapter';
    final List<String> segments = <String>[];
    int rangeStart = sortedVerses.first;
    int prev = sortedVerses.first;
    for (int i = 1; i < sortedVerses.length; i++) {
      final int current = sortedVerses[i];
      if (current == prev + 1) {
        prev = current;
      } else {
        segments.add(
          rangeStart == prev ? '$rangeStart' : '$rangeStart-$prev',
        );
        rangeStart = current;
        prev = current;
      }
    }
    segments.add(rangeStart == prev ? '$rangeStart' : '$rangeStart-$prev');
    return '$_currentBookName $_chapter:${segments.join(', ')}';
  }

  String _combineSelectedVerseText(List<int> sortedVerses) {
    final List<String> parts = <String>[];
    for (final int v in sortedVerses) {
      final String? text = _verses[v]?.trim();
      if (text != null && text.isNotEmpty) {
        parts.add(text);
      }
    }
    return parts.join(' ');
  }

  void _toggleVerseSelection(int verseNum) {
    if (!widget.sermonModeEnabled) {
      HapticFeedback.selectionClick();
    }
    _focusedVerse = verseNum;
    if (_selectedVerses.contains(verseNum)) {
      _selectedVerses.remove(verseNum);
    } else {
      _selectedVerses.add(verseNum);
    }
    _verseUiRevision.value++;
    if (_selectedVerses.isEmpty) {
      _announceToScreenReader(_t('bible_selection_cleared_announced'));
    } else {
      _announceToScreenReader(
        _t('bible_selection_announced')
            .replaceAll('{count}', '${_selectedVerses.length}'),
      );
    }
  }

  void _clearSelection() {
    if (_selectedVerses.isEmpty) return;
    _selectedVerses.clear();
    _verseUiRevision.value++;
    _announceToScreenReader(_t('bible_selection_cleared_announced'));
  }

  void _moveFocusedVerse(int delta) {
    if (_sortedVerseNums.isEmpty) return;
    final int currentIdx =
        _focusedVerse != null ? _sortedVerseNums.indexOf(_focusedVerse!) : -1;
    final int nextIdx =
        (currentIdx < 0 ? 0 : currentIdx + delta).clamp(0, _sortedVerseNums.length - 1);
    final int nextVerse = _sortedVerseNums[nextIdx];
    _focusedVerse = nextVerse;
    _verseUiRevision.value++;
    _scrollToVerse(nextVerse);
  }

  void _applyHighlightToSelection(BibleHighlightColor? color) {
    if (_selectedVerses.isEmpty) return;
    if (!widget.sermonModeEnabled) {
      HapticFeedback.lightImpact();
    }
    final Map<String, BibleHighlightColor> next =
        Map<String, BibleHighlightColor>.from(_highlights);
    for (final int v in _selectedVerses) {
      final String key = BibleHighlightService.makeKey(
        bookNr: _bookNr,
        chapter: _chapter,
        verse: v,
      );
      if (color == null) {
        next.remove(key);
      } else {
        next[key] = color;
      }
    }
    _highlights = next;
    _verseUiRevision.value++;
    unawaited(widget.highlightService.saveHighlights(next));
  }

  bool get _anySelectedVerseHighlighted {
    for (final int v in _selectedVerses) {
      final String key = BibleHighlightService.makeKey(
        bookNr: _bookNr,
        chapter: _chapter,
        verse: v,
      );
      if (_highlights.containsKey(key)) return true;
    }
    return false;
  }

  BibleHighlightColor? get _uniformSelectionHighlight {
    if (_selectedVerses.isEmpty) return null;
    BibleHighlightColor? shared;
    for (final int v in _selectedVerses) {
      final String key = BibleHighlightService.makeKey(
        bookNr: _bookNr,
        chapter: _chapter,
        verse: v,
      );
      final BibleHighlightColor? c = _highlights[key];
      if (c == null) return null;
      if (shared == null) {
        shared = c;
      } else if (shared != c) {
        return null;
      }
    }
    return shared;
  }

  void _copySelectedVerses() {
    if (_selectedVerses.isEmpty) return;
    final List<int> sorted = _selectedVerses.toList()..sort();
    final String ref = _formatVerseSelectionReference(sorted);
    final String body = _combineSelectedVerseText(sorted);
    final String formatted = '$body\n— $ref ($_shortVersionLabel)';
    if (!widget.sermonModeEnabled) {
      HapticFeedback.lightImpact();
    }
    Clipboard.setData(ClipboardData(text: formatted));
    _selectedVerses.clear();
    _verseUiRevision.value++;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_t('bible_copied_msg'))),
    );
  }

  void _shareSelectedVerses() {
    if (_selectedVerses.isEmpty) return;
    _stopChapterAudio();
    final List<int> sorted = _selectedVerses.toList()..sort();
    final String ref = _formatVerseSelectionReference(sorted);
    final String body = _combineSelectedVerseText(sorted);
    _selectedVerses.clear();
    _verseUiRevision.value++;
    widget.onShareSelectedVerses(
      bookNr: _bookNr,
      chapter: _chapter,
      verseNumbers: sorted,
      formattedReference: ref,
      combinedText: body,
    );
  }

  Future<void> _showPlainLanguageSummarySheet() async {
    if (_selectedVerses.isEmpty) return;
    final List<int> sorted = _selectedVerses.toList()..sort();
    final String ref = _formatVerseSelectionReference(sorted);
    final String body = _combineSelectedVerseText(sorted);
    final String prompt = widget.geminiHandoffService.buildPrompt(
      lang: widget.uiLang,
      verse: body,
      reference: ref,
      aspectRatio: '1:1',
      task: GeminiHandoffTask.plainLanguageSummary,
    );

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        final ColorScheme colors = Theme.of(sheetContext).colorScheme;
        final TextTheme textTheme = Theme.of(sheetContext).textTheme;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _t('bible_plain_summary_title'),
                style: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                ref,
                style: textTheme.labelLarge?.copyWith(
                  color: colors.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _t('bible_plain_summary_hint'),
                style: textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('bible_plain_summary_copy_button'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 48),
                      ),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: prompt));
                        Navigator.of(sheetContext).pop();
                        ScaffoldMessenger.of(context).clearSnackBars();
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(_t('copy_success_msg'))),
                        );
                      },
                      icon: const ExcludeSemantics(
                        child: Icon(Icons.copy_rounded, size: 18),
                      ),
                      label: Text(_t('bible_plain_summary_copy_btn')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('bible_plain_summary_open_button'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                      ),
                      onPressed: () async {
                        Navigator.of(sheetContext).pop();
                        await widget.geminiHandoffService.copyAndOpenGemini(
                          prompt: prompt,
                        );
                      },
                      icon: const ExcludeSemantics(
                        child: Icon(Icons.auto_awesome, size: 18),
                      ),
                      label: Text(_t('bible_plain_summary_share_btn')),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _startVoiceNavigation() async {
    final VoiceVerseService? voice = widget.voiceVerseService;
    if (voice == null) return;
    if (widget.sermonModeEnabled) {
      final String msg = _t('sermon_mode_blocked_msg');
      _announceToScreenReader(msg);
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      return;
    }
    _stopChapterAudio();
    final String locale = TtsService.resolveTargetLocale(
      _ttsLangForBibleLang(),
    );
    final List<String> candidates = await voice.listenForVerseCandidates(
      locale: locale,
      prompt: _t('bible_voice_nav_prompt'),
    );
    if (!mounted || candidates.isEmpty) return;
    final String best = VoiceVerseService.selectBestCandidate(
      candidates,
      lang: widget.bibleLang,
    );
    final ({int bookNr, int chapter, int? verse})? target =
        GetBibleAPI.parseReferenceForNavigation(best, lang: widget.bibleLang);
    if (target != null) {
      _navigateTo(target.bookNr, target.chapter, focusVerse: target.verse);
    } else {
      final String msg = _t('bible_voice_nav_not_found');
      _announceToScreenReader(msg);
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  String _ttsLangForBibleLang() {
    if (widget.bibleLang == 'en') return 'en';
    if (widget.bibleLang == 'es') return 'es';
    return 'pt-BR';
  }

  Future<void> _startPlaybackFromIndex(
    int startIndex, {
    bool announceChapterHeader = false,
  }) async {
    if (_sortedVerseNums.isEmpty) return;
    final List<int> sortedVerseNums = _sortedVerseNums;
    final int clampedIdx = startIndex.clamp(0, sortedVerseNums.length - 1);
    final int session = ++_audioSessionId;
    final String ttsLang = _ttsLangForBibleLang();
    final double rate =
        TtsService.documentarySpeechRate * _readerSpeedMultiplier;

    setState(() {
      _isPlayingAudio = true;
      _isAudioPaused = false;
      _playingVerse = sortedVerseNums[clampedIdx];
      _focusedVerse = sortedVerseNums[clampedIdx];
    });

    await widget.ttsService.stop();
    if (!mounted || session != _audioSessionId) return;

    bool voiceConfigured = false;
    if (announceChapterHeader && clampedIdx == 0) {
      final String spokenHeader = TtsService.formatSpokenReference(
        '$_currentBookName $_chapter',
        ttsLang,
      );
      final bool ok = await widget.ttsService.speakUtterance(
        text: spokenHeader,
        lang: ttsLang,
        gender: _activeVoiceGender,
        speechRate: rate,
        configureVoice: true,
      );
      voiceConfigured = true;
      if (!mounted || session != _audioSessionId || !ok) {
        if (mounted && session == _audioSessionId && !_isAudioPaused) {
          setState(() {
            _isPlayingAudio = false;
            _playingVerse = null;
          });
        }
        return;
      }
    }

    for (int i = clampedIdx; i < sortedVerseNums.length; i++) {
      if (!mounted || session != _audioSessionId) return;
      final int vNum = sortedVerseNums[i];
      final String? text = _verses[vNum];
      if (text == null || text.trim().isEmpty) continue;

      _playingVerse = vNum;
      _focusedVerse = vNum;
      _verseUiRevision.value++;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && session == _audioSessionId) {
          _scrollToVerse(vNum, isAutoScroll: true);
        }
      });

      final bool completed = await widget.ttsService.speakUtterance(
        text: text,
        lang: ttsLang,
        gender: _activeVoiceGender,
        speechRate: rate,
        configureVoice: !voiceConfigured,
      );
      voiceConfigured = true;
      if (!completed || !mounted || session != _audioSessionId) {
        break;
      }
    }

    if (mounted && session == _audioSessionId && !_isAudioPaused) {
      setState(() {
        _isPlayingAudio = false;
        _playingVerse = null;
      });
    }
  }

  Future<void> _toggleChapterAudio() async {
    if (widget.sermonModeEnabled) {
      await _stopChapterAudio();
      if (!mounted) return;
      final String msg = _t('sermon_mode_blocked_msg');
      _announceToScreenReader(msg);
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      return;
    }
    if (_isPlayingAudio) {
      await _pauseChapterAudio();
      return;
    }
    if (_isAudioPaused && _playingVerse != null) {
      await _resumeChapterAudio();
      return;
    }
    if (_sortedVerseNums.isEmpty) return;

    int startIndex = 0;
    if (_selectedVerses.isNotEmpty) {
      final int firstSelected = (_selectedVerses.toList()..sort()).first;
      final int found = _sortedVerseNums.indexOf(firstSelected);
      if (found >= 0) startIndex = found;
    }
    await _startPlaybackFromIndex(
      startIndex,
      announceChapterHeader: startIndex == 0,
    );
  }

  Future<void> _pauseChapterAudio() async {
    if (!_isPlayingAudio) return;
    _audioSessionId++;
    setState(() {
      _isPlayingAudio = false;
      _isAudioPaused = true;
    });
    await widget.ttsService.stop();
  }

  Future<void> _resumeChapterAudio() async {
    if (!_isAudioPaused || _playingVerse == null || _sortedVerseNums.isEmpty) {
      return;
    }
    final int idx = _sortedVerseNums.indexOf(_playingVerse!);
    await _startPlaybackFromIndex(idx >= 0 ? idx : 0);
  }

  Future<void> _skipAudioVerse(int delta) async {
    if (_sortedVerseNums.isEmpty || _playingVerse == null) return;
    final int currentIdx = _sortedVerseNums.indexOf(_playingVerse!);
    final int nextIdx =
        (currentIdx < 0 ? 0 : currentIdx + delta).clamp(0, _sortedVerseNums.length - 1);
    if (_isAudioPaused) {
      setState(() {
        _playingVerse = _sortedVerseNums[nextIdx];
        _focusedVerse = _sortedVerseNums[nextIdx];
      });
      _verseUiRevision.value++;
      _scrollToVerse(_sortedVerseNums[nextIdx]);
    } else {
      await _startPlaybackFromIndex(nextIdx);
    }
  }

  Future<void> _cycleAudioSpeed() async {
    final int idx = _speedOptions.indexWhere(
      (double s) => (s - _readerSpeedMultiplier).abs() < 0.01,
    );
    final double nextSpeed = _speedOptions[(idx + 1) % _speedOptions.length];
    setState(() => _readerSpeedMultiplier = nextSpeed);
    if (_isPlayingAudio && _playingVerse != null && _sortedVerseNums.isNotEmpty) {
      final int curIdx = _sortedVerseNums.indexOf(_playingVerse!);
      await _startPlaybackFromIndex(curIdx >= 0 ? curIdx : 0);
    }
  }

  Future<void> _stopChapterAudio() async {
    _audioSessionId++;
    if (_isPlayingAudio || _isAudioPaused || _playingVerse != null) {
      setState(() {
        _isPlayingAudio = false;
        _isAudioPaused = false;
        _playingVerse = null;
      });
    }
    await widget.ttsService.stop();
  }

  Future<void> _showBookChapterSheet() async {
    final List<String> canonicalBooks = getCanonicalBooks(widget.bibleLang);
    final TextEditingController filterController = TextEditingController();
    final FocusNode filterFocusNode = FocusNode();
    int? pickingChaptersForBookNr;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setSheetState) {
            final ColorScheme colors = Theme.of(ctx).colorScheme;
            final TextTheme textTheme = Theme.of(ctx).textTheme;

            if (pickingChaptersForBookNr != null) {
              final int chosenBook = pickingChaptersForBookNr!;
              final String chosenName =
                  getBookNameByNumber(chosenBook, widget.bibleLang) ?? '';
              final int chapterCount =
                  bookChapterVerseCounts[chosenBook]?.length ?? 1;

              return DraggableScrollableSheet(
                initialChildSize: 0.72,
                minChildSize: 0.45,
                maxChildSize: 0.92,
                expand: false,
                builder: (_, ScrollController scrollCtrl) {
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            IconButton(
                              constraints: const BoxConstraints(
                                minWidth: 48,
                                minHeight: 48,
                              ),
                              icon: const Icon(Icons.arrow_back),
                              tooltip: _t('step_back_btn'),
                              onPressed: () {
                                setSheetState(
                                  () => pickingChaptersForBookNr = null,
                                );
                              },
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    chosenName,
                                    style: textTheme.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    _t('bible_choose_chapter'),
                                    style: textTheme.bodySmall?.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Expanded(
                          child: GridView.builder(
                            controller: scrollCtrl,
                            gridDelegate:
                                const SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: 64,
                                  mainAxisSpacing: 8,
                                  crossAxisSpacing: 8,
                                ),
                            itemCount: chapterCount,
                            itemBuilder: (_, int index) {
                              final int ch = index + 1;
                              final bool isCurrent =
                                  chosenBook == _bookNr && ch == _chapter;
                              return Semantics(
                                button: true,
                                selected: isCurrent,
                                label: '$chosenName $ch',
                                child: Material(
                                  color: isCurrent
                                      ? colors.primary
                                      : colors.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(12),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: () {
                                      Navigator.of(sheetContext).pop();
                                      _navigateTo(chosenBook, ch);
                                    },
                                    child: Center(
                                      child: ExcludeSemantics(
                                        child: Text(
                                          '$ch',
                                          style: textTheme.titleSmall?.copyWith(
                                            fontWeight: FontWeight.w600,
                                            color: isCurrent
                                                ? colors.onPrimary
                                                : colors.onSurface,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  );
                },
              );
            }

            final String query = filterController.text.trim().toLowerCase();
            final List<MapEntry<int, String>> filtered =
                <MapEntry<int, String>>[];
            for (int i = 0; i < canonicalBooks.length; i++) {
              final String name = canonicalBooks[i];
              if (query.isEmpty || name.toLowerCase().contains(query)) {
                filtered.add(MapEntry<int, String>(i + 1, name));
              }
            }

            void clearFilter() {
              filterController.clear();
              setSheetState(() {});
              filterFocusNode.requestFocus();
            }

            return DraggableScrollableSheet(
              initialChildSize: 0.78,
              minChildSize: 0.45,
              maxChildSize: 0.94,
              expand: false,
              builder: (_, ScrollController scrollCtrl) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: filterController,
                        focusNode: filterFocusNode,
                        maxLength: 60,
                        decoration: InputDecoration(
                          counterText: '',
                          prefixIcon: const ExcludeSemantics(
                            child: Icon(Icons.search),
                          ),
                          labelText: _t('search_book_label'),
                          hintText: _t('search_book_hint'),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          isDense: true,
                          suffixIconConstraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          suffixIcon: query.isNotEmpty
                              ? IconButton(
                                  constraints: const BoxConstraints(
                                    minWidth: 48,
                                    minHeight: 48,
                                  ),
                                  icon: const Icon(Icons.clear),
                                  tooltip: _t('clear_search_tooltip'),
                                  onPressed: clearFilter,
                                )
                              : null,
                        ),
                        onChanged: (_) => setSheetState(() {}),
                      ),
                      const SizedBox(height: 12),
                      if (query.isNotEmpty && filtered.isNotEmpty)
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              _t('book_search_results_count').replaceAll(
                                '{count}',
                                '${filtered.length}',
                              ),
                              style: textTheme.labelMedium?.copyWith(
                                color: colors.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      Expanded(
                        child: filtered.isEmpty
                            ? Semantics(
                                liveRegion: true,
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        ExcludeSemantics(
                                          child: Icon(
                                            Icons.search_off_rounded,
                                            size: 40,
                                            color: colors.onSurfaceVariant,
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        Text(
                                          _t('book_search_empty'),
                                          textAlign: TextAlign.center,
                                          style: textTheme.bodyMedium,
                                        ),
                                        if (query.isNotEmpty) ...[
                                          const SizedBox(height: 12),
                                          OutlinedButton.icon(
                                            key: const Key(
                                              'bible_book_filter_clear_button',
                                            ),
                                            style: OutlinedButton.styleFrom(
                                              minimumSize: const Size(0, 48),
                                            ),
                                            onPressed: clearFilter,
                                            icon: const ExcludeSemantics(
                                              child: Icon(
                                                Icons.clear,
                                                size: 18,
                                              ),
                                            ),
                                            label: Text(_t('clear_btn')),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              )
                            : ListView.builder(
                          controller: scrollCtrl,
                          itemCount: filtered.length,
                          itemBuilder: (_, int idx) {
                            final MapEntry<int, String> entry = filtered[idx];
                            final int bookNr = entry.key;
                            final String bookName = entry.value;
                            final int chCount =
                                bookChapterVerseCounts[bookNr]?.length ?? 1;
                            final bool isCurrent = bookNr == _bookNr;
                            final bool showOtHeader =
                                query.isEmpty && idx == 0 && bookNr == 1;
                            final bool showNtHeader =
                                query.isEmpty && bookNr == 40;

                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (showOtHeader)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      4,
                                      4,
                                      4,
                                      6,
                                    ),
                                    child: Text(
                                      _t('bible_old_testament'),
                                      style: textTheme.labelMedium?.copyWith(
                                        color: colors.primary,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                if (showNtHeader)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      4,
                                      14,
                                      4,
                                      6,
                                    ),
                                    child: Text(
                                      _t('bible_new_testament'),
                                      style: textTheme.labelMedium?.copyWith(
                                        color: colors.primary,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ListTile(
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  selected: isCurrent,
                                  selectedTileColor: colors.primaryContainer
                                      .withValues(alpha: 0.45),
                                  title: Text(
                                    bookName,
                                    style: textTheme.bodyLarge?.copyWith(
                                      fontWeight: isCurrent
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                  trailing: Text(
                                    '$chCount',
                                    style: textTheme.bodySmall?.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                  onTap: () {
                                    if (chCount == 1) {
                                      Navigator.of(sheetContext).pop();
                                      _navigateTo(bookNr, 1);
                                    } else {
                                      setSheetState(
                                        () => pickingChaptersForBookNr = bookNr,
                                      );
                                    }
                                  },
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
    filterFocusNode.dispose();
    filterController.dispose();
  }

  Future<void> _showVersionLanguageSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        String activeLang = widget.bibleLang;
        Map<String, String> versionsForLang = Map<String, String>.from(
          widget.bibleVersionsMap,
        );
        String? activeVersionName = widget.selectedVersionName;

        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setSheetState) {
            final ColorScheme colors = Theme.of(ctx).colorScheme;
            final TextTheme textTheme = Theme.of(ctx).textTheme;
            final List<String> versionNames = versionsForLang.keys.toList();

            return DraggableScrollableSheet(
              initialChildSize: 0.62,
              minChildSize: 0.4,
              maxChildSize: 0.88,
              expand: false,
              builder: (_, ScrollController scrollCtrl) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _t('bible_version_sheet_title'),
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        _t('bible_language_section'),
                        style: textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: _bibleLanguages.map((Map<String, String> l) {
                          final String code = l['code']!;
                          final bool selected = code == activeLang;
                          return ChoiceChip(
                            label: Text(l['label']!),
                            selected: selected,
                            onSelected: (bool isSelected) {
                              if (!isSelected || code == activeLang) return;
                              final List<Map<String, String>> builtIn =
                                  GetBibleAPI.getBuiltInVersions(code);
                              setSheetState(() {
                                activeLang = code;
                                versionsForLang = {
                                  for (final Map<String, String> v in builtIn)
                                    v['name']!: v['id']!,
                                };
                                activeVersionName =
                                    versionsForLang.keys.isNotEmpty
                                    ? versionsForLang.keys.first
                                    : null;
                              });
                              widget.onBibleLanguageChanged(code);
                            },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _t('bible_version_section'),
                        style: textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: ListView.builder(
                          controller: scrollCtrl,
                          itemCount: versionNames.length,
                          itemBuilder: (_, int i) {
                            final String name = versionNames[i];
                            final bool isSelected = name == activeVersionName;
                            return ListTile(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                              selected: isSelected,
                              selectedTileColor: colors.primaryContainer
                                  .withValues(alpha: 0.45),
                              title: Text(
                                name,
                                style: textTheme.bodyMedium?.copyWith(
                                  fontWeight: isSelected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                              trailing: isSelected
                                  ? Icon(Icons.check, color: colors.primary)
                                  : null,
                              onTap: () {
                                widget.onBibleVersionChanged(name);
                                Navigator.of(sheetContext).pop();
                              },
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Future<void> _showSearchSheet() async {
    final TextEditingController searchCtrl = TextEditingController();
    final FocusNode searchFocusNode = FocusNode();
    List<BibleSearchResult> results = const <BibleSearchResult>[];
    bool isSearching = false;
    bool hasSearched = false;
    int searchSeq = 0;

    final List<String> quickTopics = widget.bibleLang == 'pt'
        ? const ['amor', 'paz', 'esperança', 'força', 'fé']
        : (widget.bibleLang == 'es'
              ? const ['amor', 'paz', 'esperanza', 'fuerza', 'fe']
              : const ['love', 'peace', 'hope', 'strength', 'faith']);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setSheetState) {
            final ColorScheme colors = Theme.of(ctx).colorScheme;
            final TextTheme textTheme = Theme.of(ctx).textTheme;
            final String query = searchCtrl.text.trim();
            final ({int bookNr, int chapter, int? verse})? directJump =
                query.isNotEmpty
                ? GetBibleAPI.parseReferenceForNavigation(
                    query,
                    lang: widget.bibleLang,
                  )
                : null;

            void clearSearch() {
              searchCtrl.clear();
              setSheetState(() {
                results = const <BibleSearchResult>[];
                hasSearched = false;
                isSearching = false;
              });
              searchFocusNode.requestFocus();
            }

            Future<void> runSearch(String rawQuery) async {
              final String q = rawQuery.trim();
              if (q.length < 2) {
                setSheetState(() {
                  results = const <BibleSearchResult>[];
                  isSearching = false;
                  hasSearched = false;
                });
                return;
              }
              final int seq = ++searchSeq;
              setSheetState(() {
                isSearching = true;
                hasSearched = true;
              });
              final String versionId = _currentBibleId ?? 'web';
              final List<BibleSearchResult> found =
                  widget.verseSearchOverride != null
                  ? await widget.verseSearchOverride!(
                      query: q,
                      versionId: versionId,
                      lang: widget.bibleLang,
                    )
                  : await GetBibleAPI.searchVerses(
                      query: q,
                      versionId: versionId,
                      lang: widget.bibleLang,
                      limit: 15,
                    );
              if (!sheetContext.mounted || seq != searchSeq) return;
              setSheetState(() {
                results = found;
                isSearching = false;
              });
            }

            return DraggableScrollableSheet(
              initialChildSize: 0.78,
              minChildSize: 0.45,
              maxChildSize: 0.94,
              expand: false,
              builder: (_, ScrollController scrollCtrl) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: searchCtrl,
                        focusNode: searchFocusNode,
                        autofocus: true,
                        maxLength: 100,
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          counterText: '',
                          prefixIcon: const ExcludeSemantics(child: Icon(Icons.search)),
                          hintText: _t('bible_search_hint'),
                          helperText: query.isNotEmpty && query.length < 2 && directJump == null
                              ? _t('verse_search_min_chars_hint')
                              : null,
                          helperMaxLines: 2,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                          suffixIconConstraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                          suffixIcon: query.isNotEmpty
                              ? IconButton(
                                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                                  icon: const Icon(Icons.clear),
                                  tooltip: _t('clear_search_tooltip'),
                                  onPressed: clearSearch,
                                )
                              : null,
                        ),
                        onChanged: (_) => setSheetState(() {}),
                        onSubmitted: runSearch,
                      ),
                      const SizedBox(height: 10),
                      if (directJump != null) ...[
                        Card(
                          margin: const EdgeInsets.only(bottom: 10),
                          color: colors.primaryContainer.withValues(alpha: 0.55),
                          child: ListTile(
                            leading: Icon(
                              Icons.menu_book_rounded,
                              color: colors.primary,
                            ),
                            title: Text(
                              _t('bible_go_to_reference').replaceAll(
                                '{ref}',
                                '${getBookNameByNumber(directJump.bookNr, widget.bibleLang) ?? ''} '
                                '${directJump.chapter}'
                                '${directJump.verse != null ? ':${directJump.verse}' : ''}',
                              ),
                              style: textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            trailing: const Icon(Icons.arrow_forward_rounded),
                            onTap: () {
                              Navigator.of(sheetContext).pop();
                              _navigateTo(
                                directJump.bookNr,
                                directJump.chapter,
                                focusVerse: directJump.verse,
                              );
                            },
                          ),
                        ),
                      ],
                      if (!hasSearched) ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: quickTopics.map((String topic) {
                            return ActionChip(
                              label: Text(topic),
                              onPressed: () {
                                searchCtrl.text = topic;
                                searchCtrl.selection =
                                    TextSelection.fromPosition(
                                      TextPosition(offset: topic.length),
                                    );
                                runSearch(topic);
                              },
                            );
                          }).toList(),
                        ),
                      ],
                      if (isSearching)
                        Expanded(
                          child: Semantics(
                            liveRegion: true,
                            child: Center(child: CircularProgressIndicator(semanticsLabel: _t('searching_verses_semantics'))),
                          ),
                        )
                      else if (hasSearched &&
                          results.isEmpty &&
                          directJump == null)
                        Expanded(
                          child: Center(
                            child: Semantics(
                              liveRegion: true,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ExcludeSemantics(child: Icon(Icons.search_off_rounded, size: 36, color: colors.onSurfaceVariant)),
                                  const SizedBox(height: 8),
                                  Text(_t('verse_search_empty'), textAlign: TextAlign.center, style: textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant)),
                                  const SizedBox(height: 12),
                                  OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                                    onPressed: clearSearch,
                                    icon: const ExcludeSemantics(child: Icon(Icons.clear, size: 18)),
                                    label: Text(_t('clear_btn')),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                      else if (results.isNotEmpty) ...[
                        Semantics(
                          liveRegion: true,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              _t('verse_search_results_count').replaceAll('{count}', '${results.length}'),
                              style: textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                        Expanded(
                          child: ListView.separated(
                            controller: scrollCtrl,
                            itemCount: results.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1),
                            itemBuilder: (_, int i) {
                              final BibleSearchResult item = results[i];
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 4,
                                ),
                                title: Text(
                                  item.reference,
                                  style: textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: colors.primary,
                                  ),
                                ),
                                subtitle: Text(
                                  item.text,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodyMedium,
                                ),
                                onTap: () {
                                  Navigator.of(sheetContext).pop();
                                  _navigateTo(
                                    item.bookNumber,
                                    item.chapter,
                                    focusVerse: item.verse,
                                  );
                                },
                              );
                            },
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
    searchFocusNode.dispose();
    searchCtrl.dispose();
  }

  Future<void> _showTypographySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setSheetState) {
            final ColorScheme colors = Theme.of(ctx).colorScheme;
            final TextTheme textTheme = Theme.of(ctx).textTheme;

            void apply(BibleReaderTypography updated) {
              _updateTypography(updated);
              setSheetState(() {});
            }

            final double minFontSize = _typography.dyslexiaFriendly
                ? BibleReaderTypography.minDyslexiaFontSize
                : BibleReaderTypography.minFontSize;
            final double activeFontSize = _typography.effectiveFontSize;
            final String fontSizeLabel = _t('bible_font_size_section');
            void triggerHaptic() {
              if (!widget.sermonModeEnabled) {
                HapticFeedback.selectionClick();
              }
            }

            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            _t('bible_typography_sheet_title'),
                            style: textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      if (!_typography.isDefault)
                        TextButton(
                          key: const Key('bible_reset_typography_button'),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 48),
                          ),
                          onPressed: () {
                            triggerHaptic();
                            apply(const BibleReaderTypography());
                          },
                          child: Text(_t('bible_reset_typography_btn')),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        fontSizeLabel,
                        style: textTheme.labelMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          '${activeFontSize.round()} pt',
                          key: const Key('bible_font_size_readout'),
                          style: textTheme.labelLarge?.copyWith(
                            color: colors.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      IconButton(
                        key: const Key('bible_decrease_font_button'),
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        icon: const Icon(Icons.text_decrease_rounded),
                        tooltip: _t('bible_decrease_font_tooltip'),
                        onPressed: activeFontSize <= minFontSize
                            ? null
                            : () {
                                triggerHaptic();
                                apply(
                                  _typography.copyWith(
                                    fontSize: (activeFontSize - 1.5).clamp(
                                      minFontSize,
                                      BibleReaderTypography.maxFontSize,
                                    ),
                                  ),
                                );
                              },
                      ),
                      Expanded(
                        child: Slider(
                          key: const Key('bible_font_size_slider'),
                          value: activeFontSize,
                          min: minFontSize,
                          max: BibleReaderTypography.maxFontSize,
                          divisions:
                              (BibleReaderTypography.maxFontSize - minFontSize)
                                  .round(),
                          label: '${activeFontSize.round()} pt',
                          semanticFormatterCallback: (double value) =>
                              '$fontSizeLabel: ${value.round()} pt',
                          onChanged: (double value) =>
                              apply(_typography.copyWith(fontSize: value)),
                        ),
                      ),
                      IconButton(
                        key: const Key('bible_increase_font_button'),
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        icon: const Icon(Icons.text_increase_rounded),
                        tooltip: _t('bible_increase_font_tooltip'),
                        onPressed:
                            activeFontSize >= BibleReaderTypography.maxFontSize
                            ? null
                            : () {
                                triggerHaptic();
                                apply(
                                  _typography.copyWith(
                                    fontSize: (activeFontSize + 1.5).clamp(
                                      minFontSize,
                                      BibleReaderTypography.maxFontSize,
                                    ),
                                  ),
                                );
                              },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _t('bible_font_family_section'),
                    style: textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _readingFontFamilies.map((VerseFontFamily family) {
                      final bool selected =
                          _typography.effectiveFontFamily == family;
                      final TextStyle previewStyle = family.baseStyle(
                        textTheme.bodyMedium ?? const TextStyle(),
                      );
                      return ChoiceChip(
                        key: Key('bible_font_${family.name}'),
                        label: Text(
                          _t(family.localeKey),
                          style: previewStyle.copyWith(
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                        selected: selected,
                        onSelected: (bool isSelected) {
                          if (!isSelected) return;
                          apply(
                            _typography.copyWith(
                              fontFamily: family,
                              dyslexiaFriendly:
                                  family == VerseFontFamily.atkinsonHyperlegible
                                      ? _typography.dyslexiaFriendly
                                      : false,
                            ),
                          );
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    _t('bible_theme_section'),
                    style: textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: BibleReadingTheme.values.map((
                      BibleReadingTheme mode,
                    ) {
                      final bool selected = _typography.readingTheme == mode;
                      return ChoiceChip(
                        key: Key('bible_theme_${mode.id}'),
                        label: Text(_t(mode.localeKey)),
                        selected: selected,
                        onSelected: (bool isSelected) {
                          if (!isSelected) return;
                          apply(_typography.copyWith(readingTheme: mode));
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    _t('gender_label'),
                    style: textTheme.labelMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        key: const Key('bible_voice_female_chip'),
                        avatar: const ExcludeSemantics(
                          child: Icon(Icons.record_voice_over_outlined, size: 16),
                        ),
                        label: Text(_t('gender_female')),
                        selected: _activeVoiceGender == 'Female',
                        onSelected: (bool isSelected) {
                          if (!isSelected) return;
                          _setVoiceGender('Female');
                          setSheetState(() {});
                        },
                      ),
                      ChoiceChip(
                        key: const Key('bible_voice_male_chip'),
                        avatar: const ExcludeSemantics(
                          child: Icon(Icons.record_voice_over, size: 16),
                        ),
                        label: Text(_t('gender_male')),
                        selected: _activeVoiceGender == 'Male',
                        onSelected: (bool isSelected) {
                          if (!isSelected) return;
                          _setVoiceGender('Male');
                          setSheetState(() {});
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    key: const Key('bible_dyslexia_mode_switch'),
                    contentPadding: EdgeInsets.zero,
                    secondary: ExcludeSemantics(
                      child: Icon(
                        Icons.auto_stories_outlined,
                        color: _typography.dyslexiaFriendly
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    title: Text(
                      _t('bible_dyslexia_mode_label'),
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      _t('bible_dyslexia_mode_desc'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    value: _typography.dyslexiaFriendly,
                    onChanged: (bool enabled) {
                      apply(
                        _typography.copyWith(
                          dyslexiaFriendly: enabled,
                          fontFamily: enabled
                              ? VerseFontFamily.atkinsonHyperlegible
                              : _typography.fontFamily,
                          fontSize: enabled &&
                                  _typography.fontSize <
                                      BibleReaderTypography.minDyslexiaFontSize
                              ? BibleReaderTypography.minDyslexiaFontSize
                              : _typography.fontSize,
                        ),
                      );
                    },
                  ),
                  SwitchListTile(
                    key: const Key('bible_reading_ruler_switch'),
                    contentPadding: EdgeInsets.zero,
                    secondary: ExcludeSemantics(
                      child: Icon(
                        Icons.center_focus_strong_outlined,
                        color: _typography.readingRulerEnabled
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    title: Text(
                      _t('bible_reading_ruler_label'),
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      _t('bible_reading_ruler_desc'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    value: _typography.readingRulerEnabled,
                    onChanged: (bool enabled) =>
                        apply(_typography.copyWith(readingRulerEnabled: enabled)),
                  ),
                  SwitchListTile(
                    key: const Key('bible_reduce_autoscroll_switch'),
                    contentPadding: EdgeInsets.zero,
                    secondary: ExcludeSemantics(
                      child: Icon(
                        Icons.motion_photos_off_outlined,
                        color: _typography.reduceAutoScroll
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    title: Text(
                      _t('bible_reduce_autoscroll_label'),
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    subtitle: Text(
                      _t('bible_reduce_autoscroll_desc'),
                      style: textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    value: _typography.reduceAutoScroll,
                    onChanged: (bool enabled) =>
                        apply(_typography.copyWith(reduceAutoScroll: enabled)),
                  ),
                  if (widget.onSermonModeChanged != null)
                    SwitchListTile(
                      key: const Key('bible_sermon_mode_switch'),
                      contentPadding: EdgeInsets.zero,
                      secondary: ExcludeSemantics(
                        child: Icon(
                          widget.sermonModeEnabled
                              ? Icons.volume_off_rounded
                              : Icons.church_outlined,
                          color: widget.sermonModeEnabled
                              ? colors.primary
                              : colors.onSurfaceVariant,
                        ),
                      ),
                      title: Text(
                        _t('sermon_mode_label'),
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        _t('sermon_mode_desc'),
                        style: textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      value: widget.sermonModeEnabled,
                      onChanged: (bool enabled) {
                        widget.onSermonModeChanged?.call(enabled);
                        setSheetState(() {});
                      },
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildTopReaderBar(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final bool isSepia = _typography.readingTheme == BibleReadingTheme.sepia;
    final Color barBg = isSepia ? sepiaSurface : colors.surface;
    final Color barFg = isSepia ? sepiaOnSurface : colors.onSurface;

    final Widget bookChapterButton = Semantics(
      button: true,
      label: '${_t('bible_select_book_chapter')}: $_currentBookName $_chapter',
      child: Tooltip(
        message: _t('bible_select_book_chapter'),
        child: Material(
          color: isSepia
              ? const Color(0xFFEBE0CC)
              : colors.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(24),
          child: InkWell(
            key: const Key('bible_book_chapter_button'),
            borderRadius: BorderRadius.circular(24),
            onTap: _showBookChapterSheet,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: ExcludeSemantics(
                        child: Text(
                          '$_currentBookName $_chapter',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: barFg,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    ExcludeSemantics(
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 18,
                        color: isSepia
                            ? sepiaOnSurfaceVariant
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final Widget versionButton = Semantics(
      button: true,
      label: '${_t('bible_select_version_lang')}: $_shortVersionLabel',
      child: Tooltip(
        message: _t('bible_select_version_lang'),
        child: Material(
          color: isSepia
              ? const Color(0xFFEBE0CC)
              : colors.surfaceContainerHighest.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(24),
          child: InkWell(
            key: const Key('bible_version_button'),
            borderRadius: BorderRadius.circular(24),
            onTap: _showVersionLanguageSheet,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Center(
                  child: ExcludeSemantics(
                    child: Text(
                      _shortVersionLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colors.primary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final Widget typographyButton = IconButton(
      key: const Key('bible_typography_button'),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      color: barFg,
      icon: const Icon(Icons.text_fields_rounded),
      tooltip: _t('bible_typography_tooltip'),
      onPressed: _showTypographySheet,
    );

    final Widget playButton = IconButton(
      key: const Key('bible_play_audio_button'),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      color: widget.sermonModeEnabled ? colors.onSurfaceVariant : barFg,
      style: (_isPlayingAudio || _isAudioPaused)
          ? IconButton.styleFrom(
              backgroundColor: colors.primaryContainer,
              foregroundColor: colors.onPrimaryContainer,
            )
          : null,
      icon: Icon(
        widget.sermonModeEnabled
            ? Icons.volume_off_rounded
            : (_isPlayingAudio
                  ? Icons.pause_rounded
                  : Icons.play_arrow_rounded),
      ),
      tooltip: _t(
        widget.sermonModeEnabled
            ? 'sermon_mode_blocked_msg'
            : (_isPlayingAudio
                  ? 'bible_pause_audio_tooltip'
                  : (_isAudioPaused
                        ? 'bible_resume_audio_tooltip'
                        : 'bible_play_chapter_tooltip')),
      ),
      onPressed: _verses.isEmpty ? null : _toggleChapterAudio,
    );

    final Widget? voiceButton =
        (widget.voiceInputAvailable && widget.voiceVerseService != null)
        ? IconButton(
            key: const Key('bible_voice_nav_button'),
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            color: barFg,
            icon: const Icon(Icons.mic_none_rounded),
            tooltip: _t('bible_voice_nav_tooltip'),
            onPressed: _startVoiceNavigation,
          )
        : null;

    final Widget searchButton = IconButton(
      key: const Key('bible_search_button'),
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      color: barFg,
      icon: const Icon(Icons.search_rounded),
      tooltip: _t('bible_search_tooltip'),
      onPressed: _showSearchSheet,
    );

    final List<Widget> actionButtons = <Widget>[
      typographyButton,
      playButton,
      ?voiceButton,
      searchButton,
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: barBg,
        border: Border(
          bottom: BorderSide(
            color: colors.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
      ),
      child: LayoutBuilder(
        builder: (BuildContext ctx, BoxConstraints constraints) {
          final double scaledBase = MediaQuery.textScalerOf(ctx).scale(14.0);
          final bool compactWrap =
              constraints.maxWidth < 380 || scaledBase > 20.0;
          if (compactWrap) {
            return Wrap(
              spacing: 4,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: [
                bookChapterButton,
                versionButton,
                Wrap(children: actionButtons),
              ],
            );
          }
          return Row(
            children: [
              Flexible(flex: 3, child: bookChapterButton),
              const SizedBox(width: 6),
              versionButton,
              const Spacer(),
              ...actionButtons,
            ],
          );
        },
      ),
    );
  }

  Widget _buildAudioControlBar(BuildContext context) {
    if ((!_isPlayingAudio && !_isAudioPaused) || _playingVerse == null) {
      return const SizedBox.shrink();
    }
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    // Suppress liveRegion announcements while TalkBack is active so screen
    // reader speech does not interrupt chapter TTS narration on every verse.
    final bool screenReaderActive = MediaQuery.accessibleNavigationOf(context);
    final String speedText = '${_readerSpeedMultiplier.toStringAsFixed(
      _readerSpeedMultiplier % 1 == 0 ? 0 : 2,
    ).replaceAll(_trailingZeroRegExp, '')}x';

    final int currentPlayIdx = _sortedVerseNums.indexOf(_playingVerse!);
    final bool canPrev = currentPlayIdx > 0;
    final bool canNext =
        currentPlayIdx >= 0 && currentPlayIdx < _sortedVerseNums.length - 1;

    return Container(
      key: const Key('bible_audio_control_bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      color: colors.primaryContainer.withValues(alpha: 0.75),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        spacing: 2,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                key: const Key('bible_audio_prev_button'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.skip_previous_rounded),
                tooltip: _t('bible_prev_verse_tooltip'),
                color: colors.onPrimaryContainer,
                onPressed: canPrev ? () => _skipAudioVerse(-1) : null,
              ),
              IconButton(
                key: const Key('bible_audio_pause_resume_button'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: Icon(
                  _isPlayingAudio
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                ),
                tooltip: _t(
                  _isPlayingAudio
                      ? 'bible_pause_audio_tooltip'
                      : 'bible_resume_audio_tooltip',
                ),
                color: colors.onPrimaryContainer,
                onPressed: _isPlayingAudio
                    ? _pauseChapterAudio
                    : _resumeChapterAudio,
              ),
              IconButton(
                key: const Key('bible_audio_next_button'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.skip_next_rounded),
                tooltip: _t('bible_next_verse_tooltip'),
                color: colors.onPrimaryContainer,
                onPressed: canNext ? () => _skipAudioVerse(1) : null,
              ),
            ],
          ),
          Semantics(
            liveRegion: !screenReaderActive,
            child: Text(
              _t('bible_playing_verse').replaceAll('{verse}', '$_playingVerse'),
              style: textTheme.labelLarge?.copyWith(
                color: colors.onPrimaryContainer,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message:
                    '${_t('gender_label')} ${_activeVoiceGender == 'Male' ? _t('gender_male') : _t('gender_female')}',
                child: TextButton(
                  key: const Key('bible_audio_voice_button'),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    foregroundColor: colors.onPrimaryContainer,
                  ),
                  onPressed: () => _setVoiceGender(
                    _activeVoiceGender == 'Male' ? 'Female' : 'Male',
                  ),
                  child: Text(
                    _activeVoiceGender == 'Male'
                        ? _t('gender_male')
                        : _t('gender_female'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              Tooltip(
                message: _t('bible_audio_speed_tooltip'),
                child: TextButton(
                  key: const Key('bible_audio_speed_button'),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    foregroundColor: colors.onPrimaryContainer,
                  ),
                  onPressed: _cycleAudioSpeed,
                  child: Text(
                    speedText,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              IconButton(
                key: const Key('bible_audio_stop_button'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.close_rounded),
                tooltip: _t('bible_stop_chapter_tooltip'),
                color: colors.onPrimaryContainer,
                onPressed: _stopChapterAudio,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSelectionActionBar(BuildContext context) {
    if (_selectedVerses.isEmpty) return const SizedBox.shrink();
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final List<int> sorted = _selectedVerses.toList()..sort();
    final String refLabel = _formatVerseSelectionReference(sorted);
    final BibleHighlightColor? uniformColor = _uniformSelectionHighlight;

    return Material(
      key: const Key('bible_selection_action_bar'),
      elevation: 6,
      color: colors.surfaceContainerHigh,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    refLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  icon: const Icon(Icons.close_rounded, size: 20),
                  tooltip: _t('bible_clear_selection_tooltip'),
                  onPressed: _clearSelection,
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                for (final BibleHighlightColor hColor
                    in BibleHighlightColor.values)
                  Tooltip(
                    message: _t(hColor.localeKey),
                    child: Semantics(
                      button: true,
                      selected: uniformColor == hColor,
                      label: _t(hColor.localeKey),
                      child: InkWell(
                        key: Key('bible_highlight_${hColor.id}'),
                        borderRadius: BorderRadius.circular(24),
                        onTap: () => _applyHighlightToSelection(
                          uniformColor == hColor ? null : hColor,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 4,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Container(
                                  width: 32,
                                  height: 32,
                                  decoration: BoxDecoration(
                                    color: hColor.swatchColor,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: uniformColor == hColor
                                          ? colors.onSurface
                                          : hColor.accentColor,
                                      width: uniformColor == hColor ? 2.5 : 1.2,
                                    ),
                                  ),
                                  child: ExcludeSemantics(
                                    child: Icon(
                                      uniformColor == hColor
                                          ? Icons.check_rounded
                                          : hColor.symbol,
                                      size: 16,
                                      color: Colors.black87,
                                    ),
                                  ),
                                ),
                                if (widget.colorBlindUiEnabled) ...[
                                  const SizedBox(height: 2),
                                  ExcludeSemantics(
                                    child: Text(
                                      _t(hColor.localeKey).split(' ').first,
                                      style: textTheme.labelSmall?.copyWith(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (_anySelectedVerseHighlighted)
                  IconButton(
                    key: const Key('bible_remove_highlight_button'),
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    icon: const Icon(Icons.format_color_reset_outlined),
                    tooltip: _t('bible_remove_highlight_tooltip'),
                    onPressed: () => _applyHighlightToSelection(null),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('bible_plain_summary_button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: _showPlainLanguageSummarySheet,
                    icon: const ExcludeSemantics(
                      child: Icon(Icons.auto_fix_high_rounded, size: 17),
                    ),
                    label: Text(
                      _t('bible_plain_summary_btn'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('bible_copy_verses_button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: _copySelectedVerses,
                    icon: const ExcludeSemantics(
                      child: Icon(Icons.copy_rounded, size: 17),
                    ),
                    label: Text(
                      _t('bible_copy_btn'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('bible_share_verses_button'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: _shareSelectedVerses,
                    icon: const ExcludeSemantics(
                      child: Icon(Icons.share_rounded, size: 17),
                    ),
                    label: Text(
                      _t('bible_share_btn'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChapterBody(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final bool isSepia = _typography.readingTheme == BibleReadingTheme.sepia;
    final Brightness effectiveBrightness =
        isSepia ? Brightness.light : Theme.of(context).brightness;
    final Color textColor = isSepia ? sepiaOnSurface : colors.onSurface;
    final Color mutedColor =
        isSepia ? sepiaOnSurfaceVariant : colors.onSurfaceVariant;

    if (_isLoadingChapter) {
      return Center(
        child: Semantics(
          liveRegion: true,
          child: CircularProgressIndicator(
            semanticsLabel: _t('bible_loading_chapter_semantics'),
          ),
        ),
      );
    }

    if (_hasLoadError || _verses.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: Icon(
                  Icons.cloud_off_rounded,
                  size: 44,
                  color: mutedColor,
                ),
              ),
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: Text(
                  _t('bible_chapter_error'),
                  textAlign: TextAlign.center,
                  style: textTheme.bodyMedium?.copyWith(color: mutedColor),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                onPressed: _loadChapter,
                icon: const ExcludeSemantics(child: Icon(Icons.refresh_rounded)),
                label: Text(_t('bible_retry_btn')),
              ),
            ],
          ),
        ),
      );
    }

    final List<int> sortedVerseNums = _sortedVerseNums;
    final ({int bookNr, int chapter})? prevTarget = _previousChapterTarget;
    final ({int bookNr, int chapter})? nextTarget = _nextChapterTarget;
    final TextStyle readerBaseStyle = _typography.effectiveFontFamily.baseStyle(
      textTheme.bodyLarge ?? const TextStyle(),
    );
    final double verseFontSize = _typography.effectiveFontSize;
    final double verseNumFontSize = (verseFontSize * 0.72).clamp(11.0, 20.0);

    // ⚡ Bolt: Hoist invariant verse styles, decorations, animations flag, and locale strings
    // outside ListView.builder's itemBuilder to avoid per-tile allocations on every selection or TTS tick.
    final bool readingRulerEnabled = _typography.readingRulerEnabled;
    final Duration rulerAnimDuration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);
    final String verseSemanticsTemplate = _t('bible_verse_semantics');
    final String selectedSemanticsLabel = _t('bible_selected_semantics');
    final TextStyle verseBodyStyle = readerBaseStyle.copyWith(
      fontSize: verseFontSize,
      height: _typography.effectiveLineHeight,
      letterSpacing: _typography.effectiveLetterSpacing,
      wordSpacing: _typography.effectiveWordSpacing,
      color: textColor,
    );
    final TextStyle selectedVerseBodyStyle = verseBodyStyle.copyWith(
      decoration: TextDecoration.underline,
      decorationStyle: TextDecorationStyle.dotted,
      decorationColor: colors.primary,
    );
    final TextStyle? defaultVerseNumStyle = textTheme.labelMedium?.copyWith(
      fontSize: verseNumFontSize,
      color: mutedColor,
      fontWeight: FontWeight.w700,
    );
    final TextStyle? activeVerseNumStyle = textTheme.labelMedium?.copyWith(
      fontSize: verseNumFontSize,
      color: colors.primary,
      fontWeight: FontWeight.w700,
    );
    const BorderRadius verseTileRadius = BorderRadius.all(Radius.circular(10));
    final Color playingTileBg = colors.primaryContainer.withValues(alpha: 0.45);
    final Color selectedTileBg = colors.primary.withValues(alpha: 0.10);
    final BoxDecoration playingDecoration = BoxDecoration(
      borderRadius: verseTileRadius,
      border: Border(left: BorderSide(color: colors.primary, width: 3.5)),
    );
    final BoxDecoration selectedDecoration = BoxDecoration(
      borderRadius: verseTileRadius,
      border: Border.all(
        color: colors.primary.withValues(alpha: 0.8),
        width: 1.5,
      ),
    );

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: ListView.builder(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
          itemCount: sortedVerseNums.length + 2,
          itemBuilder: (BuildContext ctx, int index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 18),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Semantics(
                        header: true,
                        label: '$_currentBookName $_chapter',
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ExcludeSemantics(
                              child: Text(
                                _currentBookName,
                                style: textTheme.labelLarge?.copyWith(
                                  color: colors.primary,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.6,
                                ),
                              ),
                            ),
                            const SizedBox(height: 2),
                            ExcludeSemantics(
                              child: Text(
                                '$_chapter',
                                style: textTheme.displaySmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  height: 1.05,
                                  color: textColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    IconButton(
                      key: const Key('bible_save_offline_button'),
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      color: _isChapterSavedOffline
                          ? colors.primary
                          : mutedColor,
                      icon: Icon(
                        _isChapterSavedOffline
                            ? Icons.offline_pin_rounded
                            : Icons.download_for_offline_outlined,
                      ),
                      tooltip: _t(
                        _isChapterSavedOffline
                            ? 'bible_saved_offline_tooltip'
                            : 'bible_save_offline_tooltip',
                      ),
                      onPressed: _toggleSaveChapterOffline,
                    ),
                  ],
                ),
              );
            }

            if (index == sortedVerseNums.length + 1) {
              return Padding(
                padding: const EdgeInsets.only(top: 28, bottom: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (prevTarget != null)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: () =>
                            _navigateTo(prevTarget.bookNr, prevTarget.chapter),
                        icon: const ExcludeSemantics(
                          child: Icon(Icons.chevron_left_rounded),
                        ),
                        label: Text(_t('bible_prev_chapter')),
                      )
                    else
                      const SizedBox.shrink(),
                    if (nextTarget != null)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: () =>
                            _navigateTo(nextTarget.bookNr, nextTarget.chapter),
                        icon: const ExcludeSemantics(
                          child: Icon(Icons.chevron_right_rounded),
                        ),
                        iconAlignment: IconAlignment.end,
                        label: Text(_t('bible_next_chapter')),
                      )
                    else
                      const SizedBox.shrink(),
                  ],
                ),
              );
            }

            final int vNum = sortedVerseNums[index - 1];
            final String text = _verses[vNum] ?? '';
            final String hKey =
                _verseHighlightKeys[vNum] ??
                BibleHighlightService.makeKey(
                  bookNr: _bookNr,
                  chapter: _chapter,
                  verse: vNum,
                );

            return _BibleVerseTileHost(
              key: ValueKey<int>(vNum),
              revision: _verseUiRevision,
              readSlice: () {
                final int? focusV = _playingVerse ?? _focusedVerse;
                final bool isSelected = _selectedVerses.contains(vNum);
                final bool isPlaying =
                    (_isPlayingAudio || _isAudioPaused) && _playingVerse == vNum;
                final bool isRulerActive =
                    !readingRulerEnabled ||
                    focusV == null ||
                    focusV == vNum ||
                    isSelected;
                return (
                  isSelected: isSelected,
                  isPlaying: isPlaying,
                  isRulerActive: isRulerActive,
                  highlight: _highlights[hKey],
                );
              },
              builder: (BuildContext _, _VerseTileSlice slice) {
                final bool isSelected = slice.isSelected;
                final bool isPlaying = slice.isPlaying;
                final bool isRulerActive = slice.isRulerActive;
                final BibleHighlightColor? highlight = slice.highlight;

                Color? tileBg;
                if (highlight != null) {
                  tileBg = highlight.tintForBrightness(effectiveBrightness);
                } else if (isPlaying) {
                  tileBg = playingTileBg;
                } else if (isSelected) {
                  tileBg = selectedTileBg;
                }

                final String versePrefixLabel = verseSemanticsTemplate.replaceAll(
                  '{num}',
                  '$vNum',
                );
                final String semanticLabel;
                if (highlight == null && !isSelected) {
                  semanticLabel = '$versePrefixLabel, $text';
                } else {
                  final List<String> semanticsParts = <String>[
                    versePrefixLabel,
                    if (highlight != null) _t(highlight.localeKey),
                    if (isSelected) selectedSemanticsLabel,
                    text,
                  ];
                  semanticLabel = semanticsParts.join(', ');
                }

                final BoxDecoration? tileDecoration = isPlaying
                    ? playingDecoration
                    : (isSelected
                          ? selectedDecoration
                          : (highlight != null
                                ? BoxDecoration(
                                    borderRadius: verseTileRadius,
                                    border: Border(
                                      left: BorderSide(
                                        color: highlight.accentColor,
                                        width: 3,
                                      ),
                                    ),
                                  )
                                : null));

                final Widget verseTile = Padding(
                  key: readingRulerEnabled ? null : _verseKeys[vNum],
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Semantics(
                    button: true,
                    selected: isSelected,
                    label: semanticLabel,
                    child: Material(
                      color: tileBg ?? Colors.transparent,
                      borderRadius: verseTileRadius,
                      child: InkWell(
                        key: Key('bible_verse_$vNum'),
                        borderRadius: verseTileRadius,
                        onTap: () => _toggleVerseSelection(vNum),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            decoration: tileDecoration,
                            child: ExcludeSemantics(
                              child: Text.rich(
                                textAlign: TextAlign.left,
                                TextSpan(
                                  children: [
                                    if (highlight != null)
                                      WidgetSpan(
                                        alignment: PlaceholderAlignment.middle,
                                        child: Padding(
                                          padding: const EdgeInsets.only(right: 4),
                                          child: Icon(
                                            highlight.symbol,
                                            key: Key(
                                              'bible_verse_${vNum}_highlight_symbol',
                                            ),
                                            size: verseNumFontSize + 1,
                                            color: highlight.accentColor,
                                          ),
                                        ),
                                      ),
                                    TextSpan(
                                      text: '$vNum  ',
                                      style: isPlaying || isSelected
                                          ? activeVerseNumStyle
                                          : defaultVerseNumStyle,
                                    ),
                                    TextSpan(
                                      text: text,
                                      style: isSelected
                                          ? selectedVerseBodyStyle
                                          : verseBodyStyle,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );

                // ⚡ Bolt: Skip AnimatedOpacity (AnimationController + FadeTransition layer) when Reading Ruler is disabled.
                if (!readingRulerEnabled) {
                  return verseTile;
                }
                return AnimatedOpacity(
                  key: _verseKeys[vNum],
                  duration: rulerAnimDuration,
                  opacity: isRulerActive ? 1.0 : 0.35,
                  child: verseTile,
                );
              },
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isSepia = _typography.readingTheme == BibleReadingTheme.sepia;
    final Color surfaceBg =
        isSepia ? sepiaSurface : Theme.of(context).colorScheme.surface;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _moveFocusedVerse(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _moveFocusedVerse(-1),
        const SingleActivator(LogicalKeyboardKey.enter): () {
          if (_focusedVerse != null) _toggleVerseSelection(_focusedVerse!);
        },
        const SingleActivator(LogicalKeyboardKey.space): () {
          if (_focusedVerse != null) _toggleVerseSelection(_focusedVerse!);
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          final target = _previousChapterTarget;
          if (target != null) _navigateTo(target.bookNr, target.chapter);
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          final target = _nextChapterTarget;
          if (target != null) _navigateTo(target.bookNr, target.chapter);
        },
        const SingleActivator(LogicalKeyboardKey.keyP): _toggleChapterAudio,
      },
      child: Focus(
        child: ColoredBox(
          color: surfaceBg,
          child: Column(
            children: [
              _buildTopReaderBar(context),
              ValueListenableBuilder<int>(
                valueListenable: _verseUiRevision,
                builder: (BuildContext context, int _, Widget? _) =>
                    _buildAudioControlBar(context),
              ),
              Expanded(child: _buildChapterBody(context)),
              AnimatedSize(
                // ⚡ Bolt: Use MediaQuery.disableAnimationsOf(context) instead of MediaQuery.of(context)
                // so keyboard viewInsets animations in Creator mode do not rebuild offstage BibleReaderTab.
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                curve: Curves.easeOutCubic,
                child: ValueListenableBuilder<int>(
                  valueListenable: _verseUiRevision,
                  builder: (BuildContext context, int _, Widget? _) =>
                      _buildSelectionActionBar(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

typedef _VerseTileSlice = ({
  bool isSelected,
  bool isPlaying,
  bool isRulerActive,
  BibleHighlightColor? highlight,
});

class _BibleVerseTileHost extends StatefulWidget {
  final ValueListenable<int> revision;
  final _VerseTileSlice Function() readSlice;
  final Widget Function(BuildContext context, _VerseTileSlice slice) builder;

  const _BibleVerseTileHost({
    super.key,
    required this.revision,
    required this.readSlice,
    required this.builder,
  });

  @override
  State<_BibleVerseTileHost> createState() => _BibleVerseTileHostState();
}

class _BibleVerseTileHostState extends State<_BibleVerseTileHost> {
  late _VerseTileSlice _slice;

  @override
  void initState() {
    super.initState();
    _slice = widget.readSlice();
    widget.revision.addListener(_onRevision);
  }

  @override
  void didUpdateWidget(covariant _BibleVerseTileHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) {
      oldWidget.revision.removeListener(_onRevision);
      widget.revision.addListener(_onRevision);
    }
    _slice = widget.readSlice();
  }

  @override
  void dispose() {
    widget.revision.removeListener(_onRevision);
    super.dispose();
  }

  void _onRevision() {
    final _VerseTileSlice next = widget.readSlice();
    if (next != _slice) {
      setState(() => _slice = next);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _slice);
}
