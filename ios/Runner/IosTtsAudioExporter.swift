import AVFoundation
import Flutter
import Foundation

/// Unified native iOS Narrator Engine & deterministic 16-bit PCM WAV exporter.
///
/// Addresses all iOS/iPadOS TTS naturalness issues:
/// 1. Filters out robotic 1990s Eloquence (`com.apple.eloquence.*`) and
///    MacinTalk/novelty voices (`voiceTraits.contains(.isNoveltyVoice)`) so
///    stock iOS devices never fall back to Eddy/Rocko/Fred/Ralph.
/// 2. Selects curated natural narrator voices for Male & Female in EN, PT-BR,
///    and ES, prioritizing `.premium` > Siri > `.enhanced` > natural `.default`.
/// 3. Uses natural narrator speech cadence (`0.47` baseline) and natural pitch
///    (`1.0` default) with segmented documentary pauses (`0.60s` after reference,
///    `0.36s` between sentences) and `prefersAssistiveTechnologySettings = false`.
/// 4. Applies broadcast narrator mastering DSP (80 Hz HPF, warm 190 Hz shelf,
///    3.1 kHz nasal/metallic tame, 6.8 kHz de-ess, RMS normalization, soft-knee
///    peak limiting, and clean fades) to exported PCM16 WAV files.
final class IosTtsAudioExporter: NSObject, AVSpeechSynthesizerDelegate {
  static let channelName = "com.ronalds1979.inclusivebible/tts_exporter"

  /// Safety cap on accumulated PCM samples (~16 MB = ~3 minutes at 44.1 kHz mono).
  private static let maxPcmSamples = 8_000_000

  /// Watchdog timeout per utterance segment if a voice asset stalls.
  private static let segmentTimeoutSeconds: TimeInterval = 18.0

  private static let noveltyVoiceNames: Set<String> = [
    "eddy", "flo", "grandma", "grandpa", "reed", "rocko", "sandy", "shelley",
    "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
    "deranged", "fred", "good news", "hysterical", "jester", "junior",
    "kathy", "organ", "pipe organ", "princess", "ralph", "superstar",
    "trinoids", "whisper", "wobble", "zarvox",
  ]

  private static let curatedNarrators: [String: [String: [String]]] = [
    "en": [
      "Female": [
        "zoe", "ava", "allison", "stephanie", "serena", "kate",
        "samantha", "susan", "nicky", "karen", "moira", "tessa",
      ],
      "Male": [
        "evan", "nathan", "tom", "jamie", "oliver", "daniel",
        "arthur", "aaron", "lee", "gordon", "rishi",
      ],
    ],
    "pt": [
      "Female": ["luciana", "fernanda", "joana", "catarina"],
      "Male": ["felipe", "joaquim", "cristiano"],
    ],
    "es": [
      "Female": [
        "mónica", "monica", "marisol", "paulina", "jimena",
        "soledad", "isabela", "francisca", "angélica", "angelica",
      ],
      "Male": ["jorge", "juan", "carlos", "diego", "pablo"],
    ],
  ]

  private static let knownMaleNames: Set<String> = Set(
    curatedNarrators.values.flatMap { $0["Male"] ?? [] }
  )
  private static let knownFemaleNames: Set<String> = Set(
    curatedNarrators.values.flatMap { $0["Female"] ?? [] }
  )

  private weak var channel: FlutterMethodChannel?
  private let lock = NSLock()
  private var activeWriteSynthesizer: AVSpeechSynthesizer?
  private var activePreviewSynthesizer: AVSpeechSynthesizer?
  private var previewFullText: String = ""
  private var previewSegmentOffsets: [ObjectIdentifier: Int] = [:]
  private var previewFinalUtteranceId: ObjectIdentifier?
  private var previewCompletion: ((Bool) -> Void)?

  init(channel: FlutterMethodChannel? = nil) {
    self.channel = channel
    super.init()
  }

