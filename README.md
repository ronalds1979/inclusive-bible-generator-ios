# Inclusive Bible Generator for iOS & iPadOS

A free, accessibility-first universal iOS & iPadOS (`iOS 16.0+`) application built with Flutter and native Swift bridges that helps you create ready-to-share Bible verse graphics, screen-reader alternative text (Alt-Text), social media captions, and narrated H.264/AAC MP4 videos with word-highlighted live transcripts in English (`EN-US`), Portuguese (`PT-BR`), and Spanish (`ES-ES`).

## Architecture & Native Swift iOS Engine (`ios/Runner/`)

While sharing 100% functional and design parity with the Android edition, this project includes four zero-dependency native Swift bridges engineered specifically for iPhone and iPad:

1. **`IosTtsAudioExporter.swift` (`com.ronalds1979.inclusivebible/tts_exporter`)**:
   - Synthesizes `AVSpeechUtterance` speech via `AVSpeechSynthesizer.write(_:toBufferCallback:)` directly into canonical 16-bit Little-Endian RIFF/WAVE (`.wav`) audio files, supporting Apple **Premium**, **Enhanced**, and **Siri** voices with deterministic end-of-utterance detection (`frameLength == 0`).
   - Paired with `AVAudioSession` `.playback` (`.spokenAudio`) configuration so live narration previews are audible even when the iPhone hardware Ring/Silent switch is muted, while mixing gracefully with VoiceOver.
2. **`VerseVideoMuxer.swift` (`com.ronalds1979.inclusivebible/media_muxer`)**:
   - Hardware-accelerated `AVAssetWriter` + `AVAssetWriterInputPixelBufferAdaptor` + `AVAssetReader` muxer that combines the captured verse card image (`PNG`, `JPEG`, `WebP`, or Camera Roll `HEIC` with EXIF orientation transform) and TTS `.wav` narration into a universal H.264 + AAC `.mp4` (`video/mp4`) with 300 ms tail padding—preserving visual card, spoken audio, and Alt-Text/caption together in iMessage, WhatsApp, Instagram, and Telegram.
3. **`VoiceVerseRecognizer.swift` (`com.ronalds1979.inclusivebible/voice_input`)**:
   - Hands-free Voice-to-Verse dictation powered by Apple's `Speech` framework (`SFSpeechRecognizer`) and `AVAudioEngine`, featuring a VoiceOver-announced listening alert with live partial transcription, automatic silence endpointing, and N-best candidate ranking across English, Portuguese, and Spanish (including spoken number words `1–199`).
4. **`OnDeviceImageDescriber.swift` (`com.ronalds1979.inclusivebible/gemini_nano`)**:
   - 100% offline, zero-cost, zero-API-key background photo Alt-Text generator powered by Apple's `Vision` scene taxonomy (`VNClassifyImageRequest`) combined with `CoreGraphics` 32×32 sRGB luminance and palette analysis—synthesizing localized descriptions natively in English, Brazilian Portuguese, and Spanish.

## Key Features

