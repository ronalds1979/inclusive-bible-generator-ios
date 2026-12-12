import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:app/main.dart';
import 'package:app/services/gemini_nano_service.dart';
import 'package:app/services/image_validation.dart';
import 'package:app/services/tts_service.dart';
import 'package:app/services/voice_verse_service.dart';

class _FakeAppleVisionService extends GeminiNanoService {
  const _FakeAppleVisionService() : super(isSupportedPlatformOverride: true);

  @override
  Future<GeminiNanoAvailability> checkAvailability() async =>
      GeminiNanoAvailability.available;

  @override
  Future<GeminiNanoDescriptionResult> describeImageBytes(
    Uint8List imageBytes, {
    String? targetLanguage,
  }) async {
    return const GeminiNanoDescriptionResult(
      description:
          'Serene horizon landscape at sunrise in warm golden tones with balanced natural lighting.',
    );
  }

  @override
  Future<GeminiNanoDescriptionResult> describeImageFile(
    String imagePath, {
    String? targetLanguage,
  }) async {
    return const GeminiNanoDescriptionResult(
      description:
          'Serene horizon landscape at sunrise in warm golden tones with balanced natural lighting.',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  group('iOS HEIC / HEIF Camera Roll validation', () {
    test('accepts Apple HEIC and HEIF ftyp headers and rejects non-image ftyp brands', () {
      final Uint8List heic = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x18,
        0x66, 0x74, 0x79, 0x70, // "ftyp"
        0x68, 0x65, 0x69, 0x63, // "heic"
        0x00, 0x00, 0x00, 0x00,
      ]);
      final Uint8List mif1 = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x18,
        0x66, 0x74, 0x79, 0x70, // "ftyp"
        0x6D, 0x69, 0x66, 0x31, // "mif1"
      ]);
      final Uint8List mp4Video = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x18,
        0x66, 0x74, 0x79, 0x70, // "ftyp"
        0x6D, 0x70, 0x34, 0x32, // "mp42" (video, not raster image)
      ]);