  func attachChannel(_ channel: FlutterMethodChannel) {
    self.channel = channel
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getNaturalVoices":
      result(Self.naturalVoicesPayload())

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

      let referenceText = args["referenceText"] as? String
      let verseText = args["verseText"] as? String
      let locale = (args["locale"] as? String) ?? "en-US"
      let gender = (args["gender"] as? String) ?? "Female"
      let isGenderFallback = (args["isGenderFallback"] as? Bool) ?? false
      let voiceIdentifier = args["voiceIdentifier"] as? String
      let voiceName = args["voiceName"] as? String
      let flutterRate = (args["rate"] as? Double) ?? 0.42
      let pitch = (args["pitch"] as? Double) ?? 1.0

      synthesizeToWav(
        text: text,
        referenceText: referenceText,
        verseText: verseText,
        outputPath: outputPath,
        locale: locale,
        gender: gender,
        isGenderFallback: isGenderFallback,
        voiceIdentifier: voiceIdentifier,
        voiceName: voiceName,
        flutterRate: flutterRate,
        pitch: pitch,
        result: result
      )

    case "speakNarratorPreview":
      guard let args = call.arguments as? [String: Any],
            let text = args["text"] as? String,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "text is required.",
            details: nil
          )
        )
        return
      }

      let referenceText = args["referenceText"] as? String
      let verseText = args["verseText"] as? String
      let locale = (args["locale"] as? String) ?? "en-US"
      let gender = (args["gender"] as? String) ?? "Female"
      let voiceIdentifier = args["voiceIdentifier"] as? String
      let voiceName = args["voiceName"] as? String
      let flutterRate = (args["rate"] as? Double) ?? 0.42
      let pitch = (args["pitch"] as? Double) ?? 1.0

      speakNarratorPreview(
        fullText: text,
        referenceText: referenceText,
        verseText: verseText,
        locale: locale,
        gender: gender,
        voiceIdentifier: voiceIdentifier,
        voiceName: voiceName,
        flutterRate: flutterRate,
        pitch: pitch,
        result: result
      )

    case "stopNarrator":
      cancelActiveSynthesis()
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func cancelActiveSynthesis() {
    lock.lock()
    let writeSynth = activeWriteSynthesizer
    activeWriteSynthesizer = nil
    let previewSynth = activePreviewSynthesizer
    activePreviewSynthesizer = nil
    let pendingCompletion = previewCompletion
    previewCompletion = nil
    previewSegmentOffsets.removeAll()
    previewFinalUtteranceId = nil
    lock.unlock()

    writeSynth?.stopSpeaking(at: .immediate)
    previewSynth?.stopSpeaking(at: .immediate)
    pendingCompletion?(false)
  }

  // MARK: - Voice Filtering & Narrator Selection

  static func isRoboticOrNoveltyVoice(
    identifier: String,
    name: String,
    isNoveltyTrait: Bool = false
  ) -> Bool {
    if isNoveltyTrait {
      return true
    }
    let lowerId = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lowerId.contains(".eloquence.") || lowerId.contains("com.apple.speech.synthesis.voice.") {
      return true
    }
    let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return noveltyVoiceNames.contains(lowerName)
  }

  static func isRoboticOrNoveltyVoice(_ voice: AVSpeechSynthesisVoice) -> Bool {
    var hasNoveltyTrait = false
    if #available(iOS 17.0, *) {
      hasNoveltyTrait = voice.voiceTraits.contains(.isNoveltyVoice)
    }
    return isRoboticOrNoveltyVoice(
      identifier: voice.identifier,
      name: voice.name,
      isNoveltyTrait: hasNoveltyTrait
    )
  }

  static func inferGender(for voice: AVSpeechSynthesisVoice) -> String? {
    if #available(iOS 13.0, *) {
      switch voice.gender {
      case .male:
        return "Male"
      case .female:
        return "Female"
      case .unspecified:
        break
      @unknown default:
        break
      }
    }
    let lowerName = voice.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if knownFemaleNames.contains(lowerName) {
      return "Female"
    }
    if knownMaleNames.contains(lowerName) {
      return "Male"
    }
    return nil
  }

  static func naturalVoicesPayload() -> [[String: Any]] {
    let allVoices = AVSpeechSynthesisVoice.speechVoices()
    let nonRobotic = allVoices.filter { !isRoboticOrNoveltyVoice($0) }
    let source = nonRobotic.isEmpty ? allVoices : nonRobotic

    return source.map { voice in
      let qualityStr: String
      if #available(iOS 16.0, *), voice.quality == .premium {
        qualityStr = "premium"
      } else if voice.quality == .enhanced {
        qualityStr = "enhanced"
      } else {
        qualityStr = "default"
      }

      let genderStr = inferGender(for: voice)?.lowercased() ?? "unspecified"
      return [
        "name": voice.name,
        "locale": voice.language,
        "quality": qualityStr,
        "gender": genderStr,
        "identifier": voice.identifier,
        "isNovelty": isRoboticOrNoveltyVoice(voice),
      ]
    }
  }

  static func selectNaturalVoice(
    locale: String,
    gender: String,
    preferredIdentifier: String? = nil,
    preferredName: String? = nil
  ) -> AVSpeechSynthesisVoice? {
    if let id = preferredIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
       !id.isEmpty,
       let explicitVoice = AVSpeechSynthesisVoice(identifier: id),
       !isRoboticOrNoveltyVoice(explicitVoice)
    {
      return explicitVoice
    }

    let normalizedLocale = locale.replacingOccurrences(of: "_", with: "-").lowercased()
    let langPrefix = String(normalizedLocale.prefix(2))
    let normalizedGender = (gender == "Male") ? "Male" : "Female"

    let allVoices = AVSpeechSynthesisVoice.speechVoices()
    let langVoices = allVoices.filter {
      $0.language.replacingOccurrences(of: "_", with: "-").lowercased().hasPrefix(langPrefix)
    }
    let nonRobotic = langVoices.filter { !isRoboticOrNoveltyVoice($0) }
    let pool = nonRobotic.isEmpty ? langVoices : nonRobotic

    if let targetName = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines),
       !targetName.isEmpty
    {
      let named = pool
        .filter { $0.name.caseInsensitiveCompare(targetName) == .orderedSame }
        .sorted { scoreVoice($0, langPrefix: langPrefix, targetLocale: normalizedLocale, targetGender: normalizedGender) > scoreVoice($1, langPrefix: langPrefix, targetLocale: normalizedLocale, targetGender: normalizedGender) }
      if let bestNamed = named.first {
        return bestNamed
      }
    }

    if let best = pool.max(by: {
      scoreVoice($0, langPrefix: langPrefix, targetLocale: normalizedLocale, targetGender: normalizedGender) <
        scoreVoice($1, langPrefix: langPrefix, targetLocale: normalizedLocale, targetGender: normalizedGender)
    }) {
      return best
    }

    return AVSpeechSynthesisVoice(language: locale)
  }

  private static func scoreVoice(
    _ voice: AVSpeechSynthesisVoice,
    langPrefix: String,
    targetLocale: String,
    targetGender: String
  ) -> Int {
    var score = 0

    let inferred = inferGender(for: voice)
    if inferred == targetGender {
      score += 2000
    } else if inferred != nil {
      score -= 2000
    }

    if #available(iOS 16.0, *), voice.quality == .premium {
      score += 500
    } else if voice.quality == .enhanced {
      score += 350
    } else {
      score += 50
    }

    let lowerId = voice.identifier.lowercased()
    if lowerId.contains("siri") || lowerId.contains("personal") {
      score += 450
    }

    let voiceLocale = voice.language.replacingOccurrences(of: "_", with: "-").lowercased()
    if voiceLocale == targetLocale {
      score += 120
    } else if (langPrefix == "en" && (voiceLocale == "en-us" || voiceLocale == "en-gb" || voiceLocale == "en-au" || voiceLocale == "en-ie")) ||
      (langPrefix == "pt" && (voiceLocale == "pt-br" || voiceLocale == "pt-pt")) ||
      (langPrefix == "es" && (voiceLocale == "es-es" || voiceLocale == "es-mx" || voiceLocale == "es-us" || voiceLocale == "es-419" || voiceLocale == "es-co" || voiceLocale == "es-ar"))
    {
      score += 60
    }

    let lowerName = voice.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let list = curatedNarrators[langPrefix]?[targetGender],
       let idx = list.firstIndex(of: lowerName)
    {
      score += max(20, 110 - idx * 8)
    }

    return score
  }

  // MARK: - Natural Rate & Segmented Documentary Phrasing

  static func mapFlutterRateToIos(_ flutterRate: Double) -> Float {
    // Map Flutter's 0.42 documentary default to Apple's natural narrator cadence (0.47),
    // preventing robotic vowel stretching while remaining calm and measured.
    let mapped = 0.47 + (flutterRate - 0.42) * 0.65
    let clamped = min(max(mapped, 0.34), 0.64)
    return min(
      max(Float(clamped), AVSpeechUtteranceMinimumSpeechRate),
      AVSpeechUtteranceMaximumSpeechRate
    )
  }

  static func splitNarrationSegments(
    referenceText: String?,
    verseText: String?,
    fallbackFullText: String? = nil
  ) -> [(text: String, pauseAfterSeconds: Double)] {
    var ref = (referenceText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    var verse = (verseText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    if ref.isEmpty && verse.isEmpty, let full = fallbackFullText?.trimmingCharacters(in: .whitespacesAndNewlines), !full.isEmpty {
      if let ellipsisRange = full.range(of: "...") {
        ref = String(full[..<ellipsisRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        verse = String(full[ellipsisRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
      } else {
        verse = full
      }
    }

    var segments: [(text: String, pauseAfterSeconds: Double)] = []
    if !ref.isEmpty {
      let refWithTerminal = (ref.last == "." || ref.last == "!" || ref.last == "?") ? ref : "\(ref)."
      segments.append((text: refWithTerminal, pauseAfterSeconds: verse.isEmpty ? 0.0 : 0.60))
    }

    if !verse.isEmpty {
      let sentences = splitSentences(verse)
      for (idx, sentence) in sentences.enumerated() {
        let isLast = idx == sentences.count - 1
        segments.append((text: sentence, pauseAfterSeconds: isLast ? 0.0 : 0.36))
      }
    }

    return segments
  }

  private static func splitSentences(_ text: String) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    var sentences: [String] = []
    var current = ""
    let chars = Array(trimmed)
    var i = 0
    while i < chars.count {
      let ch = chars[i]
      current.append(ch)
      if ch == "." || ch == "!" || ch == "?" {
        // Consume any trailing closing quotes/parentheses attached to sentence punctuation.
        while i + 1 < chars.count && (chars[i + 1] == "\"" || chars[i + 1] == "”" || chars[i + 1] == "'" || chars[i + 1] == ")" || chars[i + 1] == "»") {
          i += 1
          current.append(chars[i])
        }
        let nextNonSpace = (i + 1 < chars.count && chars[i + 1].isWhitespace)
        if nextNonSpace {
          let cleaned = current.trimmingCharacters(in: .whitespacesAndNewlines)
          if !cleaned.isEmpty {
            sentences.append(cleaned)
          }
          current = ""
        }
      }
      i += 1
    }

    let trailing = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trailing.isEmpty {
      sentences.append(trailing)
    }
    return sentences.isEmpty ? [trimmed] : sentences
  }

  // MARK: - Live Narrator Preview (Native AVSpeechSynthesizer)

  private func speakNarratorPreview(
    fullText: String,
    referenceText: String?,
    verseText: String?,
    locale: String,
    gender: String,
    voiceIdentifier: String?,
    voiceName: String?,
    flutterRate: Double,
    pitch: Double,
    result: @escaping FlutterResult
  ) {
    cancelActiveSynthesis()

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playback,
        mode: .spokenAudio,
        options: [.allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
      )
      try session.setActive(true)
    } catch {
      // Non-fatal; continue with playback attempt.
    }

    let selectedVoice = Self.selectNaturalVoice(
      locale: locale,
      gender: gender,
      preferredIdentifier: voiceIdentifier,
      preferredName: voiceName
    )
    let segments = Self.splitNarrationSegments(
      referenceText: referenceText,
      verseText: verseText,
      fallbackFullText: fullText
    )
    guard !segments.isEmpty else {
      result(true)
      return
    }

    let synthesizer = AVSpeechSynthesizer()
    synthesizer.delegate = self

    let iosRate = Self.mapFlutterRateToIos(flutterRate)
    let clampedPitch = Float(min(max(pitch, 0.85), 1.15))

    var offsets: [ObjectIdentifier: Int] = [:]
    var searchStart = fullText.startIndex
    var utterances: [AVSpeechUtterance] = []

    for segment in segments {
      let utterance = AVSpeechUtterance(string: segment.text)
      utterance.voice = selectedVoice
      utterance.rate = iosRate
      utterance.pitchMultiplier = clampedPitch
      utterance.volume = 1.0
      utterance.postUtteranceDelay = segment.pauseAfterSeconds
      if #available(iOS 14.0, *) {
        utterance.prefersAssistiveTechnologySettings = false
      }

      // Compute UTF-16 character offset inside fullText for live transcript word highlights.
      let probe = segment.text.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
      var charOffset = fullText.utf16.distance(from: fullText.startIndex, to: searchStart)
      if !probe.isEmpty,
         let found = fullText.range(of: probe, options: .caseInsensitive, range: searchStart..<fullText.endIndex)
      {
        charOffset = fullText.utf16.distance(from: fullText.startIndex, to: found.lowerBound)
        searchStart = found.upperBound
      }
      offsets[ObjectIdentifier(utterance)] = charOffset
      utterances.append(utterance)
    }

    var resolved = false
    let resultLock = NSLock()
    let completeOnce: (Bool) -> Void = { completed in
      resultLock.lock()
      if resolved {
        resultLock.unlock()
        return
      }
      resolved = true
      resultLock.unlock()

      DispatchQueue.main.async {
        result(completed)
      }
    }

    lock.lock()
    activePreviewSynthesizer = synthesizer
    previewFullText = fullText
    previewSegmentOffsets = offsets
    previewFinalUtteranceId = utterances.last.map(ObjectIdentifier.init)
    previewCompletion = completeOnce
    lock.unlock()

    DispatchQueue.main.async {
      for utterance in utterances {
        synthesizer.speak(utterance)
      }
    }
  }

  func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer,
    willSpeakRangeOfSpeechString characterRange: NSRange,
    utterance: AVSpeechUtterance
  ) {
    lock.lock()
    let isCurrent = (activePreviewSynthesizer === synthesizer)
    let baseOffset = previewSegmentOffsets[ObjectIdentifier(utterance)] ?? 0
    let maxLen = previewFullText.utf16.count
    lock.unlock()

    guard isCurrent, maxLen > 0 else { return }
    let start = min(max(0, baseOffset + characterRange.location), maxLen)
    let end = min(max(start, start + characterRange.length), maxLen)

    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod(
        "narrator.onWordProgress",
        arguments: ["start": start, "end": end]
      )
    }
  }

  func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer,
    didFinish utterance: AVSpeechUtterance
  ) {
    lock.lock()
    guard activePreviewSynthesizer === synthesizer,
          previewFinalUtteranceId == ObjectIdentifier(utterance)
    else {
      lock.unlock()
      return
    }
    let completion = previewCompletion
    activePreviewSynthesizer = nil
    previewCompletion = nil
    previewSegmentOffsets.removeAll()
    previewFinalUtteranceId = nil
    lock.unlock()

    completion?(true)
  }

  func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer,
    didCancel utterance: AVSpeechUtterance
  ) {
    lock.lock()
    guard activePreviewSynthesizer === synthesizer else {
      lock.unlock()
      return
    }
    let completion = previewCompletion
    activePreviewSynthesizer = nil
    previewCompletion = nil
    previewSegmentOffsets.removeAll()
    previewFinalUtteranceId = nil
    lock.unlock()

    completion?(false)
  }

  // MARK: - Segmented Deterministic WAV Export + Narrator Mastering DSP

  private func synthesizeToWav(
    text: String,
    referenceText: String?,
    verseText: String?,
    outputPath: String,
    locale: String,
    gender: String,
    isGenderFallback: Bool,
    voiceIdentifier: String?,
    voiceName: String?,
    flutterRate: Double,
    pitch: Double,
    result: @escaping FlutterResult
  ) {
    cancelActiveSynthesis()

    let selectedVoice = Self.selectNaturalVoice(
      locale: locale,
      gender: gender,
      preferredIdentifier: voiceIdentifier,
      preferredName: voiceName
    )
    let segments = Self.splitNarrationSegments(
      referenceText: referenceText,
      verseText: verseText,
      fallbackFullText: text
    )
    guard !segments.isEmpty else {
      result(
        FlutterError(
          code: "empty_audio",
          message: "No narration segments available.",
          details: nil
        )
      )
      return
    }

    let iosRate = Self.mapFlutterRateToIos(flutterRate)
    let clampedPitch = Float(min(max(pitch, 0.85), 1.15))

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }

      var combinedFloatSamples: [Float] = []
      combinedFloatSamples.reserveCapacity(22050 * 10)
      var detectedSampleRate: Double = 22050.0
      var leadInInserted = false

      for segment in segments {
        let utterance = AVSpeechUtterance(string: segment.text)
        utterance.voice = selectedVoice
        utterance.rate = iosRate
        utterance.pitchMultiplier = clampedPitch
        utterance.volume = 1.0
        if #available(iOS 14.0, *) {
          utterance.prefersAssistiveTechnologySettings = false
        }

        switch self.synthesizeSegment(utterance: utterance) {
        case .success(let segData):
          if !leadInInserted {
            detectedSampleRate = segData.sampleRate
            let leadInCount = Int(detectedSampleRate * 0.18)
            combinedFloatSamples.append(contentsOf: repeatElement(Float(0), count: leadInCount))
            leadInInserted = true
          }

          let remaining = Self.maxPcmSamples - combinedFloatSamples.count
          if remaining > 0 {
            if segData.samples.count <= remaining {
              combinedFloatSamples.append(contentsOf: segData.samples)
            } else {
              combinedFloatSamples.append(contentsOf: segData.samples.prefix(remaining))
            }
          }

          if segment.pauseAfterSeconds > 0 {
            let pauseSamples = Int(detectedSampleRate * segment.pauseAfterSeconds)
            let pauseRemaining = Self.maxPcmSamples - combinedFloatSamples.count
            let count = min(pauseSamples, max(0, pauseRemaining))
            if count > 0 {
              combinedFloatSamples.append(contentsOf: repeatElement(Float(0), count: count))
            }
          }

        case .failure(let err):
          DispatchQueue.main.async {
            result(err)
          }
          return
        }
      }

      guard !combinedFloatSamples.isEmpty else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "empty_audio",
              message: "AVSpeechSynthesizer produced zero audio samples.",
              details: nil
            )
          )
        }
        return
      }

      // Append 380 ms clean tail silence before mastering so fades never clip speech.
      let tailCount = min(Int(detectedSampleRate * 0.38), max(0, Self.maxPcmSamples - combinedFloatSamples.count))
      if tailCount > 0 {
        combinedFloatSamples.append(contentsOf: repeatElement(Float(0), count: tailCount))
      }

      let masteredInt16 = Self.masterNarratorSamples(
        combinedFloatSamples,
        sampleRate: detectedSampleRate,
        isMaleFallback: isGenderFallback
      )

      do {
        let wavData = Self.encodePcm16WavData(
          samples: masteredInt16,
          sampleRate: UInt32(detectedSampleRate.rounded()),
          channels: 1
        )
        let fm = FileManager.default
        let outURL = URL(fileURLWithPath: outputPath)
        // 🛡️ Sentinel: Refuse writing synthesized WAV output through a symbolic link and avoid leaking raw OS error strings
        if let outAttrs = try? fm.attributesOfItem(atPath: outputPath),
           (outAttrs[.type] as? FileAttributeType) == .typeSymbolicLink
        {
          DispatchQueue.main.async {
            result(
              FlutterError(
                code: "unsafe_output_path",
                message: "Refusing to write WAV through symbolic link.",
                details: nil
              )
            )
          }
          return
        }
        try? fm.removeItem(at: outURL)
        try wavData.write(to: outURL, options: .atomic)
        DispatchQueue.main.async {
          result(outputPath)
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "write_failed",
              message: "Failed to write synthesized WAV file.",
              details: nil
            )
          )
        }
      }
    }
  }

  private enum SegmentResult {
    case success(samples: [Float], sampleRate: Double)
    case failure(FlutterError)
  }

  private func synthesizeSegment(utterance: AVSpeechUtterance) -> SegmentResult {
    let synthesizer = AVSpeechSynthesizer()
    lock.lock()
    activeWriteSynthesizer = synthesizer
    lock.unlock()

    var segmentSamples: [Float] = []
    segmentSamples.reserveCapacity(22050 * 4)
    var detectedSampleRate: Double = 22050.0
    var finished = false
    let stateLock = NSLock()
    let semaphore = DispatchSemaphore(value: 0)
    var outcome: SegmentResult?

    let finishOnce: (SegmentResult) -> Void = { [weak self] res in
      stateLock.lock()
      if finished {
        stateLock.unlock()
        return
      }
      finished = true
      outcome = res
      stateLock.unlock()

      self?.lock.lock()
      if self?.activeWriteSynthesizer === synthesizer {
        self?.activeWriteSynthesizer = nil
      }
      self?.lock.unlock()
      semaphore.signal()
    }

    let timeoutWork = DispatchWorkItem { [weak synthesizer] in
      synthesizer?.stopSpeaking(at: .immediate)
      finishOnce(
        .failure(
          FlutterError(
            code: "synth_timeout",
            message: "Timed out synthesizing TTS audio on iOS.",
            details: nil
          )
        )
      )
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + Self.segmentTimeoutSeconds,
      execute: timeoutWork
    )

    synthesizer.write(utterance) { buffer in
      guard let pcmBuffer = buffer as? AVAudioPCMBuffer else {
        timeoutWork.cancel()
        finishOnce(
          .failure(
            FlutterError(
              code: "invalid_buffer",
              message: "Unexpected audio buffer format from AVSpeechSynthesizer.",
              details: nil
            )
          )
        )
        return
      }

      if pcmBuffer.frameLength == 0 {
        timeoutWork.cancel()
        stateLock.lock()
        let snapshot = segmentSamples
        let sr = detectedSampleRate
        stateLock.unlock()
        finishOnce(.success(samples: snapshot, sampleRate: sr))
        return
      }

      let sr = max(8000.0, min(48000.0, pcmBuffer.format.sampleRate))
      let extracted = Self.extractMonoFloatSamples(from: pcmBuffer)

      stateLock.lock()
      detectedSampleRate = sr
      if !extracted.isEmpty && segmentSamples.count < Self.maxPcmSamples {
        segmentSamples.append(contentsOf: extracted)
      }
      stateLock.unlock()
    }

    semaphore.wait()
    return outcome ?? .failure(
      FlutterError(
        code: "synth_failed",
        message: "Segment synthesis ended unexpectedly.",
        details: nil
      )
    )
  }

  // MARK: - Broadcast Narrator Mastering DSP

  private struct BiquadFilter {
    let b0: Double
    let b1: Double
    let b2: Double
    let a1: Double
    let a2: Double
    private var z1: Double = 0.0
    private var z2: Double = 0.0

    mutating func process(_ x: Double) -> Double {
      let y = b0 * x + z1
      z1 = b1 * x - a1 * y + z2
      z2 = b2 * x - a2 * y
      return y
    }

    static func highPass(sampleRate: Double, freq: Double, q: Double) -> BiquadFilter {
      let w0 = 2.0 * Double.pi * freq / sampleRate
      let cosW0 = cos(w0)
      let alpha = sin(w0) / (2.0 * q)
      let a0 = 1.0 + alpha
      return BiquadFilter(
        b0: ((1.0 + cosW0) / 2.0) / a0,
        b1: (-(1.0 + cosW0)) / a0,
        b2: ((1.0 + cosW0) / 2.0) / a0,
        a1: (-2.0 * cosW0) / a0,
        a2: (1.0 - alpha) / a0
      )
    }

    static func lowShelf(sampleRate: Double, freq: Double, gainDb: Double, q: Double) -> BiquadFilter {
      let a = pow(10.0, gainDb / 40.0)
      let w0 = 2.0 * Double.pi * freq / sampleRate
      let cosW0 = cos(w0)
      let alpha = sin(w0) / (2.0 * q)
      let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
      let a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha
      return BiquadFilter(
        b0: (a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha)) / a0,
        b1: (2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)) / a0,
        b2: (a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha)) / a0,
        a1: (-2.0 * ((a - 1.0) + (a + 1.0) * cosW0)) / a0,
        a2: ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0
      )
    }

    static func highShelf(sampleRate: Double, freq: Double, gainDb: Double, q: Double) -> BiquadFilter {
      let a = pow(10.0, gainDb / 40.0)
      let w0 = 2.0 * Double.pi * freq / sampleRate
      let cosW0 = cos(w0)
      let alpha = sin(w0) / (2.0 * q)
      let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
      let a0 = (a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha
      return BiquadFilter(
        b0: (a * ((a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha)) / a0,
        b1: (-2.0 * a * ((a - 1.0) + (a + 1.0) * cosW0)) / a0,
        b2: (a * ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha)) / a0,
        a1: (2.0 * ((a - 1.0) - (a + 1.0) * cosW0)) / a0,
        a2: ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0
      )
    }

    static func peaking(sampleRate: Double, freq: Double, gainDb: Double, q: Double) -> BiquadFilter {
      let a = pow(10.0, gainDb / 40.0)
      let w0 = 2.0 * Double.pi * freq / sampleRate
      let cosW0 = cos(w0)
      let alpha = sin(w0) / (2.0 * q)
      let a0 = 1.0 + alpha / a
      return BiquadFilter(
        b0: (1.0 + alpha * a) / a0,
        b1: (-2.0 * cosW0) / a0,
        b2: (1.0 - alpha * a) / a0,
        a1: (-2.0 * cosW0) / a0,
        a2: (1.0 - alpha / a) / a0
      )
    }
  }

  /// Applies warm studio narrator mastering EQ, gentle loudness normalization,
  /// soft-knee limiting (-1 dBFS), and edge cosine fades before PCM16 encoding.
  static func masterNarratorSamples(
    _ samples: [Float],
    sampleRate: Double,
    isMaleFallback: Bool = false
  ) -> [Int16] {
    guard !samples.isEmpty else { return [] }
    let sr = max(8000.0, min(48000.0, sampleRate))

    var hpf = BiquadFilter.highPass(sampleRate: sr, freq: 80.0, q: 0.707)
    var warmth = BiquadFilter.lowShelf(
      sampleRate: sr,
      freq: 190.0,
      gainDb: isMaleFallback ? 3.5 : 2.5,
      q: 0.707
    )
    var deRobot = BiquadFilter.peaking(sampleRate: sr, freq: 3100.0, gainDb: -2.5, q: 1.2)
    var deEss = BiquadFilter.highShelf(sampleRate: sr, freq: min(6800.0, sr * 0.42), gainDb: -1.5, q: 0.707)

    var filtered = [Double](repeating: 0.0, count: samples.count)
    var activeEnergySum = 0.0
    var activeCount = 0

    for idx in 0..<samples.count {
      let raw = Double(samples[idx])
      let clean = raw.isFinite ? raw : 0.0
      var y = hpf.process(clean)
      y = warmth.process(y)
      y = deRobot.process(y)
      y = deEss.process(y)
      if !y.isFinite { y = 0.0 }
      filtered[idx] = y
      if abs(y) > 0.004 {
        activeEnergySum += y * y
        activeCount += 1
      }
    }

    let rms = activeCount > 0 ? sqrt(activeEnergySum / Double(activeCount)) : 0.0
    let targetRms = 0.178 // -15 dBFS natural spoken loudness
    let gain = rms > 0.002 ? min(3.0, max(0.6, targetRms / rms)) : 1.0

    let ceiling = 0.891 // -1.0 dBFS peak ceiling
    let fadeInCount = min(samples.count / 4, Int(sr * 0.010))
    let fadeOutCount = min(samples.count / 4, Int(sr * 0.018))

    var out = [Int16](repeating: 0, count: samples.count)
    for idx in 0..<samples.count {
      var sample = filtered[idx] * gain
      // Smooth tanh soft-knee saturation prevents harsh digital clipping.
      sample = ceiling * tanh(sample / ceiling)

      if idx < fadeInCount && fadeInCount > 1 {
        let t = Double(idx) / Double(fadeInCount)
        sample *= 0.5 * (1.0 - cos(Double.pi * t))
      }
      if idx >= samples.count - fadeOutCount && fadeOutCount > 1 {
        let remaining = samples.count - 1 - idx
        let t = Double(remaining) / Double(fadeOutCount)
        sample *= 0.5 * (1.0 - cos(Double.pi * t))
      }

      let clamped = max(-1.0, min(1.0, sample))
      out[idx] = Int16((clamped * 32767.0).rounded())
    }

    return out
  }

  private static func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return [] }
    let channelCount = max(1, Int(buffer.format.channelCount))

    if let floatChannels = buffer.floatChannelData {
      var out = [Float](repeating: 0, count: frameCount)
      if buffer.format.isInterleaved {
        let interleaved = floatChannels[0]
        for frame in 0..<frameCount {
          var sum: Float = 0
          let base = frame * channelCount
          for ch in 0..<channelCount {
            sum += interleaved[base + ch]
          }
          out[frame] = max(-1.0, min(1.0, sum / Float(channelCount)))
        }
      } else if channelCount == 1 {
        let firstChannel = floatChannels[0]
        for frame in 0..<frameCount {
          out[frame] = max(-1.0, min(1.0, firstChannel[frame]))
        }
      } else {
        for frame in 0..<frameCount {
          var sum: Float = 0
          for ch in 0..<channelCount {
            sum += floatChannels[ch][frame]
          }
          out[frame] = max(-1.0, min(1.0, sum / Float(channelCount)))
        }
      }
      return out
    }

    if let int16Channels = buffer.int16ChannelData {
      var out = [Float](repeating: 0, count: frameCount)
      if buffer.format.isInterleaved {
        let interleaved = int16Channels[0]
        for frame in 0..<frameCount {
          var sum: Float = 0
          let base = frame * channelCount
          for ch in 0..<channelCount {
            sum += Float(interleaved[base + ch]) / 32768.0
          }
          out[frame] = max(-1.0, min(1.0, sum / Float(channelCount)))
        }
      } else {
        let firstChannel = int16Channels[0]
        for frame in 0..<frameCount {
          out[frame] = max(-1.0, min(1.0, Float(firstChannel[frame]) / 32768.0))
        }
      }
      return out
    }

    if let int32Channels = buffer.int32ChannelData {
      var out = [Float](repeating: 0, count: frameCount)
      let firstChannel = int32Channels[0]
      let step = buffer.format.isInterleaved ? channelCount : 1
      for frame in 0..<frameCount {
        let val = Float(firstChannel[frame * step]) / 2_147_483_648.0
        out[frame] = max(-1.0, min(1.0, val))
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
