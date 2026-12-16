## 2026-11-25 - Native Muxer Symlink/Size Bounds, Info.plist HTTPS Hardening & API Query Sanitization
**Vulnerability:** `VerseVideoMuxer` on iOS checked `audioSize > 44` without an upper byte bound or symlink rejection, `Info.plist` included cleartext `http` in `LSApplicationQueriesSchemes`, `GetBibleAPI.fetchYouVersionBibles` interpolated `langPrefix` without a 2-letter ISO allowlist, and `cleanVerseText` did not strip Unicode Bidi override or C0/C1 control characters.
**Learning:** Native platform channel file paths and external API response text cross trust boundaries independently of Flutter UI widgets and must enforce explicit file-type/size bounds and scheme/character allowlists.
**Prevention:** Reject symlinks and oversized audio inputs in native Swift media handlers, restrict `LSApplicationQueriesSchemes` and `launchUrl` to `https`, validate `langPrefix` against `^[a-z]{2}$`, and strip Bidi/control code points in `cleanVerseText`.


## 2026-11-29 - Handoff Prompt Injection/Symlink Share & Unsafe JSON Style Casts
**Vulnerability:** `GeminiHandoffService.buildPrompt` interpolated unsanitized/unbounded `verse`, `reference`, and `aspectRatio` strings, `shareToGemini` checked only `file.exists()` (following symlinks and non-raster files), and `VerseTextStyleOptions.fromJson` used unsafe `as num?` casts without `isFinite` checks.
**Learning:** Cross-app handoff prompts and share-sheet attachments cross external trust boundaries, while unguarded `as num?` casts and `NaN`/`Infinity` values in persisted JSON crash startup restoration.
**Prevention:** Strip C0/C1 control and Unicode Bidi chars and cap prompt fields in `GeminiHandoffService`, validate share attachments with `followLinks: false` + size + magic-byte checks, and type-check `is num` + `isFinite` in `fromJson` parsers.


## 2026-11-29 - Missing Control & Bidi Sanitization in Generator.generateTexts
**Vulnerability:** `Generator.generateTexts()` (`lib/generator.dart`) interpolated raw `verse`, `reference`, and `customDescription` directly into `altText` and `caption` without stripping C0/C1 control characters or Unicode Bidi overrides/isolates or capping lengths.
**Learning:** On iOS, `IosMediaSharer.swift` embeds `altText` and `caption` into PNG/TIFF/XMP XML metadata and copies them to `UIPasteboard`, so unsanitized C0 control characters (illegal in XML 1.0) and Bidi overrides cross metadata and clipboard boundaries.
**Prevention:** Enforce `Generator.sanitizeText()` with `maxVerseChars`, `maxReferenceChars`, and `maxCustomDescriptionChars` inside `Generator.generateTexts()`.

## 2026-12-05 - Unvalidated File Sharing via fileExists() in IosMediaSharer.shareMediaWithText
**Vulnerability:** `IosMediaSharer.shareMediaWithText()` (`IosMediaSharer.swift`) only checked `FileManager.default.fileExists(atPath:)` before passing `URL(fileURLWithPath:)` to `UIActivityViewController`, without verifying regular-file type, size limits, or media magic bytes (especially when `skipMetadataEmbed: true`).
**Learning:** `FileManager.fileExists(atPath:)` follows symlinks and returns `true` for directories; on iOS, passing an unvalidated file URL to `UIActivityViewController` grants third-party Share Extensions sandbox read tokens. Note also that naive ancestor symlink walks up to `/` fail on iOS because `/var` is a system symlink to `/private/var`.
**Prevention:** Validate share attachments via `IosMediaSharer.isValidShareableMediaFile(atPath:mimeType:)` using `attributesOfItem(atPath:)` (`lstat` + `.typeRegular`), MIME-specific byte limits, and PNG/JPEG/MP4 magic-header checks before presenting `UIActivityViewController`.