      expect(isValidRasterImageBytes(heic), isTrue);
      expect(isValidRasterImageBytes(mif1), isTrue);
      expect(isValidRasterImageBytes(mp4Video), isFalse);
    });
  });

  group('iOS Apple Siri / Enhanced / Premium TTS voice selection & exporter', () {
    test('prioritizes Apple Premium and Enhanced Siri voices and preserves identifier', () {
      final List<Map<String, String>> iosVoices = [
        {
          'name': 'Luciana',
          'locale': 'pt-BR',
          'quality': 'default',
          'gender': 'female',
          'identifier': 'com.apple.voice.compact.pt-BR.Luciana',
        },
        {
          'name': 'Luciana',
          'locale': 'pt-BR',
          'quality': 'premium',
          'gender': 'female',
          'identifier': 'com.apple.voice.premium.pt-BR.Luciana',
        },
        {
          'name': 'Felipe',
          'locale': 'pt-BR',
          'quality': 'enhanced',
          'gender': 'male',
          'identifier': 'com.apple.voice.enhanced.pt-BR.Felipe',
        },
        {
          'name': 'Ava',
          'locale': 'en-US',
          'quality': 'premium',
          'gender': 'female',
          'identifier': 'com.apple.voice.premium.en-US.Ava',
        },
        {
          'name': 'Aaron',
          'locale': 'en-US',
          'quality': 'enhanced',
          'gender': 'male',
          'identifier': 'com.apple.ttsbundle.siri_Aaron_en-US_compact',
        },
      ];

      final ptFemale = TtsService.selectVoiceFromAvailable(
        iosVoices,
        'pt-BR',
        'Female',
      );
      expect(
        ptFemale.voice?['identifier'],
        equals('com.apple.voice.premium.pt-BR.Luciana'),
      );
      expect(ptFemale.pitch, equals(TtsService.documentaryPitch));

      final ptMale = TtsService.selectVoiceFromAvailable(
        iosVoices,
        'pt-BR',
        'Male',
      );
      expect(
        ptMale.voice?['identifier'],
        equals('com.apple.voice.enhanced.pt-BR.Felipe'),
      );

      final enFemale = TtsService.selectVoiceFromAvailable(
        iosVoices,
        'en',
        'Female',
      );
      expect(
        enFemale.voice?['identifier'],
        equals('com.apple.voice.premium.en-US.Ava'),
      );

      final enMale = TtsService.selectVoiceFromAvailable(
        iosVoices,
        'en',
        'Male',
      );
      expect(
        enMale.voice?['identifier'],
        equals('com.apple.ttsbundle.siri_Aaron_en-US_compact'),
      );
    });

    test('generateAudio on iOS invokes native PCM16 WAV exporter channel', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'ios_tts_exporter_test_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      const MethodChannel exporterChannel = MethodChannel(
        'test/ios_tts_exporter',
      );
      Map<Object?, Object?>? capturedArgs;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(exporterChannel, (MethodCall call) async {
            if (call.method == 'synthesizeToWav') {
              capturedArgs = Map<Object?, Object?>.from(
                call.arguments as Map<Object?, Object?>,
              );
              final String outPath = capturedArgs!['outputPath'] as String;
              await File(outPath).writeAsBytes(List<int>.filled(256, 0x52));
              return outPath;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(exporterChannel, null);
      });

      final TtsService service = TtsService(
        iosExporterChannel: exporterChannel,
        isSupportedPlatformOverride: true,
        isIosOverride: true,
        tempDirProvider: () async => tempDir,
      );

      final String? path = await service.generateAudio(
        verse: 'The Lord is my shepherd; I shall not want.',
        reference: 'Psalm 23:1',
        lang: 'en',
        gender: 'Female',
      );

      expect(path, isNotNull);
      expect(await File(path!).exists(), isTrue);
      expect(capturedArgs, isNotNull);
      expect(
        capturedArgs!['text'] as String,
        contains('Psalm, chapter 23, verse 1'),
      );
      expect(
        capturedArgs!['referenceText'] as String,
        equals('Psalm, chapter 23, verse 1'),
      );
      expect(
        capturedArgs!['verseText'] as String,
        equals('The Lord is my shepherd; I shall not want.'),
      );
      expect(capturedArgs!['gender'] as String, equals('Female'));
    });
  });

  group('iOS SFSpeechRecognizer spoken number-word normalization', () {
    test('normalizes English, Portuguese, and Spanish spoken cardinal numbers', () {
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'Psalm twenty-three verse one',
        ),
        equals('Psalm 23:1'),
      );
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'Psalm one hundred nineteen verse one hundred five',
        ),
        equals('Psalm 119:105'),
      );
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'First John chapter four verse eight',
        ),
        equals('1 John 4:8'),
      );
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'Salmos vinte e três versículo um ao quatro',
        ),
        equals('Salmos 23:1-4'),
      );
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'Salmos cento e dezenove versículo cento e cinco',
        ),
        equals('Salmos 119:105'),
      );
      expect(
        VoiceVerseService.normalizeSpokenReference(
          'Salmos veintitrés versículo uno',
        ),
        equals('Salmos 23:1'),
      );
    });
  });

  group('iOS Apple Vision UI branding & Apple HIG 44pt+ accessibility guidelines', () {
    testWidgets(
      'displays Apple Vision branding on TargetPlatform.iOS and meets iOSTapTargetGuideline on iPhone & iPad',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(() {
          tester.platformDispatcher.clearLocaleTestValue();
          tester.binding.setSurfaceSize(null);
        });

        // iPhone 16 Pro logical viewport (393x852)
        await tester.binding.setSurfaceSize(const Size(393, 852));

        final SemanticsHandle semantics = tester.ensureSemantics();
        try {
          await tester.runAsync(() async {
            await tester.pumpWidget(
              const MyApp(
                initialTabIndex: 1,
                geminiNanoService: _FakeAppleVisionService(),
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 200));
          });
          await tester.pumpAndSettle();

          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));

          // Open Advanced Features and verify Apple Vision iOS branding (no Android Gemini Nano string)
          await tester.tap(find.byTooltip('Advanced Features'));
          await tester.pumpAndSettle();

          expect(
            find.text('On-Device Alt-Text (Apple Vision)'),
            findsOneWidget,
          );
          expect(find.text('On-Device Alt-Text (Gemini Nano)'), findsNothing);

          // On iOS, On-Device Alt-Text (Apple Vision) defaults to enabled (true) out of the box
          final SwitchListTile visionSwitch = tester.widget<SwitchListTile>(
            find.widgetWithText(
              SwitchListTile,
              'On-Device Alt-Text (Apple Vision)',
            ),
          );
          expect(visionSwitch.value, isTrue);
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();

          // Populate verse & reference and test Step 4 Apple Vision button
          final Finder textFields = find.byType(TextField);
          await tester.enterText(textFields.first, 'Psalm 23:1');
          await tester.enterText(
            textFields.at(1),
            'The Lord is my shepherd.',
          );
          await tester.pumpAndSettle();

          await tester.tap(find.text('Audio & Text'));
          await tester.pumpAndSettle();

          final Finder describeBtn = find.text('Describe Image (Apple Vision)');
          await tester.ensureVisible(describeBtn);
          expect(describeBtn, findsOneWidget);

          await tester.runAsync(() async {
            await tester.tap(describeBtn);
            await Future<void>.delayed(const Duration(milliseconds: 100));
          });
          await tester.pumpAndSettle();

          expect(
            find.textContaining('Serene horizon landscape at sunrise'),
            findsWidgets,
          );

          // Verify iPad landscape viewport (1024x768) meets iOS tap target & label guidelines
          await tester.binding.setSurfaceSize(const Size(1024, 768));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'Quick Jump grid exposes localized Chapter/Verse labels and selected state to VoiceOver',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(tester.platformDispatcher.clearLocaleTestValue);

        final SemanticsHandle semantics = tester.ensureSemantics();
        try {
          await tester.runAsync(() async {
            await tester.pumpWidget(const MyApp(initialTabIndex: 1));
            await Future<void>.delayed(const Duration(milliseconds: 200));
          });
          await tester.pumpAndSettle();

          await tester.tap(find.byTooltip('Jump to chapter or verse grid'));
          await tester.pumpAndSettle();

          // Default startup chapter is Psalm 119, so Chapter 1 is initially unselected
          expect(
            tester.getSemantics(find.bySemanticsLabel('Chapter 1')),
            matchesSemantics(
              label: 'Chapter 1',
              isButton: true,
              isEnabled: true,
              hasEnabledState: true,
              isFocusable: true,
              hasTapAction: true,
              hasSelectedState: true,
              isSelected: false,
            ),
          );

          // Pick Chapter 1 -> Verse 1, then reopen to verify selected state on both grids
          await tester.tap(find.bySemanticsLabel('Chapter 1'));
          await tester.pumpAndSettle();
          await tester.tap(find.bySemanticsLabel('Verse 1'));
          await tester.pumpAndSettle();

          await tester.tap(find.byTooltip('Jump to chapter or verse grid'));
          await tester.pumpAndSettle();

          expect(
            tester.getSemantics(find.bySemanticsLabel('Chapter 1')),
            matchesSemantics(
              label: 'Chapter 1',
              isButton: true,
              isEnabled: true,
              hasEnabledState: true,
              isFocusable: true,
              hasTapAction: true,
              hasSelectedState: true,
              isSelected: true,
            ),
          );

          await tester.tap(find.bySemanticsLabel('Chapter 1'));
          await tester.pumpAndSettle();

          expect(
            tester.getSemantics(find.bySemanticsLabel('Verse 1')),
            matchesSemantics(
              label: 'Verse 1',
              isButton: true,
              isEnabled: true,
              hasEnabledState: true,
              isFocusable: true,
              hasTapAction: true,
              hasSelectedState: true,
              isSelected: true,
            ),
          );
          expect(
            tester.getSemantics(find.bySemanticsLabel('Verse 2')),
            matchesSemantics(
              label: 'Verse 2',
              isButton: true,
              isEnabled: true,
              hasEnabledState: true,
              isFocusable: true,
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
      'Quick Jump resets grid scroll position to top when switching from Chapter to Verse',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (WidgetTester tester) async {
        tester.platformDispatcher.localeTestValue = const Locale('en', 'US');
        addTearDown(() {
          tester.platformDispatcher.clearLocaleTestValue();
          tester.binding.setSurfaceSize(null);
        });
        await tester.binding.setSurfaceSize(const Size(393, 852));

        await tester.runAsync(() async {
          await tester.pumpWidget(const MyApp(initialTabIndex: 1));
          await Future<void>.delayed(const Duration(milliseconds: 200));
        });
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('Jump to chapter or verse grid'));
        await tester.pumpAndSettle();

        // Scroll down the 150-chapter Psalms grid to Chapter 119
        final Finder gridFinder = find.byType(GridView);
        await tester.dragUntilVisible(
          find.bySemanticsLabel('Chapter 119'),
          gridFinder,
          const Offset(0, -300),
        );
        await tester.pumpAndSettle();

        // Tap Chapter 119 -> switches to Verse grid (176 verses) and resets scroll to top
        await tester.tap(find.bySemanticsLabel('Chapter 119'));
        await tester.pumpAndSettle();

        expect(find.bySemanticsLabel('Verse 1'), findsOneWidget);
      },
    );
  });
}
