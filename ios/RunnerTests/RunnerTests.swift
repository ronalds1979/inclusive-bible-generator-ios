import AVFoundation
import CoreGraphics
import Flutter
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testWavHeaderEncodingProducesCanonicalPcm16WaveContainer() {
    let samples: [Int16] = [0, 16384, -16384, 32767, -32768]
    let wav = IosTtsAudioExporter.encodePcm16WavData(
      samples: samples,
      sampleRate: 22050,
      channels: 1
    )

    XCTAssertEqual(wav.count, 44 + samples.count * 2)
    XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
    XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
    XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
    XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
  }

  func testNarratorFiltersRoboticEloquenceAndNoveltyVoices() {
    XCTAssertTrue(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.eloquence.en-US.Eddy",
        name: "Eddy"
      )
    )
    XCTAssertTrue(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.eloquence.pt-BR.Rocko",
        name: "Rocko"
      )
    )
    XCTAssertTrue(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.speech.synthesis.voice.Fred",
        name: "Fred"
      )
    )
    XCTAssertTrue(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.voice.custom",
        name: "Any",
        isNoveltyTrait: true
      )
    )
    XCTAssertFalse(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.voice.enhanced.en-US.Ava",
        name: "Ava"
      )
    )
    XCTAssertFalse(
      IosTtsAudioExporter.isRoboticOrNoveltyVoice(
        identifier: "com.apple.voice.enhanced.pt-BR.Felipe",
        name: "Felipe"
      )
    )
  }

  func testNarratorRateMappingAndSegmentedDocumentaryPauses() {
    let mappedDefault = IosTtsAudioExporter.mapFlutterRateToIos(0.42)
    XCTAssertGreaterThanOrEqual(mappedDefault, 0.45)
    XCTAssertLessThanOrEqual(mappedDefault, 0.50)

    let segments = IosTtsAudioExporter.splitNarrationSegments(
      referenceText: "Psalm, chapter 23, verse 1",
      verseText: "The Lord is my shepherd. I shall not want."
    )
    XCTAssertEqual(segments.count, 3)
    XCTAssertEqual(segments[0].text, "Psalm, chapter 23, verse 1.")
    XCTAssertEqual(segments[0].pauseAfterSeconds, 0.60, accuracy: 0.001)
    XCTAssertEqual(segments[1].text, "The Lord is my shepherd.")
    XCTAssertEqual(segments[1].pauseAfterSeconds, 0.36, accuracy: 0.001)
    XCTAssertEqual(segments[2].text, "I shall not want.")
    XCTAssertEqual(segments[2].pauseAfterSeconds, 0.0, accuracy: 0.001)
  }

  func testNarratorMasteringProducesFinitePeakLimitedPcm16Samples() {
    let sampleRate = 22050.0
    var input = [Float](repeating: 0.0, count: 4410)
    for i in 0..<input.count {
      // Simulate raw quiet + harsh 3.1kHz speech signal
      let t = Double(i) / sampleRate
      input[i] = Float(0.08 * sin(2.0 * .pi * 220.0 * t) + 0.05 * sin(2.0 * .pi * 3100.0 * t))
    }

    let mastered = IosTtsAudioExporter.masterNarratorSamples(
      input,
      sampleRate: sampleRate,
      isMaleFallback: false
    )
    XCTAssertEqual(mastered.count, input.count)
    let peak = mastered.map { abs(Int($0)) }.max() ?? 0
    XCTAssertGreaterThan(peak, 2000)
    XCTAssertLessThanOrEqual(peak, Int((0.92 * 32767.0).rounded()))
  }

  func testMediaSharerEmbedsPngAccessibilityDescriptionMetadata() throws {
    let tempDir = FileManager.default.temporaryDirectory
    let pngURL = tempDir.appendingPathComponent("test_alt_\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: pngURL) }

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
      data: nil,
      width: 16,
      height: 16,
      bitsPerComponent: 8,
      bytesPerRow: 64,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cgImage = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(
            pngURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
          )
    else {
      XCTFail("Failed to create test PNG image")
      return
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    XCTAssertTrue(CGImageDestinationFinalize(dest))

    let expectedAlt = "Golden sunrise behind mountains. Text on image: \"Be still.\" — Psalm 46:10."
    let embedded = IosMediaSharer.embedPngAccessibilityMetadata(
      imagePath: pngURL.path,
      altText: expectedAlt,
      caption: "📖 Psalm 46:10",
      title: "Psalm 46:10"
    )
    XCTAssertTrue(embedded)

    guard let source = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let pngDict = props[kCGImagePropertyPNGDictionary] as? [CFString: Any]
    else {
      XCTFail("Failed to read PNG metadata properties back")
      return
    }
    XCTAssertEqual(pngDict[kCGImagePropertyPNGDescription] as? String, expectedAlt)
  }

  func testMediaSharerBuildsCanonicalActivityItemsWithFileUrlAndFullText() {
    let fileURL = URL(fileURLWithPath: "/tmp/verse_sample.png")
    let fullText = "📖 Psalm 23:1\n\nAlt-Text: Calm waters."
    let items = IosMediaSharer.buildActivityItems(
      fileURL: fileURL,
      text: fullText,
      subject: "Psalm 23:1"
    )

    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(items[0] as? URL, fileURL)
    guard let textSource = items[1] as? UIActivityItemSource else {
      XCTFail("Expected UIActivityItemSource as second item")
      return
    }
    let dummyVC = UIActivityViewController(activityItems: [], applicationActivities: nil)
    XCTAssertEqual(textSource.activityViewControllerPlaceholderItem(dummyVC) as? String, fullText)
    XCTAssertEqual(
      textSource.activityViewController(dummyVC, itemForActivityType: .message) as? String,
      fullText
    )
    XCTAssertEqual(
      textSource.activityViewController?(dummyVC, subjectForActivityType: .mail),
      "Psalm 23:1"
    )
  }

  func testVideoMuxerAlignsDimensionsAndValidatesImageMagicBytes() {
    XCTAssertEqual(VerseVideoMuxer.alignTo16(1), 16)
    XCTAssertEqual(VerseVideoMuxer.alignTo16(1080), 1088)
    XCTAssertEqual(VerseVideoMuxer.alignTo16(1280), 1280)

    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let jpegHeader = Data([0xFF, 0xD8, 0xFF, 0xE0])
    let heicHeader = Data([
      0x00, 0x00, 0x00, 0x18,
      0x66, 0x74, 0x79, 0x70, // "ftyp"
      0x68, 0x65, 0x69, 0x63, // "heic"
    ])
    let svgPayload = Data("<?xml version=\"1.0\"?><svg></svg>".utf8)

    XCTAssertTrue(VerseVideoMuxer.hasValidImageHeader(pngHeader))
    XCTAssertTrue(VerseVideoMuxer.hasValidImageHeader(jpegHeader))
    XCTAssertTrue(VerseVideoMuxer.hasValidImageHeader(heicHeader))
    XCTAssertFalse(VerseVideoMuxer.hasValidImageHeader(svgPayload))
  }

  func testOnDeviceImageDescriberSynthesizesLocalizedAltText() {
    let profile = OnDeviceImageDescriber.SceneProfile(
      lighting: .balancedNatural,
      palette: .goldenWarm,
      matchedThemes: ["horizon"]
    )

    let en = OnDeviceImageDescriber.composeLocalizedDescription(profile: profile, language: "en")
    let pt = OnDeviceImageDescriber.composeLocalizedDescription(profile: profile, language: "pt-BR")
    let es = OnDeviceImageDescriber.composeLocalizedDescription(profile: profile, language: "es")

    XCTAssertTrue(en.contains("horizon"))
    XCTAssertTrue(pt.contains("horizonte"))
    XCTAssertTrue(es.contains("horizonte"))
  }

  func testVideoMuxerBuildsQuickTimeAccessibilityMetadata() {
    let items = VerseVideoMuxer.makeAccessibilityMetadata(
      description: "Warm rustic wooden table with bread. Text on image: \"The Lord is my shepherd.\" — Psalm 23:1.",
      title: "Psalm 23:1",
      languageCode: "en_US"
    )

    XCTAssertEqual(items.count, 3)
    let identifiers = Set(items.compactMap(\.identifier))
    XCTAssertTrue(identifiers.contains(.quickTimeMetadataAccessibilityDescription))
    XCTAssertTrue(identifiers.contains(.commonIdentifierTitle))
    XCTAssertTrue(identifiers.contains(.commonIdentifierDescription))
  }

  func testVideoMuxerSplitsTimedCaptionSegments() {
    let longScript =
      "Psalm 23:1-2 — The Lord is my shepherd; I shall not want. He makes me lie down in green pastures, and leads me beside quiet waters."
    let cues = VerseVideoMuxer.splitCaptionSegments(caption: longScript, totalDuration: 8.0)

    XCTAssertGreaterThanOrEqual(cues.count, 2)
    let totalCueDuration = cues.reduce(0.0) { $0 + $1.duration }
    XCTAssertEqual(totalCueDuration, 8.0, accuracy: 0.01)
    XCTAssertEqual(cues.first?.start ?? -1.0, 0.0, accuracy: 0.001)
  }

  func testMediaSharerValidatesRegularMediaFilesAndRejectsSymlinksAndNonMedia() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("sentinel_share_\(UUID().uuidString)")
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let pngURL = tempDir.appendingPathComponent("valid.png")
    try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: pngURL)
    let mp4URL = tempDir.appendingPathComponent("valid.mp4")
    try Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]).write(to: mp4URL)
    let textURL = tempDir.appendingPathComponent("secret.json")
    try Data("{\"secret\":true}".utf8).write(to: textURL)
    let linkURL = tempDir.appendingPathComponent("link.png")
    try fm.createSymbolicLink(at: linkURL, withDestinationURL: pngURL)

    XCTAssertTrue(IosMediaSharer.isValidShareableMediaFile(atPath: pngURL.path, mimeType: "image/png"))
    XCTAssertTrue(IosMediaSharer.isValidShareableMediaFile(atPath: mp4URL.path, mimeType: "video/mp4"))
    XCTAssertFalse(IosMediaSharer.isValidShareableMediaFile(atPath: linkURL.path, mimeType: "image/png"))
    XCTAssertFalse(IosMediaSharer.isValidShareableMediaFile(atPath: tempDir.path, mimeType: "image/png"))
    XCTAssertFalse(IosMediaSharer.isValidShareableMediaFile(atPath: textURL.path, mimeType: "image/png"))
    XCTAssertFalse(IosMediaSharer.isValidShareableMediaFile(atPath: pngURL.path, mimeType: "application/octet-stream"))
  }
}
