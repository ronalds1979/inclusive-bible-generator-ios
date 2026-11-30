import 'dart:io';
import 'package:app/services/media_export_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

void main() {
  late Directory tempDir;
  late File fakePng;
  late File fakeWav;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('media_export_test_');
    fakePng = File('${tempDir.path}/verse_1.png');
    await fakePng.writeAsBytes(List<int>.filled(256, 0x42));
    fakeWav = File('${tempDir.path}/verse_audio_1.wav');
    await fakeWav.writeAsBytes(List<int>.filled(2048, 0x11));
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('MediaExportService.buildShareFiles', () {
    test('shares a single image/png when audioPath is null', () async {
      bool muxCalled = false;
      final MediaExportService service = MediaExportService(
        muxVideoOverride: ({
          required String imagePath,
          required String audioPath,
          required String outputPath,
        }) async {
          muxCalled = true;
          return outputPath;
        },
        saveVideoOverride: (_) async {},
        isAndroidOverride: true,
      );

      final List<XFile> files = await service.buildShareFiles(
        imagePath: fakePng.path,
        tempDir: tempDir,
        audioPath: null,
        timestamp: 100,
      );

      expect(muxCalled, isFalse);
      expect(files, hasLength(1));
      expect(files.first.path, equals(fakePng.path));
      expect(files.first.mimeType, equals('image/png'));
    });

    test(
      'muxes image + WAV audio into a single video/mp4 so WhatsApp receives both image and audio',
      () async {
        String? savedVideoPath;
        String? receivedImagePath;
        String? receivedAudioPath;

        final MediaExportService service = MediaExportService(
          muxVideoOverride: ({
            required String imagePath,
            required String audioPath,
            required String outputPath,
          }) async {
            receivedImagePath = imagePath;
            receivedAudioPath = audioPath;
            final File mp4 = File(outputPath);
            await mp4.writeAsBytes(List<int>.filled(4096, 0x22));
            return outputPath;
          },
          saveVideoOverride: (String path) async {
            savedVideoPath = path;
          },
          isAndroidOverride: true,
        );

        final List<XFile> files = await service.buildShareFiles(
          imagePath: fakePng.path,
          tempDir: tempDir,
          audioPath: fakeWav.path,
          timestamp: 200,
        );

        expect(receivedImagePath, equals(fakePng.path));
        expect(receivedAudioPath, equals(fakeWav.path));
        expect(files, hasLength(1));
        expect(files.first.mimeType, equals('video/mp4'));
        expect(files.first.path, endsWith('verse_video_200.mp4'));
        expect(savedVideoPath, equals(files.first.path));
      },
    );

    test(
      'falls back to single image/png (never mixed image + wav) when muxing fails',
      () async {
        bool saveVideoCalled = false;
        final MediaExportService service = MediaExportService(
          muxVideoOverride: ({
            required String imagePath,
            required String audioPath,
            required String outputPath,
          }) async => null,
          saveVideoOverride: (_) async {
            saveVideoCalled = true;
          },
          isAndroidOverride: true,
        );

        final List<XFile> files = await service.buildShareFiles(
          imagePath: fakePng.path,
          tempDir: tempDir,
          audioPath: fakeWav.path,
          timestamp: 300,
        );

        expect(saveVideoCalled, isFalse);
        expect(files, hasLength(1));
        expect(files.first.path, equals(fakePng.path));
        expect(files.first.mimeType, equals('image/png'));
      },
    );

    test('skips muxing when WAV file is missing or header-only', () async {
      bool muxCalled = false;
      final File emptyWav = File('${tempDir.path}/empty.wav');
      await emptyWav.writeAsBytes(List<int>.filled(44, 0));

      final MediaExportService service = MediaExportService(
        muxVideoOverride: ({
          required String imagePath,
          required String audioPath,
          required String outputPath,
        }) async {
          muxCalled = true;
          return outputPath;
        },
        saveVideoOverride: (_) async {},
        isAndroidOverride: true,
      );

      final List<XFile> files = await service.buildShareFiles(
        imagePath: fakePng.path,
        tempDir: tempDir,
        audioPath: emptyWav.path,
        timestamp: 400,
      );

      expect(muxCalled, isFalse);
      expect(files, hasLength(1));
      expect(files.first.path, equals(fakePng.path));
      expect(files.first.mimeType, equals('image/png'));
    });

    test('returns empty list when imagePath is missing or a directory', () async {
      bool muxCalled = false;
      final Directory imageDir = Directory('${tempDir.path}/fake_img_dir.png')
        ..createSync();
      final MediaExportService service = MediaExportService(
        muxVideoOverride: ({
          required String imagePath,
          required String audioPath,
          required String outputPath,
        }) async {
          muxCalled = true;
          return outputPath;
        },
        saveVideoOverride: (_) async {},
        isAndroidOverride: true,
      );

      expect(
        await service.buildShareFiles(
          imagePath: '${tempDir.path}/nonexistent.png',
          tempDir: tempDir,
          audioPath: fakeWav.path,
        ),
        isEmpty,
      );
      expect(
        await service.buildShareFiles(
          imagePath: imageDir.path,
          tempDir: tempDir,
        ),
        isEmpty,
      );
      expect(muxCalled, isFalse);
    });
  });

  group('MediaExportService.composeShareText & Alt-Text guarantee', () {
    test('always includes both full altText and caption across EN, PT-BR, and ES', () {
      const String enAlt =
          'Warm sunrise over calm waters. Text on image: "The Lord is my shepherd." — Psalm 23:1.';
      const String enCaption =
          '📖 Psalm 23:1\n\n"The Lord is my shepherd."\n\n#Accessibility #Inclusion';
      final String enResult = MediaExportService.composeShareText(
        altText: enAlt,
        caption: enCaption,
      );
      expect(enResult, contains(enAlt));
      expect(enResult, contains(enCaption));
      expect(enResult, contains('Alt-Text: $enAlt'));

      // Portuguese already starts with #PraCegoVer #ParaTodosVerem — no redundant prefix.
      const String ptAlt =
          '#PraCegoVer #ParaTodosVerem: Amanhecer sereno sobre o mar. Texto na imagem: "O Senhor é o meu pastor." — Salmos 23:1.';
      const String ptCaption =
          '📖 Salmos 23:1\n\n"O Senhor é o meu pastor."\n\n#Acessibilidade';
      final String ptResult = MediaExportService.composeShareText(
        altText: ptAlt,
        caption: ptCaption,
      );
      expect(ptResult, contains(ptAlt));
      expect(ptResult, contains(ptCaption));
      expect(ptResult, isNot(contains('Alt-Text: #PraCegoVer')));

      // Spanish
      const String esAlt =
          'Amanecer sereno sobre el mar. Texto en la imagen: "El Señor es mi pastor." — Salmos 23:1.';
      const String esCaption =
          '📖 Salmos 23:1\n\n"El Señor es mi pastor."\n\n#Accesibilidad';
      final String esResult = MediaExportService.composeShareText(
        altText: esAlt,
        caption: esCaption,
        shareMessageOverride: esCaption, // Even if override omitted altText!
      );
      expect(esResult, contains(esAlt));
      expect(esResult, contains(esCaption));
    });

    testWidgets(
      'captureSaveAndShareImage passes full altText and caption to native iOS sharer and _shareFilesOverride',
      (WidgetTester tester) async {
        final GlobalKey boundaryKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RepaintBoundary(
                key: boundaryKey,
                child: const SizedBox(
                  width: 64,
                  height: 64,
                  child: ColoredBox(color: Colors.indigo),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        const String altText =
            'Golden horizon at dawn. Text on image: "God is love." — 1 John 4:8.';
        const String caption = '📖 1 John 4:8\n\n"God is love."\n\n#BibleVerses';

        // 1. Verify _shareFilesOverride receives both altText and caption even when copyAltTextToClipboard is true.
        String? capturedOverrideText;
        List<XFile>? capturedFiles;
        final MediaExportService overrideService = MediaExportService(
          tempDirProvider: () async => tempDir,
          saveImageOverride: (_) async {},
          shareFilesOverride: (List<XFile> files, String text) async {
            capturedFiles = files;
            capturedOverrideText = text;
          },
          isIosOverride: false,
        );

        await tester.runAsync(() async {
          final bool ok = await overrideService.captureSaveAndShareImage(
            boundaryKey: boundaryKey,
            altText: altText,
            caption: caption,
            copyAltTextToClipboard: true,
          );
          expect(ok, isTrue);
        });

        expect(capturedFiles, isNotNull);
        expect(capturedFiles, hasLength(1));
        expect(capturedOverrideText, contains(altText));
        expect(capturedOverrideText, contains(caption));

        // 2. Verify native iOS media_sharer channel receives metadata embed + shareMediaWithText with altText & caption.
        const MethodChannel sharerChannel = MethodChannel('test/ios_media_sharer');
        bool embedCalled = false;
        Map<Object?, Object?>? sharePayload;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(sharerChannel, (MethodCall call) async {
              if (call.method == 'embedPngAccessibilityMetadata') {
                embedCalled = true;
                return true;
              }
              if (call.method == 'shareMediaWithText') {
                sharePayload = Map<Object?, Object?>.from(
                  call.arguments as Map<Object?, Object?>,
                );
                return true;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(sharerChannel, null);
        });

        final MediaExportService iosService = MediaExportService(
          tempDirProvider: () async => tempDir,
          saveImageOverride: (_) async {},
          sharerChannelOverride: sharerChannel,
          isIosOverride: true,
        );

        await tester.runAsync(() async {
          final bool ok = await iosService.captureSaveAndShareImage(
            boundaryKey: boundaryKey,
            altText: altText,
            caption: caption,
            referenceTitle: '1 John 4:8',
            copyAltTextToClipboard: false,
          );
          expect(ok, isTrue);
        });

        expect(embedCalled, isTrue);
        expect(sharePayload, isNotNull);
        expect(sharePayload!['altText'], equals(altText));
        expect(sharePayload!['caption'], equals(caption));
        expect(sharePayload!['text'] as String, contains(altText));
        expect(sharePayload!['text'] as String, contains(caption));
        expect(sharePayload!['clipboardText'] as String, contains(altText));
      },
    );
  });
}