## 2026-12-07 - Unbounded Timeout-Less stream.drain() on Oversized Content-Length
**Vulnerability:** `GetBibleAPI._getBoundedResponse()` (`lib/getbible_api.dart`) called `await streamed.stream.drain<void>()` when `contentLength > maxResponseBytes`, without a timeout or byte cap.
**Learning:** `Stream.drain()` reads and discards the entire HTTP body until EOF with no deadline, allowing an upstream/MITM advertising an oversized `Content-Length` that trickles or stalls to hang the request indefinitely despite `.timeout()` around `send()` and `collectChunks()`.
**Prevention:** Cancel the `StreamSubscription` immediately with a bounded `.timeout()` instead of draining oversized HTTP responses.

## 2026-12-14 - Missing Symlink Lineage, Size Bounds & Text Sanitization in OfflineBibleCache
**Vulnerability:** `OfflineBibleCache` (`lib/services/offline_bible_cache.dart`) used `File.exists()`, `readAsString()`, `writeAsString()`, and `delete()` without `hasSymbolicLinkInLineage()`, `followLinks: false`, a maximum chapter file byte bound, or control/Bidi/HTML sanitization on persisted verse strings.
**Learning:** Hardening remote HTTP parsers (`GetBibleAPI`) and media exporters (`MediaExportService`) leaves disk-persisted JSON chapter caches vulnerable to symlink redirection, unbounded reads, and Bidi/control-char injection if local storage helpers omit the shared guards.
**Prevention:** Enforce `hasSymbolicLinkInLineage()`, `FileSystemEntity.type(..., followLinks: false)`, `maxChapterFileBytes`, and `Generator.sanitizeText(GetBibleAPI.cleanVerseText(...), maxLength: ...)` on both cache reads and writes.

## 2026-12-14 - Missing Symlink Lineage, Size Bounds & Finite Clamp Guard in BibleHighlightService
**Vulnerability:** `BibleHighlightService` (`lib/services/bible_highlight_service.dart`) used `File.exists()`, `readAsString()`, and `writeAsString()` without `hasSymbolicLinkInLineage()`, `followLinks: false`, or byte caps, and `loadTypography()` clamped `rawSize` without checking `rawSize.isFinite`.
**Learning:** Hardening `OfflineBibleCache` left sibling local JSON persistence (`BibleHighlightService`) exposed to symlink redirection, unbounded JSON reads, and `NaN` font-size propagation (since `double.nan.clamp(...)` returns `NaN` in Dart).
**Prevention:** Enforce `hasSymbolicLinkInLineage()`, `FileSystemEntity.type(..., followLinks: false)`, explicit JSON byte limits (`16 KB` typography / `512 KB` highlights), and `rawSize.isFinite` checks before `.clamp()`.

## 2026-12-15 - Uncancelled Chunked HTTP Stream Subscriptions on Timeout
**Vulnerability:** `GetBibleAPI._getBoundedResponse()` (`lib/getbible_api.dart`) cancelled the stream subscription on oversized `Content-Length`, but still used `await for` inside `.timeout(timeout)` for chunked responses.
**Learning:** In Dart, `Future.timeout()` around an `await for` stream loop throws `TimeoutException` to the caller without cancelling the underlying `StreamSubscription`, leaving stalled HTTP sockets/streams open in the background.
**Prevention:** Use an explicit `StreamSubscription` + `Completer` in `_getBoundedResponse()` and cancel the subscription in `finally` whenever the stream does not finish normally.

## 2026-12-16 - Unsanitized TTS Scripts/Utterances and Unchecked WAV File Symlinks in TtsService
**Vulnerability:** `TtsService.buildSpokenScript()`, `generateAudio()`, and `speakUtterance()` (`lib/services/tts_service.dart`) passed unsanitized, unbounded text into narration/caption pipelines, while `_isValidAudioFile()`, `_deleteFileQuietly()`, and `generateAudio()` used `File.exists()`, `File.length()`, and `File.delete()` without `hasSymbolicLinkInLineage()`, `followLinks: false`, or an upper WAV byte bound.
**Learning:** Sanitizing `Generator.generateTexts()` and `MediaExportService` left `TtsService` exposed to Bidi/control-char payloads and symlinked temp audio paths.
**Prevention:** Enforce `Generator.sanitizeText()` with `maxVerseChars`/`maxReferenceChars`, `hasSymbolicLinkInLineage()`, `FileSystemEntity.type(..., followLinks: false)`, and `maxValidWavBytes` (`50 MB`) across `TtsService`.
