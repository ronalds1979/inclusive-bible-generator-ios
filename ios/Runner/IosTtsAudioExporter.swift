import AVFoundation
import Flutter
import Foundation

/// Synthesizes `AVSpeechUtterance` audio directly to a standard 16-bit PCM
/// RIFF/WAVE (`.wav`) file on iOS using `AVSpeechSynthesizer.write(_:toBufferCallback:)`.
///
/// Using a dedicated native exporter avoids two upstream `flutter_tts` iOS issues:
/// 1. `AVAudioFile` failing to open `.wav` with non-interleaved Float32 on iOS 17+.
/// 2. `AVSpeechSynthesizer.write` signaling completion via `frameLength == 0`
///    rather than reliably invoking `speechSynthesizer(_:didFinish:)`.
final class IosTtsAudioExporter: NSObject {
  static let channelName = "com.ronalds1979.inclusivebible/tts_exporter"

  /// Safety cap on accumulated PCM samples (~16 MB = ~3 minutes at 44.1 kHz mono).
  private static let maxPcmSamples = 8_000_000

  /// Watchdog timeout if an iOS voice asset fails to emit a terminal zero-length buffer.
  private static let synthesisTimeoutSeconds: TimeInterval = 18.0

  private let lock = NSLock()
  private var activeSynthesizer: AVSpeechSynthesizer?

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "synthesizeToWav":
      guard let args = call.arguments as? [String: Any],
            let text = args["text"] as? String,
            let outputPath = args["outputPath"] as? String,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "text and outputPath are required.",
            details: nil
          )
        )
        return
      }

      let locale = (args["locale"] as? String) ?? "en-US"
      let voiceIdentifier = args["voiceIdentifier"] as? String
      let voiceName = args["voiceName"] as? String
      let flutterRate = (args["rate"] as? Double) ?? 0.42
      let pitch = (args["pitch"] as? Double) ?? 0.95

      synthesizeToWav(
        text: text,
        outputPath: outputPath,
        locale: locale,
        voiceIdentifier: voiceIdentifier,
        voiceName: voiceName,
        flutterRate: flutterRate,
        pitch: pitch,
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func cancelActiveSynthesis() {
    lock.lock()
    let synth = activeSynthesizer
    activeSynthesizer = nil
    lock.unlock()
    synth?.stopSpeaking(at: .immediate)
  }

  private func synthesizeToWav(
    text: String,
    outputPath: String,
    locale: String,
    voiceIdentifier: String?,
    voiceName: String?,
    flutterRate: Double,
    pitch: Double,
    result: @escaping FlutterResult
  ) {
    cancelActiveSynthesis()

    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = Self.resolveVoice(
      locale: locale,
      identifier: voiceIdentifier,
      name: voiceName
    )
    utterance.rate = Self.mapFlutterRateToIos(flutterRate)
    utterance.pitchMultiplier = Float(min(max(pitch, 0.5), 2.0))
    utterance.volume = 1.0

    let synthesizer = AVSpeechSynthesizer()
    lock.lock()
    activeSynthesizer = synthesizer
    lock.unlock()

    var collectedSamples: [Int16] = []
    collectedSamples.reserveCapacity(22050 * 8)
    var detectedSampleRate: UInt32 = 22050
    var completed = false
    let stateLock = NSLock()

    let finishOnce: (String?, FlutterError?) -> Void = { [weak self] path, error in
      stateLock.lock()
      if completed {
        stateLock.unlock()
        return
      }
      completed = true
      stateLock.unlock()

      self?.lock.lock()
      if self?.activeSynthesizer === synthesizer {
        self?.activeSynthesizer = nil
      }
      self?.lock.unlock()

      DispatchQueue.main.async {
        if let error = error {
          result(error)
        } else {
          result(path)
        }
      }
    }

    let timeoutWork = DispatchWorkItem { [weak synthesizer] in
      synthesizer?.stopSpeaking(at: .immediate)
      finishOnce(
        nil,
        FlutterError(
          code: "synth_timeout",
          message: "Timed out synthesizing TTS audio on iOS.",
          details: nil
        )
      )
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + Self.synthesisTimeoutSeconds,
      execute: timeoutWork
    )

    synthesizer.write(utterance) { buffer in
      guard let pcmBuffer = buffer as? AVAudioPCMBuffer else {
        timeoutWork.cancel()
        finishOnce(
          nil,
          FlutterError(
            code: "invalid_buffer",
            message: "Unexpected audio buffer format from AVSpeechSynthesizer.",
            details: nil
          )
        )
        return
      }

      if pcmBuffer.frameLength == 0 {
        timeoutWork.cancel()
        stateLock.lock()
        let samplesSnapshot = collectedSamples
        let sampleRateSnapshot = detectedSampleRate
        stateLock.unlock()

        guard !samplesSnapshot.isEmpty else {
          finishOnce(
            nil,
            FlutterError(
              code: "empty_audio",
              message: "AVSpeechSynthesizer produced zero audio samples.",
              details: nil
            )
          )
          return
        }

        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let wavData = Self.encodePcm16WavData(
              samples: samplesSnapshot,
              sampleRate: sampleRateSnapshot,
              channels: 1
            )
            let outURL = URL(fileURLWithPath: outputPath)
            try? FileManager.default.removeItem(at: outURL)
            try wavData.write(to: outURL, options: .atomic)
            finishOnce(outputPath, nil)
          } catch {
            finishOnce(
              nil,
              FlutterError(
                code: "write_failed",
                message: error.localizedDescription,
                details: nil
              )
            )
          }
        }
        return
      }

      let sr = UInt32(max(8000.0, min(48000.0, pcmBuffer.format.sampleRate)))
      let extracted = Self.extractMonoInt16Samples(from: pcmBuffer)

      stateLock.lock()
      detectedSampleRate = sr
      let remainingCapacity = Self.maxPcmSamples - collectedSamples.count
      if remainingCapacity > 0 && !extracted.isEmpty {
        if extracted.count <= remainingCapacity {
          collectedSamples.append(contentsOf: extracted)
        } else {
          collectedSamples.append(contentsOf: extracted.prefix(remainingCapacity))
        }
      }
      stateLock.unlock()
    }
  }

  static func mapFlutterRateToIos(_ flutterRate: Double) -> Float {
    let clamped = min(max(flutterRate, 0.20), 0.85)
    let normalized = Float(clamped)
    return min(
      max(normalized, AVSpeechUtteranceMinimumSpeechRate),
      AVSpeechUtteranceMaximumSpeechRate
    )
  }

  private static func resolveVoice(
    locale: String,
    identifier: String?,
    name: String?
  ) -> AVSpeechSynthesisVoice? {
    if let id = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
       !id.isEmpty,
       let byId = AVSpeechSynthesisVoice(identifier: id)
    {
      return byId
    }

    let normalizedLocale = locale.replacingOccurrences(of: "_", with: "-")
    let allVoices = AVSpeechSynthesisVoice.speechVoices()

    if let targetName = name?.trimmingCharacters(in: .whitespacesAndNewlines),
       !targetName.isEmpty
    {
      let matching = allVoices.filter {
        $0.name.caseInsensitiveCompare(targetName) == .orderedSame &&
          $0.language.replacingOccurrences(of: "_", with: "-")
            .caseInsensitiveCompare(normalizedLocale) == .orderedSame
      }.sorted { lhs, rhs in
        voiceQualityRank(lhs.quality) > voiceQualityRank(rhs.quality)
      }
      if let best = matching.first {
        return best
      }
    }

    if let byLang = AVSpeechSynthesisVoice(language: normalizedLocale) {
      return byLang
    }
    let langPrefix = String(normalizedLocale.prefix(2)).lowercased()
    return allVoices
      .filter { $0.language.lowercased().hasPrefix(langPrefix) }
      .sorted { voiceQualityRank($0.quality) > voiceQualityRank($1.quality) }
      .first
  }

  private static func voiceQualityRank(_ quality: AVSpeechSynthesisVoiceQuality) -> Int {
    if #available(iOS 16.0, *) {
      if quality == .premium { return 3 }
    }
    if quality == .enhanced { return 2 }
    return 1
  }

  private static func extractMonoInt16Samples(from buffer: AVAudioPCMBuffer) -> [Int16] {
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return [] }
    let channelCount = max(1, Int(buffer.format.channelCount))

    if let floatChannels = buffer.floatChannelData {
      var out = [Int16](repeating: 0, count: frameCount)
      if buffer.format.isInterleaved {
        let interleaved = floatChannels[0]
        for frame in 0..<frameCount {
          var sum: Float = 0
          let base = frame * channelCount
          for ch in 0..<channelCount {
            sum += interleaved[base + ch]
          }
          let avg = max(-1.0, min(1.0, sum / Float(channelCount)))
          out[frame] = Int16((avg * 32767.0).rounded())
        }
      } else {
        let firstChannel = floatChannels[0]
        if channelCount == 1 {
          for frame in 0..<frameCount {
            let clamped = max(-1.0, min(1.0, firstChannel[frame]))
            out[frame] = Int16((clamped * 32767.0).rounded())
          }
        } else {
          for frame in 0..<frameCount {
            var sum: Float = 0
            for ch in 0..<channelCount {
              sum += floatChannels[ch][frame]
            }
            let avg = max(-1.0, min(1.0, sum / Float(channelCount)))
            out[frame] = Int16((avg * 32767.0).rounded())
          }
        }
      }
      return out
    }

    if let int16Channels = buffer.int16ChannelData {
      var out = [Int16](repeating: 0, count: frameCount)
      if buffer.format.isInterleaved {
        let interleaved = int16Channels[0]
        for frame in 0..<frameCount {
          var sum = 0
          let base = frame * channelCount
          for ch in 0..<channelCount {
            sum += Int(interleaved[base + ch])
          }
          out[frame] = Int16(clamping: sum / channelCount)
        }
      } else {
        let firstChannel = int16Channels[0]
        for frame in 0..<frameCount {
          out[frame] = firstChannel[frame]
        }
      }
      return out
    }

    if let int32Channels = buffer.int32ChannelData {
      var out = [Int16](repeating: 0, count: frameCount)
      let firstChannel = int32Channels[0]
      let step = buffer.format.isInterleaved ? channelCount : 1
      for frame in 0..<frameCount {
        let shifted = firstChannel[frame * step] >> 16
        out[frame] = Int16(clamping: shifted)
      }
      return out
    }

    return []
  }

  /// Encodes 16-bit signed PCM samples into a canonical 44-byte RIFF/WAVE container.
  static func encodePcm16WavData(
    samples: [Int16],
    sampleRate: UInt32,
    channels: UInt16
  ) -> Data {
    let bytesPerSample: UInt16 = 2
    let safeChannels = max(UInt16(1), channels)
    let dataSize = UInt32(samples.count) * UInt32(bytesPerSample)
    let riffChunkSize = UInt32(36) &+ dataSize
    let byteRate = sampleRate * UInt32(safeChannels) * UInt32(bytesPerSample)
    let blockAlign = safeChannels * bytesPerSample

    var data = Data(capacity: 44 + Int(dataSize))
    data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
    data.appendLittleEndian(riffChunkSize)
    data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
    data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
    data.appendLittleEndian(UInt32(16))               // PCM fmt chunk size
    data.appendLittleEndian(UInt16(1))                // AudioFormat = 1 (PCM)
    data.appendLittleEndian(safeChannels)
    data.appendLittleEndian(sampleRate)
    data.appendLittleEndian(byteRate)
    data.appendLittleEndian(blockAlign)
    data.appendLittleEndian(UInt16(16))               // BitsPerSample = 16
    data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
    data.appendLittleEndian(dataSize)

    samples.withUnsafeBufferPointer { ptr in
      for sample in ptr {
        data.appendLittleEndian(UInt16(bitPattern: sample))
      }
    }
    return data
  }
}

private extension Data {
  mutating func appendLittleEndian(_ value: UInt16) {
    var le = value.littleEndian
    Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
  }

  mutating func appendLittleEndian(_ value: UInt32) {
    var le = value.littleEndian
    Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
  }
}