- **Ready to Share on Launch (Verse of the Day)**: Automatically loads the Verse of the Day on startup and when switching Bible languages—pre-populating the verse, reference, live preview, Alt-Text, and caption immediately.
- **Guided 4-Step Workflow**: Step-by-step navigation across **1. Verse**, **2. Background**, **3. Style**, and **4. Audio & Text**, with a live-announced progress bar, Back/Next controls, compact `EN-US` / `PT-BR` / `ES-ES` language selector, and iPadOS popover-safe native share sheets (`UIActivityViewController`).
- **Smart Bible Picker, Topic Search & Voice-to-Verse Dictation**:
  - Searchable 66-book selector, dynamic chapter/verse/range dropdowns, and per-language version persistence (`preferred_bible_versions.json`).
  - **Keyword, Phrase & Theme Search**: 1-tap theme chips (`Peace`, `Hope`, `Love`, `Strength`, `Faith`) and full-text search via Bolls.life.
  - **Multi-Source Scripture Lookup**: Powered by the [YouVersion Platform API](https://platform.youversion.com/), [Bolls.life](https://bolls.life/), and [GetBible v2 API](https://api.getbible.net/v2).
- **Accessible Backgrounds, HEIC Support & Real-Pixel WCAG Contrast**:
  - 29 curated built-in backgrounds, iPhone/iPad **Photos Picker** supporting `PNG`, `JPEG`, `WebP`, and `HEIC` up to 20 MB, and plain-language **Background Tone Badges** (`Dark` / `Light` / `Medium`).
  - Real-pixel RGB band sampling (`10th`/`90th` percentile worst-case luminance) with size-aware WCAG 2.1/2.2 `AA` / `AAA` badges, 1-tap **Auto-Dim**, and **Best Position** smart vertical placement.
- **Rich Offline Typography & Vision Simulator**:
  - 8 offline typefaces: bundled **Playfair Display**, **Lora**, and **Montserrat** plus iOS-native fallbacks (`Georgia`, `Avenir Next Condensed`, `Snell Roundhand`, `Menlo`), Bold/Italic, alignment, luminance-aware shadows, **Frosted** & **High-Contrast** backdrops, **Letter Spacing**, **Line Spacing**, and 1-tap presets including **Dyslexia-Friendly**.
  - **Full-Screen Vision Preview Simulator**: Preview cards under `Normal`, `Protanopia`, `Deuteranopia`, `Tritanopia`, `Grayscale`, and `Low Vision` blur before sharing.
- **Optional Zero-Cost Advanced Features**:
  - **On-Device Alt-Text (Apple Vision)**: Local scene & lighting description on iPhone and iPad with zero network usage or API keys.
  - **Continue in Gemini App**: Sends localized devotional caption or background prompts to the user's own free Gemini iOS/web app.
  - **High-Contrast App Theme** & **Color-Blind-Friendly Status Colors** (Blue/Amber instead of Red/Green).

## Apple Accessibility & Regulatory Conformance

Built to conform with **Apple Human Interface Guidelines (Accessibility)**, **WCAG 2.1 / 2.2 Level AA**, **EN 301 549**, and the **European Accessibility Act (EAA)**:
- **VoiceOver**: Semantic headings (`Rotor → Headings`), localized `AttributedString` passage language tags, live-region announcements, and custom **Rotor Actions** (*Move text up*, *Move text down*, *Center*) on the Verse Preview Card.
- **Voice Control, Switch Control & Full Keyboard Access**: Unique unambiguous control labels, `≥ 48×48 pt` touch targets (exceeding Apple's `44×44 pt` HIG minimum), `-`/`+` steppers on every slider, and `ArrowUp` / `ArrowDown` / `Home` keyboard shortcuts.
- **Display & Motion Preferences**: Honors iOS **Increase Contrast**, **Dark/Light Appearance**, **Dynamic Type (`200%+`)**, and **Reduce Motion**.
- **Privacy by Design**: Includes Apple's required [PrivacyInfo.xcprivacy](ios/Runner/PrivacyInfo.xcprivacy) manifest (`NSPrivacyTracking = false`, zero collected data types) and localized `InfoPlist.strings` in English, Spanish, and Brazilian Portuguese.

## Getting Started

### Local Analysis & Automated Testing (macOS, Windows, or Linux)
```bash
flutter pub get
flutter analyze
flutter test
```

### Building & Running on macOS with Xcode 16+
```bash
flutter pub get
cd ios && pod install && cd ..

# Run on iPhone / iPad Simulator or connected device
flutter run --dart-define=YOUVERSION_API_KEY=YOUR_KEY

# Build signed Release IPA for App Store Connect / TestFlight
flutter build ipa --release --dart-define=YOUVERSION_API_KEY=YOUR_KEY
```

### Automated macOS CI Build (GitHub Actions)
Every push and pull request runs [.github/workflows/ios-ci.yml](.github/workflows/ios-ci.yml) on `macos-15` to execute `flutter analyze`, `flutter test`, Simulator compilation, native Swift `XCTest` (`RunnerTests`), and unsigned Release `.app` packaging.

## Acknowledgments

Special thanks to **[YouVersion](https://platform.youversion.com/)** for sharing the YouVersion Platform API that brings Bible books, translations, passages, and the daily Verse of the Day to this app. Additional Scripture and search support is powered by [Bolls.life](https://bolls.life/) and [GetBible v2](https://api.getbible.net/v2).
