import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Flutter
import Foundation
import ImageIO
import UIKit

/// Combines a still PNG/JPEG/WebP/HEIC verse card image and a synthesized TTS
/// audio file (`.wav`, `.caf`, or `.m4a`) into a single H.264 + AAC `.mp4` video
/// using Apple's built-in `AVAssetWriter` and `AVAssetReader` (zero third-party
/// dependencies).
///
/// Exporting a single `video/mp4` attachment ensures iMessage, WhatsApp,
/// Instagram, and Telegram preserve the visual verse card, spoken narration,
/// and accompanying Alt-Text/caption together.
enum VerseVideoMuxer {
  static let channelName = "com.ronalds1979.inclusivebible/media_muxer"

  private static let maxImageBytes: UInt64 = 20 * 1024 * 1024
  private static let maxImageDimension: Int = 16_384
  private static let maxImagePixels: Int = 64_000_000
  private static let maxVideoDimension: Int = 1280
  private static let videoFps: Int32 = 5
  private static let videoBitrate: Int = 1_500_000
  private static let tailPaddingSeconds: Double = 0.30
  private static let minValidAudioBytes: UInt64 = 44
  private static let maxAudioBytes: UInt64 = 50 * 1024 * 1024
  private static let minValidMp4Bytes: UInt64 = 1024

  enum MuxError: LocalizedError {
    case invalidImage(String)
    case invalidAudio(String)
    case writerFailed(String)

    var errorDescription: String? {
      switch self {
      case .invalidImage(let msg), .invalidAudio(let msg), .writerFailed(let msg):
        return msg
      }
    }
  }

  static func alignTo16(_ value: Int) -> Int {
    let aligned = ((value + 8) / 16) * 16
    return max(16, aligned)
  }

  /// Validates PNG, JPEG, WebP, or HEIC/HEIF magic bytes before decoding.
  static func hasValidImageHeader(_ data: Data) -> Bool {
    let bytes = [UInt8](data.prefix(16))
    if bytes.count >= 4 &&
      bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
    {
      return true // PNG
    }
    if bytes.count >= 3 &&
      bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
    {
      return true // JPEG
    }
    if bytes.count >= 12 &&
      bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
      bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50
    {
      return true // WebP
    }
    if bytes.count >= 12 &&
      bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70
    {
      let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
      let allowedBrands: Set<String> = ["heic", "heix", "hevc", "hevx", "mif1", "msf1"]
      if allowedBrands.contains(brand) {
        return true // HEIC / HEIF
      }
    }
    return false
  }

  static func makeAccessibilityMetadata(
    description: String?,
    title: String?,
    languageCode: String?
  ) -> [AVMetadataItem] {
    var items: [AVMetadataItem] = []
    let normalizedLocale: Locale? = {
      guard let raw = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
      else { return nil }
      return Locale(identifier: raw.replacingOccurrences(of: "_", with: "-"))
    }()

    if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanTitle.isEmpty
    {
      let titleItem = AVMutableMetadataItem()
      titleItem.identifier = .commonIdentifierTitle
      titleItem.value = cleanTitle as NSString
      titleItem.dataType = kCMMetadataBaseDataType_UTF8 as String
      if let normalizedLocale = normalizedLocale {
        titleItem.locale = normalizedLocale
      }
      items.append(titleItem)
    }

    if let cleanDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanDesc.isEmpty
    {
      let a11yItem = AVMutableMetadataItem()
      a11yItem.identifier = .quickTimeMetadataAccessibilityDescription
      a11yItem.value = cleanDesc as NSString
      a11yItem.dataType = kCMMetadataBaseDataType_UTF8 as String
      if let normalizedLocale = normalizedLocale {
        a11yItem.locale = normalizedLocale
      }
      items.append(a11yItem)

      let descItem = AVMutableMetadataItem()
      descItem.identifier = .commonIdentifierDescription
      descItem.value = cleanDesc as NSString
      descItem.dataType = kCMMetadataBaseDataType_UTF8 as String
      if let normalizedLocale = normalizedLocale {
        descItem.locale = normalizedLocale
      }
      items.append(descItem)
    }

    return items
  }

  /// Splits a spoken verse transcript into proportional timed caption cues across `totalDuration`.
  static func splitCaptionSegments(
    caption: String?,
    totalDuration: Double
  ) -> [(start: Double, duration: Double, text: String)] {
    guard let raw = caption?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty,
          totalDuration > 0.05
    else {
      return []
    }

    let words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return [] }

