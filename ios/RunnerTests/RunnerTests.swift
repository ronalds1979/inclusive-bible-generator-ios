import Flutter
import UIKit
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
}
