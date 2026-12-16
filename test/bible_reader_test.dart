import 'dart:async';
import 'dart:io';
import 'package:app/getbible_api.dart';
import 'package:app/main.dart';
import 'package:app/services/bible_highlight_service.dart';
import 'package:app/services/color_accessibility.dart';
import 'package:app/services/gemini_handoff_service.dart';
import 'package:app/services/offline_bible_cache.dart';
import 'package:app/services/tts_service.dart';
import 'package:app/services/voice_verse_service.dart';
import 'package:app/widgets/bible_reader_tab.dart';
import 'package:app/widgets/verse_preview_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

class _FakeChapterTtsService extends TtsService {
  final List<String> spokenUtterances = <String>[];
  String? lastGender;
  bool stopped = false;

  @override
  Future<bool> speakUtterance({
    required String text,
    required String lang,
    required String gender,
    double? speechRate,
    bool configureVoice = true,
  }) async {
    spokenUtterances.add(text);
    lastGender = gender;
    return true;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }
}

class _MemoryBibleHighlightService extends BibleHighlightService {
  Map<String, BibleHighlightColor> stored = <String, BibleHighlightColor>{};
  BibleReaderTypography typography = const BibleReaderTypography();

  @override
  Future<Map<String, BibleHighlightColor>> loadHighlights() async {
    return Map<String, BibleHighlightColor>.from(stored);
  }

  @override
  Future<void> saveHighlights(
    Map<String, BibleHighlightColor> highlights,
  ) async {
    stored = Map<String, BibleHighlightColor>.from(highlights);
  }

  @override
  Future<BibleReaderTypography> loadTypography() async => typography;

  @override
  Future<void> saveTypography(BibleReaderTypography value) async {
    typography = value;
  }
}

class _MemoryOfflineBibleCache extends OfflineBibleCache {
  final Map<String, Map<int, String>> _store = <String, Map<int, String>>{};

  String _key(String bibleId, int bookNr, int chapter) =>
      '$bibleId:$bookNr:$chapter';

  @override
  Future<bool> hasChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async => _store.containsKey(_key(bibleId, bookNr, chapter));

  @override
  Future<Map<int, String>?> loadChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async => _store[_key(bibleId, bookNr, chapter)];

  @override
  Future<bool> saveChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
    required Map<int, String> verses,
  }) async {
    _store[_key(bibleId, bookNr, chapter)] = Map<int, String>.from(verses);
    return true;
  }

  @override
  Future<void> removeChapter({
    required String bibleId,
    required int bookNr,
    required int chapter,
  }) async {
    _store.remove(_key(bibleId, bookNr, chapter));
  }
}