    var chunks: [String] = []
    var current = ""
    for word in words {
      let candidate = current.isEmpty ? word : "\(current) \(word)"
      if candidate.count > 68 && !current.isEmpty {
        chunks.append(current)
        current = word
      } else {
        current = candidate
      }
    }
    if !current.isEmpty {
      chunks.append(current)
    }

    let totalChars = max(1, chunks.reduce(0) { $0 + $1.count })
    var cursor: Double = 0.0
    var segments: [(start: Double, duration: Double, text: String)] = []
    for (idx, chunk) in chunks.enumerated() {
      let isLast = idx == chunks.count - 1
      let dur = isLast
        ? max(0.05, totalDuration - cursor)
        : max(0.10, totalDuration * (Double(chunk.count) / Double(totalChars)))
      segments.append((start: cursor, duration: dur, text: chunk))
      cursor += dur
    }
    return segments
  }

  private static func makeTimedCaptionFormatDescription() -> CMFormatDescription? {
    let spec: [String: Any] = [
      kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
        AVMetadataIdentifier.commonIdentifierDescription.rawValue,
      kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
        kCMMetadataBaseDataType_UTF8 as String,
    ]
    var descOut: CMFormatDescription?
    let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
      allocator: kCFAllocatorDefault,
      metadataType: kCMMetadataFormatType_Boxed,
      metadataSpecifications: [spec] as CFArray,
      formatDescriptionOut: &descOut
    )
    return status == noErr ? descOut : nil
  }

  static func muxImageAndAudio(
    imagePath: String,
    audioPath: String,
    outputPath: String,
    accessibilityDescription: String? = nil,
    title: String? = nil,
    languageCode: String? = nil,
    spokenCaption: String? = nil,
    completion: @escaping (Result<String, Error>) -> Void
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let fm = FileManager.default
      let outURL = URL(fileURLWithPath: outputPath)
      if let outAttrs = try? fm.attributesOfItem(atPath: outputPath),
         (outAttrs[.type] as? FileAttributeType) == .typeSymbolicLink
      {
        completion(.failure(MuxError.writerFailed("Refusing to write MP4 through symbolic link.")))
        return
      }
      try? fm.removeItem(at: outURL)

      do {
        let imageURL = URL(fileURLWithPath: imagePath)
        let audioURL = URL(fileURLWithPath: audioPath)

        // 🛡️ Sentinel: Reject symlinks and enforce strict byte bounds on both image and audio inputs
        guard let imgAttrs = try? fm.attributesOfItem(atPath: imagePath),
              (imgAttrs[.type] as? FileAttributeType) != .typeSymbolicLink,
              let imgSize = imgAttrs[.size] as? UInt64,
              imgSize > 0,
              imgSize <= maxImageBytes
        else {
          throw MuxError.invalidImage("Image file is missing, symlinked, empty, or exceeds 20 MB.")
        }

        let headerHandle = try FileHandle(forReadingFrom: imageURL)
        let headerData = try headerHandle.read(upToCount: 16) ?? Data()
        try? headerHandle.close()
        guard hasValidImageHeader(headerData) else {
          throw MuxError.invalidImage("Unsupported or invalid image file header.")
        }

        guard let audioAttrs = try? fm.attributesOfItem(atPath: audioPath),
              (audioAttrs[.type] as? FileAttributeType) != .typeSymbolicLink,
              let audioSize = audioAttrs[.size] as? UInt64,
              audioSize > minValidAudioBytes,
              audioSize <= maxAudioBytes
        else {
          throw MuxError.invalidAudio("Audio file is missing, symlinked, empty, or exceeds 50 MB.")
        }

        let (cgImage, targetWidth, targetHeight) = try loadScaledOrientedImage(url: imageURL)

        let audioAsset = AVURLAsset(url: audioURL)
        let audioTracks = audioAsset.tracks(withMediaType: .audio)
        guard let sourceAudioTrack = audioTracks.first else {
          throw MuxError.invalidAudio("No readable audio track found in \(audioURL.lastPathComponent).")
        }

        let audioDurationSec = CMTimeGetSeconds(audioAsset.duration)
        guard audioDurationSec.isFinite && audioDurationSec > 0.01 else {
          throw MuxError.invalidAudio("Audio duration is zero or invalid.")
        }

        let totalDurationSec = audioDurationSec + tailPaddingSeconds
        let totalFrames = max(2, Int(ceil(totalDurationSec * Double(videoFps))))

        let assetReader = try AVAssetReader(asset: audioAsset)
        let readerOutputSettings: [String: Any] = [
          AVFormatIDKey: kAudioFormatLinearPCM,
          AVLinearPCMBitDepthKey: 16,
          AVLinearPCMIsBigEndianKey: false,
          AVLinearPCMIsFloatKey: false,
          AVLinearPCMIsNonInterleaved: false,
        ]
        let audioReaderOutput = AVAssetReaderTrackOutput(
          track: sourceAudioTrack,
          outputSettings: readerOutputSettings
        )
        audioReaderOutput.alwaysCopiesSampleData = false
        guard assetReader.canAdd(audioReaderOutput) else {
          throw MuxError.invalidAudio("Cannot attach PCM audio reader output.")
        }
        assetReader.add(audioReaderOutput)

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let metadataItems = makeAccessibilityMetadata(
          description: accessibilityDescription,
          title: title,
          languageCode: languageCode
        )
        if !metadataItems.isEmpty {
          writer.metadata = metadataItems
        }
        let videoSettings: [String: Any] = [
          AVVideoCodecKey: AVVideoCodecType.h264,
          AVVideoWidthKey: targetWidth,
          AVVideoHeightKey: targetHeight,
          AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: videoBitrate,
            AVVideoMaxKeyFrameIntervalKey: Int(videoFps) * 2,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
          ],
        ]
        let videoInput = AVAssetWriterInput(
          mediaType: .video,
          outputSettings: videoSettings
        )
        videoInput.expectsMediaDataInRealTime = false

        let pixelBufferAttributes: [String: Any] = [
          kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
          kCVPixelBufferWidthKey as String: targetWidth,
          kCVPixelBufferHeightKey as String: targetHeight,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
          assetWriterInput: videoInput,
          sourcePixelBufferAttributes: pixelBufferAttributes
        )
        guard writer.canAdd(videoInput) else {
          throw MuxError.writerFailed("Cannot add H.264 video input to MP4 writer.")
        }
        writer.add(videoInput)

        var sourceSampleRate: Double = 22_050
        var sourceChannels: Int = 1
        if let desc = sourceAudioTrack.formatDescriptions.first {
          let fmtDesc = desc as! CMAudioFormatDescription
          if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc)?.pointee {
            if asbd.mSampleRate >= 8000 && asbd.mSampleRate <= 48000 {
              sourceSampleRate = asbd.mSampleRate
            }
            sourceChannels = min(max(Int(asbd.mChannelsPerFrame), 1), 2)
          }
        }

        let audioBitrate = 128_000
        let audioWriterSettings: [String: Any] = [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVSampleRateKey: sourceSampleRate,
          AVNumberOfChannelsKey: sourceChannels,
          AVEncoderBitRateKey: audioBitrate,
        ]
        let audioInput = AVAssetWriterInput(
          mediaType: .audio,
          outputSettings: audioWriterSettings
        )
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
          throw MuxError.writerFailed("Cannot add AAC audio input to MP4 writer.")
        }
        writer.add(audioInput)

        let captionCues = splitCaptionSegments(
          caption: spokenCaption,
          totalDuration: totalDurationSec
        )
        var timedMetadataAdaptor: AVAssetWriterInputMetadataAdaptor?
        var timedMetadataInput: AVAssetWriterInput?
        if !captionCues.isEmpty, let metaFormat = makeTimedCaptionFormatDescription() {
          let metaInput = AVAssetWriterInput(
            mediaType: .metadata,
            outputSettings: nil,
            sourceFormatHint: metaFormat
          )
          metaInput.expectsMediaDataInRealTime = false
          if writer.canAdd(metaInput) {
            writer.add(metaInput)
            timedMetadataInput = metaInput
            timedMetadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaInput)
          }
        }

        guard assetReader.startReading() else {
          throw MuxError.invalidAudio(
            assetReader.error?.localizedDescription ?? "Failed to start reading audio file."
          )
        }
        guard writer.startWriting() else {
          throw MuxError.writerFailed(
            writer.error?.localizedDescription ?? "Failed to start MP4 writer."
          )
        }
        writer.startSession(atSourceTime: .zero)

        if let metaAdaptor = timedMetadataAdaptor, let metaInput = timedMetadataInput {
          let normalizedLocale: Locale? = {
            guard let raw = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            return Locale(identifier: raw.replacingOccurrences(of: "_", with: "-"))
          }()
          for cue in captionCues where metaInput.isReadyForMoreMediaData {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierDescription
            item.value = cue.text as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            if let normalizedLocale = normalizedLocale {
              item.locale = normalizedLocale
            }
            let range = CMTimeRange(
              start: CMTime(seconds: cue.start, preferredTimescale: 600),
              duration: CMTime(seconds: cue.duration, preferredTimescale: 600)
            )
            let group = AVTimedMetadataGroup(items: [item], timeRange: range)
            _ = metaAdaptor.append(group)
          }
          metaInput.markAsFinished()
        }

        let dispatchGroup = DispatchGroup()
        var videoWriteError: Error?

        dispatchGroup.enter()
        let videoQueue = DispatchQueue(label: "com.ronalds1979.inclusivebible.mux.video")
        var frameIndex = 0
        videoInput.requestMediaDataWhenReady(on: videoQueue) {
          while videoInput.isReadyForMoreMediaData {
            if frameIndex >= totalFrames {
              videoInput.markAsFinished()
              dispatchGroup.leave()
              return
            }
            let progress = Double(frameIndex) / Double(max(1, totalFrames - 1))
            let timeSec = Double(frameIndex) / Double(videoFps)
            let activeCaption: String? = captionForTime(cues: captionCues, timeSec: timeSec)
            let frameBuffer: CVPixelBuffer
            do {
              frameBuffer = try makePixelBuffer(
                from: cgImage,
                pool: adaptor.pixelBufferPool,
                width: targetWidth,
                height: targetHeight,
                progress: progress,
                captionCue: activeCaption
              )
            } catch {
              videoWriteError = error
              videoInput.markAsFinished()
              dispatchGroup.leave()
              return
            }
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: videoFps)
            if !adaptor.append(frameBuffer, withPresentationTime: pts) {
              videoWriteError = writer.error ?? MuxError.writerFailed("Failed appending video frame.")
              videoInput.markAsFinished()
              dispatchGroup.leave()
              return
            }
            frameIndex += 1
          }
        }

        dispatchGroup.enter()
        let audioQueue = DispatchQueue(label: "com.ronalds1979.inclusivebible.mux.audio")
        audioInput.requestMediaDataWhenReady(on: audioQueue) {
          while audioInput.isReadyForMoreMediaData {
            if let sampleBuffer = audioReaderOutput.copyNextSampleBuffer() {
              if !audioInput.append(sampleBuffer) {
                audioInput.markAsFinished()
                dispatchGroup.leave()
                return
              }
            } else {
              audioInput.markAsFinished()
              dispatchGroup.leave()
              return
            }
          }
        }

        dispatchGroup.wait()

        if let videoWriteError = videoWriteError {
          writer.cancelWriting()
          assetReader.cancelReading()
          throw videoWriteError
        }

        let finishSemaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
          finishSemaphore.signal()
        }
        finishSemaphore.wait()

        guard writer.status == .completed else {
          throw MuxError.writerFailed(
            writer.error?.localizedDescription ?? "AVAssetWriter did not complete cleanly."
          )
        }

        guard let outAttrs = try? fm.attributesOfItem(atPath: outputPath),
              let outSize = outAttrs[.size] as? UInt64,
              outSize > minValidMp4Bytes
        else {
          throw MuxError.writerFailed("Muxed MP4 output is missing or truncated.")
        }

        completion(.success(outputPath))
      } catch {
        try? fm.removeItem(at: outURL)
        completion(.failure(error))
      }
    }
  }

  private static func loadScaledOrientedImage(
    url: URL
  ) throws -> (CGImage, Int, Int) {
    guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
          let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
          let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
          rawWidth > 0,
          rawHeight > 0,
          rawWidth <= maxImageDimension,
          rawHeight <= maxImageDimension,
          rawWidth <= maxImagePixels / rawHeight
    else {
      throw MuxError.invalidImage("Invalid or unsafe image dimensions.")
    }

    let thumbOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxVideoDimension,
    ]
    guard let orientedCg = CGImageSourceCreateThumbnailAtIndex(
      imageSource,
      0,
      thumbOptions as CFDictionary
    ) else {
      throw MuxError.invalidImage("Could not decode image thumbnail.")
    }

    let scale = min(
      1.0,
      Double(maxVideoDimension) / Double(max(orientedCg.width, orientedCg.height))
    )
    let targetWidth = alignTo16(Int((Double(orientedCg.width) * scale).rounded()))
    let targetHeight = alignTo16(Int((Double(orientedCg.height) * scale).rounded()))
    return (orientedCg, targetWidth, targetHeight)
  }

  private static func captionForTime(
    cues: [(start: Double, duration: Double, text: String)],
    timeSec: Double
  ) -> String? {
    guard !cues.isEmpty else { return nil }
    var chosen = cues[0].text
    for cue in cues {
      if cue.start <= timeSec {
        chosen = cue.text
      } else {
        break
      }
    }
    return chosen
  }

  private static func makePixelBuffer(
    from cgImage: CGImage,
    pool: CVPixelBufferPool? = nil,
    width: Int,
    height: Int,
    progress: Double = 0.0,
    captionCue: String? = nil
  ) throws -> CVPixelBuffer {
    var pixelBufferOut: CVPixelBuffer?
    let status: CVReturn
    if let pool = pool {
      status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
    } else {
      let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
      ]
      status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32ARGB,
        attrs as CFDictionary,
        &pixelBufferOut
      )
    }
    guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
      throw MuxError.writerFailed("Failed creating CVPixelBuffer (\(status)).")
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
      throw MuxError.writerFailed("CVPixelBuffer base address unavailable.")
    }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
      data: baseAddress,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
    ) else {
      throw MuxError.writerFailed("Could not initialize CGContext for video frame.")
    }

    context.setFillColor(UIColor.black.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .high
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    // Draw subtle high-contrast narration progress bar along bottom edge (Deaf/HoH & muted-feed cue)
    let clampedProgress = min(max(progress, 0.0), 1.0)
    let barHeight = max(6, height / 120)
    context.setFillColor(UIColor(white: 0.0, alpha: 0.42).cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: barHeight))
    let fillWidth = max(Int((Double(width) * clampedProgress).rounded()), clampedProgress > 0 ? 4 : 0)
    if fillWidth > 0 {
      context.setFillColor(UIColor(white: 1.0, alpha: 0.92).cgColor)
      context.fill(CGRect(x: 0, y: 0, width: fillWidth, height: barHeight))
    }

    // Burn in high-contrast synced caption pill above the progress bar so
    // Deaf/HoH users and muted-feed viewers see captions on every social app.
    if let cue = captionCue?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cue.isEmpty
    {
      drawCaptionOverlay(
        in: context,
        width: CGFloat(width),
        height: CGFloat(height),
        barHeight: CGFloat(barHeight),
        captionCue: cue
      )
    }
    return pixelBuffer
  }

  private static func drawCaptionOverlay(
    in context: CGContext,
    width: CGFloat,
    height: CGFloat,
    barHeight: CGFloat,
    captionCue: String
  ) {
    let textSize = min(max(min(width, height) * 0.036, 18.0), 34.0)
    let horizontalMargin = width * 0.05
    let innerPadX = textSize * 0.85
    let innerPadY = textSize * 0.55
    let maxTextWidth = max(40.0, width - 2.0 * horizontalMargin - 2.0 * innerPadX)

    let font = UIFont.systemFont(ofSize: textSize, weight: .bold)
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineBreakMode = .byTruncatingTail
    paragraph.lineSpacing = textSize * 0.15

    let attrs: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: UIColor.white,
      .paragraphStyle: paragraph,
    ]

    let maxTextHeight = font.lineHeight * 2.35
    let attributed = NSAttributedString(string: captionCue, attributes: attrs)
    let measured = attributed.boundingRect(
      with: CGSize(width: maxTextWidth, height: maxTextHeight),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    )
    let textHeight = min(ceil(measured.height), ceil(maxTextHeight))
    let boxHeight = textHeight + innerPadY * 2.0
    let bottomMargin = max(barHeight + 12.0, height * 0.04)

    // Flip into UIKit top-left coordinates for rounded rect & NSAttributedString drawing.
    context.saveGState()
    context.translateBy(x: 0, y: height)
    context.scaleBy(x: 1.0, y: -1.0)
    UIGraphicsPushContext(context)

    let boxRect = CGRect(
      x: horizontalMargin,
      y: height - bottomMargin - boxHeight,
      width: width - 2.0 * horizontalMargin,
      height: boxHeight
    )
    let pillPath = UIBezierPath(
      roundedRect: boxRect,
      cornerRadius: textSize * 0.45
    )
    UIColor(red: 16.0 / 255.0, green: 16.0 / 255.0, blue: 20.0 / 255.0, alpha: 0.84).setFill()
    pillPath.fill()

    let textRect = CGRect(
      x: boxRect.minX + innerPadX,
      y: boxRect.minY + innerPadY,
      width: maxTextWidth,
      height: textHeight
    )
    attributed.draw(
      with: textRect,
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    )

    UIGraphicsPopContext()
    context.restoreGState()
  }
}