class _FakeVoiceNavService extends VoiceVerseService {
  final List<String> candidates;
  const _FakeVoiceNavService(this.candidates) : super(isAndroidOverride: true);

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<String>> listenForVerseCandidates({
    required String locale,
    required String prompt,
  }) async => candidates;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  group('BibleHighlightService', () {
    test('persists highlights by book:chapter:verse across reloads', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'bible_highlights_test_',
      );
      try {
        final BibleHighlightService service = BibleHighlightService(
          directoryProvider: () async => tempDir,
        );

        expect(await service.loadHighlights(), isEmpty);

        final String k1 = BibleHighlightService.makeKey(
          bookNr: 43,
          chapter: 3,
          verse: 16,
        );
        final String k2 = BibleHighlightService.makeKey(
          bookNr: 19,
          chapter: 23,
          verse: 1,
        );

        await service.saveHighlights({
          k1: BibleHighlightColor.yellow,
          k2: BibleHighlightColor.pink,
        });

        final Map<String, BibleHighlightColor> reloaded =
            await service.loadHighlights();
        expect(reloaded[k1], equals(BibleHighlightColor.yellow));
        expect(reloaded[k2], equals(BibleHighlightColor.pink));
        expect(reloaded, hasLength(2));

        // Removing a highlight persists cleanly.
        reloaded.remove(k1);
        await service.saveHighlights(reloaded);
        final Map<String, BibleHighlightColor> afterRemove =
            await service.loadHighlights();
        expect(afterRemove.containsKey(k1), isFalse);
        expect(afterRemove[k2], equals(BibleHighlightColor.pink));
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('persists reader font family and font size across reloads', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'bible_typography_test_',
      );
      try {
        final BibleHighlightService service = BibleHighlightService(
          directoryProvider: () async => tempDir,
        );

        final BibleReaderTypography initial = await service.loadTypography();
        expect(
          initial.fontFamily,
          equals(BibleReaderTypography.defaultFontFamily),
        );
        expect(
          initial.fontSize,
          equals(BibleReaderTypography.defaultFontSize),
        );

        await service.saveTypography(
          const BibleReaderTypography(
            fontFamily: VerseFontFamily.lora,
            fontSize: 22.0,
            dyslexiaFriendly: true,
            readingTheme: BibleReadingTheme.sepia,
            readingRulerEnabled: true,
            reduceAutoScroll: true,
            ttsGender: 'Male',
          ),
        );

        final BibleReaderTypography reloaded = await service.loadTypography();
        expect(reloaded.fontFamily, equals(VerseFontFamily.lora));
        expect(reloaded.effectiveFontFamily, equals(VerseFontFamily.atkinsonHyperlegible));
        expect(reloaded.fontSize, equals(22.0));
        expect(reloaded.dyslexiaFriendly, isTrue);
        expect(reloaded.readingTheme, equals(BibleReadingTheme.sepia));
        expect(reloaded.readingRulerEnabled, isTrue);
        expect(reloaded.reduceAutoScroll, isTrue);
        expect(reloaded.ttsGender, equals('Male'));
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('all highlight tints meet >= 4.5:1 WCAG contrast across Light, Dark, High-Contrast, and Sepia themes', () {
      final List<({String name, Color surface, Color onSurface, Brightness brightness})> themes = [
        (
          name: 'Light',
          surface: const Color(0xFFFEF7FF),
          onSurface: const Color(0xFF1D1B20),
          brightness: Brightness.light,
        ),
        (
          name: 'Dark',
          surface: const Color(0xFF141218),
          onSurface: const Color(0xFFE6E0E9),
          brightness: Brightness.dark,
        ),
        (
          name: 'High-Contrast Light',
          surface: Colors.white,
          onSurface: Colors.black,
          brightness: Brightness.light,
        ),
        (
          name: 'High-Contrast Dark',
          surface: Colors.black,
          onSurface: Colors.white,
          brightness: Brightness.dark,
        ),
        (
          name: 'Sepia',
          surface: BibleReaderTabState.sepiaSurface,
          onSurface: BibleReaderTabState.sepiaOnSurface,
          brightness: Brightness.light,
        ),
      ];

      for (final theme in themes) {
        for (final BibleHighlightColor hColor in BibleHighlightColor.values) {
          final Color tint = hColor.tintForBrightness(theme.brightness);
          final Color composited = Color.alphaBlend(tint, theme.surface);
          final double ratio = VersePreviewCard.computeWcagContrastRatio(
            theme.onSurface.computeLuminance(),
            composited.computeLuminance(),
          );
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: '${hColor.id} on ${theme.name} contrast was $ratio',
          );
          final cvd = ColorAccessibility.worstCaseCvdContrast(
            textColor: theme.onSurface,
            backgroundColor: composited,
          );
          expect(
            cvd.minRatio,
            greaterThanOrEqualTo(4.5),
            reason:
                '${hColor.id} on ${theme.name} worst CVD (${cvd.worstMode}) contrast was ${cvd.minRatio}',
          );
        }
      }
    });

    test('OfflineBibleCache persists and removes chapters on disk', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'offline_bible_test_',
      );
      try {
        final OfflineBibleCache cache = OfflineBibleCache(
          directoryProvider: () async => tempDir,
        );
        expect(
          await cache.hasChapter(bibleId: 'web', bookNr: 19, chapter: 23),
          isFalse,
        );
        final bool saved = await cache.saveChapter(
          bibleId: 'web',
          bookNr: 19,
          chapter: 23,
          verses: const {1: 'Yahweh is my shepherd: I shall lack nothing.'},
        );
        expect(saved, isTrue);
        expect(
          await cache.hasChapter(bibleId: 'web', bookNr: 19, chapter: 23),
          isTrue,
        );
        final Map<int, String>? loaded = await cache.loadChapter(
          bibleId: 'web',
          bookNr: 19,
          chapter: 23,
        );
        expect(loaded?[1], equals('Yahweh is my shepherd: I shall lack nothing.'));
        await cache.removeChapter(bibleId: 'web', bookNr: 19, chapter: 23);
        expect(
          await cache.hasChapter(bibleId: 'web', bookNr: 19, chapter: 23),
          isFalse,
        );
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('GeminiHandoffService builds plain-language summary prompts in EN, ES, PT-BR', () {
      const GeminiHandoffService handoff = GeminiHandoffService();
      final String en = handoff.buildPrompt(
        lang: 'en',
        verse: 'For God so loved the world.',
        reference: 'John 3:16',
        aspectRatio: '1:1',
        task: GeminiHandoffTask.plainLanguageSummary,
      );
      final String pt = handoff.buildPrompt(
        lang: 'pt-BR',
        verse: 'Porque Deus amou o mundo.',
        reference: 'João 3:16',
        aspectRatio: '1:1',
        task: GeminiHandoffTask.plainLanguageSummary,
      );
      final String es = handoff.buildPrompt(
        lang: 'es',
        verse: 'Porque de tal manera amó Dios al mundo.',
        reference: 'Juan 3:16',
        aspectRatio: '1:1',
        task: GeminiHandoffTask.plainLanguageSummary,
      );
      expect(en, contains('plain, easy-to-read'));
      expect(pt, contains('linguagem bem simples'));
      expect(es, contains('lenguaje muy sencillo'));
    });
  });

  group('GetBibleAPI.parseReferenceForNavigation', () {
    test('parses English, Portuguese, and Spanish references', () {
      final en = GetBibleAPI.parseReferenceForNavigation('John 3:16', lang: 'en');
      expect(en, isNotNull);
      expect(en!.bookNr, equals(43));
      expect(en.chapter, equals(3));
      expect(en.verse, equals(16));

      final pt = GetBibleAPI.parseReferenceForNavigation('Salmos 23', lang: 'pt');
      expect(pt, isNotNull);
      expect(pt!.bookNr, equals(19));
      expect(pt.chapter, equals(23));
      expect(pt.verse, isNull);

      final es = GetBibleAPI.parseReferenceForNavigation('Juan 1:1', lang: 'es');
      expect(es, isNotNull);
      expect(es!.bookNr, equals(43));
      expect(es.chapter, equals(1));
      expect(es.verse, equals(1));

      expect(
        GetBibleAPI.parseReferenceForNavigation('John 99:1', lang: 'en'),
        isNull,
      );
      expect(
        GetBibleAPI.parseReferenceForNavigation('peace', lang: 'en'),
        isNull,
      );
    });
  });

  group('BibleReaderTab end-to-end UX', () {
    testWidgets(
      'app opens on Bible tab, supports multi-select highlight, copy, audio play, search, and share handoff',
      (WidgetTester tester) async {
        String? copiedClipboardText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              final Map<dynamic, dynamic> args =
                  call.arguments as Map<dynamic, dynamic>;
              copiedClipboardText = args['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        final _FakeChapterTtsService fakeTts = _FakeChapterTtsService();
        final _MemoryBibleHighlightService highlightService =
            _MemoryBibleHighlightService();

        tester.platformDispatcher.localeTestValue = const Locale('pt', 'BR');
        addTearDown(tester.platformDispatcher.clearLocaleTestValue);

        await tester.runAsync(() async {
          await tester.pumpWidget(
            MyApp(
              ttsService: fakeTts,
              highlightService: highlightService,
              offlineBibleCache: _MemoryOfflineBibleCache(),
              chapterFetcherOverride: ({
                required String bibleId,
                required int bookNr,
                required int chapter,
                required String lang,
              }) async {
                if (bookNr == 43 && chapter == 3) {
                  return const {
                    16: 'Porque Deus amou o mundo de tal maneira que deu o seu Filho unigênito.',
                    17: 'Porque Deus enviou o seu Filho ao mundo não para que condenasse o mundo.',
                    18: 'Quem nele crê não é condenado.',
                  };
                }
                return const {1: 'No princípio era o Verbo.'};
              },
              verseSearchOverride:
                  (String query, String versionId, String lang) async {
                    return const [
                      BibleSearchResult(
                        bookName: 'João',
                        bookNumber: 43,
                        chapter: 1,
                        verse: 1,
                        reference: 'João 1:1',
                        text: 'No princípio era o Verbo.',
                      ),
                    ];
                  },
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });
        await tester.pumpAndSettle();

        // App opens on Tab 0 (Bible tab) with the book icon and loaded chapter verses.
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(find.byKey(const Key('bible_book_chapter_button')), findsOneWidget);
        expect(find.byKey(const Key('bible_version_button')), findsOneWidget);
        expect(find.byKey(const Key('bible_typography_button')), findsOneWidget);
        expect(find.byKey(const Key('bible_play_audio_button')), findsOneWidget);
        expect(find.byKey(const Key('bible_search_button')), findsOneWidget);
        expect(find.byKey(const Key('bible_verse_16')), findsOneWidget);

        // Open Font & Text Size sheet, switch to Lora and increase font size.
        await tester.tap(find.byKey(const Key('bible_typography_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('bible_font_lora')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('bible_increase_font_button')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('bible_voice_male_chip')),
        );
        await tester.tap(find.byKey(const Key('bible_voice_male_chip')));
        await tester.pumpAndSettle();
        expect(highlightService.typography.fontFamily, equals(VerseFontFamily.lora));
        expect(highlightService.typography.fontSize, equals(19.0));
        expect(highlightService.typography.ttsGender, equals('Male'));
        // Close bottom sheet.
        Navigator.of(tester.element(find.byKey(const Key('bible_font_lora')))).pop();
        await tester.pumpAndSettle();

        // Tap verses 16 and 17 to multi-select them.
        await tester.tap(find.byKey(const Key('bible_verse_16')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('bible_verse_17')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('bible_verse_17')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('bible_selection_action_bar')), findsOneWidget);
        expect(find.textContaining('3:16-17'), findsOneWidget);

        // Apply yellow highlight and verify persistence.
        await tester.tap(find.byKey(const Key('bible_highlight_yellow')));
        await tester.pumpAndSettle();

        final Map<String, BibleHighlightColor> saved =
            await highlightService.loadHighlights();
        expect(saved['43:3:16'], equals(BibleHighlightColor.yellow));
        expect(saved['43:3:17'], equals(BibleHighlightColor.yellow));

        // Copy selected verses to clipboard.
        await tester.tap(find.byKey(const Key('bible_copy_verses_button')));
        await tester.pumpAndSettle();
        expect(copiedClipboardText, isNotNull);
        expect(copiedClipboardText, contains('Porque Deus amou o mundo'));
        expect(copiedClipboardText, contains('3:16-17'));
        // Allow copy confirmation SnackBar to dismiss before tapping bottom actions.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        // Tap Play button to narrate chapter via TTS with the selected Male voice.
        await tester.tap(find.byKey(const Key('bible_play_audio_button')));
        await tester.pumpAndSettle();
        expect(fakeTts.spokenUtterances, isNotEmpty);
        expect(fakeTts.lastGender, equals('Male'));

        // Open search sheet and jump to a search result.
        await tester.tap(find.byKey(const Key('bible_search_button')));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, 'Verbo');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();
        expect(find.text('João 1:1'), findsOneWidget);
        await tester.tap(find.text('João 1:1'));
        await tester.pumpAndSettle();
        expect(find.textContaining('No princípio era o Verbo.'), findsOneWidget);

        // Verse 1 is auto-selected after search jump; tap Share to hand off to Verse generator tab.
        expect(find.byKey(const Key('bible_share_verses_button')), findsOneWidget);
        await tester.tap(find.byKey(const Key('bible_share_verses_button')));
        await tester.pumpAndSettle();

        // We are now on the Verse generator tab with the verse & reference pre-populated!
        final NavigationBar nav = tester.widget<NavigationBar>(
          find.byType(NavigationBar),
        );
        expect(nav.selectedIndex, equals(1));
        expect(find.text('No princípio era o Verbo.'), findsWidgets);
        expect(find.text('João 1:1'), findsWidgets);
      },
    );

    testWidgets(
      'Bible tab meets WCAG tap-target, labeled-tap-target, Dyslexia mode, CVD symbols, and 320px 200% reflow',
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(tester.platformDispatcher.clearLocaleTestValue);
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final _MemoryBibleHighlightService highlightService =
            _MemoryBibleHighlightService();

        final SemanticsHandle semanticsHandle = tester.ensureSemantics();
        try {
          await tester.runAsync(() async {
            await tester.pumpWidget(
              MyApp(
                ttsService: _FakeChapterTtsService(),
                voiceVerseService: const _FakeVoiceNavService(['Psalm 23']),
                highlightService: highlightService,
                offlineBibleCache: _MemoryOfflineBibleCache(),
                chapterFetcherOverride: ({
                  required String bibleId,
                  required int bookNr,
                  required int chapter,
                  required String lang,
                }) async {
                  if (bookNr == 19 && chapter == 23) {
                    return const {1: 'The Lord is my shepherd; I shall not want.'};
                  }
                  return const {
                    16: 'For God so loved the world, that he gave his one and only Son.',
                    17: 'For God did not send his Son into the world to judge the world.',
                  };
                },
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 250));
          });
          await tester.pumpAndSettle();

          // 1. WCAG 2.1/2.2 tap targets & labeled tap targets on Bible reading screen
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

          // 2. Select verse 16, apply green highlight, and verify non-color CVD symbol + WCAG compliance
          await tester.tap(find.byKey(const Key('bible_verse_16')));
          await tester.pumpAndSettle();
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

          await tester.tap(find.byKey(const Key('bible_highlight_green')));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const Key('bible_verse_16_highlight_symbol')),
            findsOneWidget,
          );

          // 3. Enable Dyslexia-Friendly Reading mode and verify clear sans + wide spacing + >= 18pt
          await tester.tap(find.byKey(const Key('bible_typography_button')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('bible_dyslexia_mode_switch')));
          await tester.pumpAndSettle();

          expect(highlightService.typography.dyslexiaFriendly, isTrue);
          expect(
            highlightService.typography.effectiveFontFamily,
            equals(VerseFontFamily.atkinsonHyperlegible),
          );
          expect(
            highlightService.typography.effectiveFontSize,
            greaterThanOrEqualTo(18.0),
          );
          expect(
            highlightService.typography.effectiveLetterSpacing,
            greaterThan(0.0),
          );
          expect(
            highlightService.typography.effectiveWordSpacing,
            isNotNull,
          );

          // Enable Sepia theme, Reading Ruler, and Reduce Auto-Scroll.
          await tester.ensureVisible(find.byKey(const Key('bible_theme_sepia')));
          await tester.tap(find.byKey(const Key('bible_theme_sepia')));
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byKey(const Key('bible_reading_ruler_switch')),
          );
          await tester.tap(find.byKey(const Key('bible_reading_ruler_switch')));
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byKey(const Key('bible_reduce_autoscroll_switch')),
          );
          await tester.tap(
            find.byKey(const Key('bible_reduce_autoscroll_switch')),
          );
          await tester.pumpAndSettle();
          expect(
            highlightService.typography.readingTheme,
            equals(BibleReadingTheme.sepia),
          );
          expect(highlightService.typography.readingRulerEnabled, isTrue);
          expect(highlightService.typography.reduceAutoScroll, isTrue);

          Navigator.of(
            tester.element(find.byKey(const Key('bible_dyslexia_mode_switch'))),
          ).pop();
          await tester.pumpAndSettle();

          // Save chapter offline and verify voice navigation jumps to Psalm 23.
          await tester.tap(find.byKey(const Key('bible_save_offline_button')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('bible_voice_nav_button')));
          await tester.pumpAndSettle();
          expect(
            find.textContaining('The Lord is my shepherd'),
            findsOneWidget,
          );

          // 4. WCAG 1.4.10 Reflow: 320px narrow width at 200% text scale with zero overflow
          tester.platformDispatcher.textScaleFactorTestValue = 2.0;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.binding.setSurfaceSize(const Size(320, 640));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        } finally {
          semanticsHandle.dispose();
        }
      },
    );

    testWidgets(
      'Sermon Mode mutes chapter audio and voice navigation cleanly',
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(tester.platformDispatcher.clearLocaleTestValue);
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final _FakeChapterTtsService fakeTts = _FakeChapterTtsService();

        await tester.runAsync(() async {
          await tester.pumpWidget(
            MyApp(
              ttsService: fakeTts,
              voiceVerseService: const _FakeVoiceNavService(['Psalm 23']),
              highlightService: _MemoryBibleHighlightService(),
              offlineBibleCache: _MemoryOfflineBibleCache(),
              chapterFetcherOverride: ({
                required String bibleId,
                required int bookNr,
                required int chapter,
                required String lang,
              }) async {
                if (bookNr == 19 && chapter == 23) {
                  return const {1: 'The Lord is my shepherd.'};
                }
                return const {16: 'For God so loved the world.'};
              },
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });
        await tester.pumpAndSettle();

        // Turn on Sermon Mode from the AppBar toggle.
        expect(find.byKey(const Key('sermon_mode_button')), findsOneWidget);
        await tester.tap(find.byKey(const Key('sermon_mode_button')));
        await tester.pumpAndSettle();
        expect(fakeTts.stopped, isTrue);

        // Tapping Play while Sermon Mode is active must NOT speak any utterance.
        await tester.tap(find.byKey(const Key('bible_play_audio_button')));
        await tester.pumpAndSettle();
        expect(fakeTts.spokenUtterances, isEmpty);

        // Tapping Voice nav while Sermon Mode is active must NOT navigate away.
        await tester.tap(find.byKey(const Key('bible_voice_nav_button')));
        await tester.pumpAndSettle();
        expect(find.textContaining('The Lord is my shepherd.'), findsNothing);

        // Turning Sermon Mode off re-enables audio playback.
        await tester.tap(find.byKey(const Key('sermon_mode_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('bible_play_audio_button')));
        await tester.pumpAndSettle();
        expect(fakeTts.spokenUtterances, isNotEmpty);
      },
    );

    testWidgets(
      'Book picker shows empty state and clear button when filter matches nothing',
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(tester.platformDispatcher.clearLocaleTestValue);
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final SemanticsHandle semantics = tester.ensureSemantics();
        try {
          await tester.runAsync(() async {
            await tester.pumpWidget(
              MyApp(
                ttsService: _FakeChapterTtsService(),
                highlightService: _MemoryBibleHighlightService(),
                offlineBibleCache: _MemoryOfflineBibleCache(),
                chapterFetcherOverride: ({
                  required String bibleId,
                  required int bookNr,
                  required int chapter,
                  required String lang,
                }) async => const {16: 'For God so loved the world.'},
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 250));
          });
          await tester.pumpAndSettle();

          await tester.tap(find.byKey(const Key('bible_book_chapter_button')));
          await tester.pumpAndSettle();

          await tester.enterText(find.byType(TextField), 'zzzznonexistent');
          await tester.pumpAndSettle();

          expect(find.text('No matching books found.'), findsOneWidget);
          expect(
            find.byKey(const Key('bible_book_filter_clear_button')),
            findsOneWidget,
          );

          await tester.tap(
            find.byKey(const Key('bible_book_filter_clear_button')),
          );
          await tester.pumpAndSettle();

          expect(find.text('No matching books found.'), findsNothing);
          expect(find.text('Genesis'), findsOneWidget);
          final EditableText editable = tester.widget<EditableText>(
            find.byType(EditableText),
          );
          expect(editable.focusNode.hasFocus, isTrue);

          await tester.tap(find.text('Genesis'));
          await tester.pumpAndSettle();

          expect(
            tester.getSemantics(find.bySemanticsLabel('Genesis 1')),
            matchesSemantics(
              label: 'Genesis 1',
              isButton: true,
              isFocusable: true,
              hasFocusAction: true,
              hasTapAction: true,
              hasSelectedState: true,
              isSelected: false,
            ),
          );
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'Creator workspace and VersePreviewCard stay unmounted until Share tab is visited',
      (WidgetTester tester) async {
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MyApp(
              ttsService: _FakeChapterTtsService(),
              highlightService: _MemoryBibleHighlightService(),
              offlineBibleCache: _MemoryOfflineBibleCache(),
              chapterFetcherOverride: ({
                required String bibleId,
                required int bookNr,
                required int chapter,
                required String lang,
              }) async => const {16: 'For God so loved the world.'},
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });
        await tester.pumpAndSettle();

        // Creator workspace is lazily deferred on cold start (Tab 0: Bible Reader).
        expect(find.byType(VersePreviewCard), findsNothing);
        expect(find.byType(BibleReaderTab), findsOneWidget);

        // Switching to the Share destination mounts the Creator workspace on demand.
        await tester.tap(find.byIcon(Icons.share_outlined));
        await tester.pumpAndSettle();
        expect(find.byType(VersePreviewCard), findsOneWidget);
      },
    );

    testWidgets(
      'Audio control bar disables previous/next verse buttons at chapter boundaries',
      (WidgetTester tester) async {
        final _PendingChapterTtsService tts = _PendingChapterTtsService();
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MyApp(
              ttsService: tts,
              highlightService: _MemoryBibleHighlightService(),
              offlineBibleCache: _MemoryOfflineBibleCache(),
              chapterFetcherOverride: ({
                required String bibleId,
                required int bookNr,
                required int chapter,
                required String lang,
              }) async => const {
                1: 'In the beginning God created the heaven and the earth.',
                2: 'And the earth was without form, and void.',
              },
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });
        await tester.pumpAndSettle();

        // Start playback on verse 1, then pause so the audio control bar stays visible.
        await tester.tap(find.byKey(const Key('bible_play_audio_button')));
        await tester.pump();
        expect(find.byKey(const Key('bible_audio_control_bar')), findsOneWidget);
        await tester.tap(find.byKey(const Key('bible_audio_pause_resume_button')));
        await tester.pumpAndSettle();

        expect(
          tester.widget<IconButton>(find.byKey(const Key('bible_audio_prev_button'))).onPressed,
          isNull,
        );
        expect(
          tester.widget<IconButton>(find.byKey(const Key('bible_audio_next_button'))).onPressed,
          isNotNull,
        );

        // Skip to verse 2 (last verse): prev enables and next disables.
        await tester.tap(find.byKey(const Key('bible_audio_next_button')));
        await tester.pumpAndSettle();
        expect(
          tester.widget<IconButton>(find.byKey(const Key('bible_audio_prev_button'))).onPressed,
          isNotNull,
        );
        expect(
          tester.widget<IconButton>(find.byKey(const Key('bible_audio_next_button'))).onPressed,
          isNull,
        );
      },
    );

    testWidgets(
      'Typography sheet syncs Dyslexia-mode font floor and exposes slider semantics',
      (WidgetTester tester) async {
        await tester.runAsync(() async {
          await tester.pumpWidget(
            MyApp(
              ttsService: _FakeChapterTtsService(),
              highlightService: _MemoryBibleHighlightService(),
              offlineBibleCache: _MemoryOfflineBibleCache(),
              chapterFetcherOverride: ({
                required String bibleId,
                required int bookNr,
                required int chapter,
                required String lang,
              }) async => const {16: 'For God so loved the world.'},
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('bible_typography_button')));
        await tester.pumpAndSettle();

        final Slider initialSlider = tester.widget<Slider>(
          find.byKey(const Key('bible_font_size_slider')),
        );
        expect(initialSlider.min, equals(BibleReaderTypography.minFontSize));
        expect(
          initialSlider.semanticFormatterCallback?.call(18.0),
          equals('Text Size: 18 pt'),
        );

        await tester.tap(find.byKey(const Key('bible_dyslexia_mode_switch')));
        await tester.pumpAndSettle();

        final Slider dyslexiaSlider = tester.widget<Slider>(
          find.byKey(const Key('bible_font_size_slider')),
        );
        expect(
          dyslexiaSlider.min,
          equals(BibleReaderTypography.minDyslexiaFontSize),
        );
        expect(dyslexiaSlider.value, equals(18.0));
        final IconButton decreaseBtn = tester.widget<IconButton>(
          find.byKey(const Key('bible_decrease_font_button')),
        );
        expect(decreaseBtn.onPressed, isNull);
      },
    );
  });
}

class _PendingChapterTtsService extends TtsService {
  final List<Completer<bool>> _pending = <Completer<bool>>[];

  @override
  Future<bool> speakUtterance({
    required String text,
    required String lang,
    required String gender,
    double? speechRate,
    bool configureVoice = true,
  }) {
    final Completer<bool> c = Completer<bool>();
    _pending.add(c);
    return c.future;
  }

  @override
  Future<void> stop() async {
    for (final Completer<bool> c in _pending) {
      if (!c.isCompleted) c.complete(false);
    }
    _pending.clear();
  }
}
