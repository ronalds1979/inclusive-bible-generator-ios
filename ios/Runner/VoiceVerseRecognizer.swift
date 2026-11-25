import AVFoundation
import Flutter
import Speech
import UIKit

/// Hands-free voice-to-verse speech recognizer for iOS using Apple's built-in
/// `Speech` framework (`SFSpeechRecognizer`) and `AVAudioEngine`.
///
/// Presents an accessible VoiceOver-friendly listening sheet with live partial
/// transcript feedback, automatic silence endpointing, and up to 5 ranked
/// recognition candidates for `VoiceVerseService.selectBestCandidate`.
final class VoiceVerseRecognizer: NSObject {
  static let channelName = "com.ronalds1979.inclusivebible/voice_input"

  private static let silenceEndpointSeconds: TimeInterval = 1.65
  private static let maxListenSeconds: TimeInterval = 9.0
  private static let partialUpdateThrottleSeconds: TimeInterval = 0.35
  private static let voiceOverAnnouncementFallbackSeconds: TimeInterval = 1.40

  private let audioEngine = AVAudioEngine()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var pendingResult: FlutterResult?
  private var pendingReturnList: Bool = false
  private var latestCandidates: [String] = []
  private var silenceTimer: Timer?
  private var maxDurationTimer: Timer?
  private var voiceOverStartFallbackTimer: Timer?
  private var announcementObserver: NSObjectProtocol?
  private var lastPartialUpdateTime: TimeInterval = 0
  private weak var listeningAlert: UIAlertController?

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable":
      let authStatus = SFSpeechRecognizer.authorizationStatus()
      if authStatus == .denied || authStatus == .restricted {
        result(false)
        return
      }
      let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
      result(recognizer != nil)

    case "listenForVerse", "listenForVerseCandidates":
      if pendingResult != nil {
        result(
          FlutterError(
            code: "busy",
            message: "Voice recognition is already active.",
            details: nil
          )
        )
        return
      }
      let returnList = call.method == "listenForVerseCandidates"
      let args = call.arguments as? [String: Any]
      let locale = (args?["locale"] as? String) ?? "en-US"
      let prompt = (args?["prompt"] as? String) ?? ""
      startVoiceFlow(locale: locale, prompt: prompt, returnList: returnList, result: result)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func cancelAndCleanup() {
    DispatchQueue.main.async { [weak self] in
      self?.finishSession(deliverCandidates: [])
    }
  }

  private func startVoiceFlow(
    locale: String,
    prompt: String,
    returnList: Bool,
    result: @escaping FlutterResult
  ) {
    requestSpeechAndMicPermissions { [weak self] granted in
      guard let self = self else { return }
      guard granted else {
        result(returnList ? [String]() : nil)
        return
      }
      DispatchQueue.main.async {
        self.beginRecognitionSession(
          locale: locale,
          prompt: prompt,
          returnList: returnList,
          result: result
        )
      }
    }
  }

  private func requestSpeechAndMicPermissions(completion: @escaping (Bool) -> Void) {
    SFSpeechRecognizer.requestAuthorization { status in
      guard status == .authorized else {
        DispatchQueue.main.async { completion(false) }
        return
      }
      if #available(iOS 17.0, *) {
        AVAudioApplication.requestRecordPermission { micGranted in
          DispatchQueue.main.async { completion(micGranted) }
        }
      } else {
        AVAudioSession.sharedInstance().requestRecordPermission { micGranted in
          DispatchQueue.main.async { completion(micGranted) }
        }
      }
    }
  }

  private func beginRecognitionSession(
    locale: String,
    prompt: String,
    returnList: Bool,
    result: @escaping FlutterResult
  ) {
    let normalizedLocale = locale.replacingOccurrences(of: "_", with: "-")
    let recognizer = SFSpeechRecognizer(locale: Locale(identifier: normalizedLocale))
      ?? SFSpeechRecognizer(locale: Locale(identifier: String(normalizedLocale.prefix(2))))
      ?? SFSpeechRecognizer()

    guard let speechRecognizer = recognizer, speechRecognizer.isAvailable else {
      result(returnList ? [String]() : nil)
      return
    }

    pendingResult = result
    pendingReturnList = returnList
    latestCandidates = []
    lastPartialUpdateTime = 0

    presentListeningSheet(locale: normalizedLocale, prompt: prompt) { [weak self] in
      guard let self = self, self.pendingResult != nil else { return }
      self.startAudioEngineCapture(speechRecognizer: speechRecognizer)
    }
  }

  private func startAudioEngineCapture(speechRecognizer: SFSpeechRecognizer) {
    do {
      let audioSession = AVAudioSession.sharedInstance()
      try audioSession.setCategory(
        .playAndRecord,
        mode: .measurement,
        options: [.duckOthers, .defaultToSpeaker, .allowBluetooth]
      )
      try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

      let request = SFSpeechAudioBufferRecognitionRequest()
      request.shouldReportPartialResults = true
      if #available(iOS 16.0, *) {
        request.addsPunctuation = false
      }
      recognitionRequest = request

      let inputNode = audioEngine.inputNode
      let recordingFormat = inputNode.outputFormat(forBus: 0)
      inputNode.removeTap(onBus: 0)
      inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak request] buffer, _ in
        request?.append(buffer)
      }

      audioEngine.prepare()
      try audioEngine.start()
      UIImpactFeedbackGenerator(style: .light).impactOccurred()

      maxDurationTimer = Timer.scheduledTimer(
        withTimeInterval: Self.maxListenSeconds,
        repeats: false
      ) { [weak self] _ in
        guard let self = self else { return }
        self.finishSession(deliverCandidates: self.latestCandidates)
      }

      recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] speechResult, error in
        guard let self = self else { return }
        DispatchQueue.main.async {
          if let speechResult = speechResult {
            let candidates = Self.extractCandidates(from: speechResult)
            if !candidates.isEmpty {
              self.latestCandidates = candidates
              let now = ProcessInfo.processInfo.systemUptime
              if speechResult.isFinal ||
                (now - self.lastPartialUpdateTime) >= Self.partialUpdateThrottleSeconds
              {
                self.lastPartialUpdateTime = now
                self.listeningAlert?.message = candidates.first
              }
              self.resetSilenceEndpointTimer()
            }
            if speechResult.isFinal {
              self.finishSession(deliverCandidates: self.latestCandidates)
              return
            }
          }
          if error != nil {
            self.finishSession(deliverCandidates: self.latestCandidates)
          }
        }
      }
    } catch {
      finishSession(deliverCandidates: [])
    }
  }

  private func resetSilenceEndpointTimer() {
    silenceTimer?.invalidate()
    silenceTimer = Timer.scheduledTimer(
      withTimeInterval: Self.silenceEndpointSeconds,
      repeats: false
    ) { [weak self] _ in
      guard let self = self else { return }
      self.finishSession(deliverCandidates: self.latestCandidates)
    }
  }

  private static func extractCandidates(from speechResult: SFSpeechRecognitionResult) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for transcription in speechResult.transcriptions.prefix(5) {
      let trimmed = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let key = trimmed.lowercased()
      if seen.insert(key).inserted {
        out.append(trimmed)
      }
    }
    return out
  }

  private func presentListeningSheet(
    locale: String,
    prompt: String,
    onReadyToCapture: @escaping () -> Void
  ) {
    guard let presenter = Self.topViewController() else {
      onReadyToCapture()
      return
    }

    let langPrefix = String(locale.prefix(2)).lowercased()
    let title: String
    let doneLabel: String
    let cancelLabel: String
    let listeningHint: String

    switch langPrefix {
    case "pt":
      title = prompt.isEmpty ? "Fale a referência bíblica" : prompt
      doneLabel = "Usar Referência"
      cancelLabel = "Cancelar"
      listeningHint = "Ouvindo..."
    case "es":
      title = prompt.isEmpty ? "Di una referencia bíblica" : prompt
      doneLabel = "Usar Referencia"
      cancelLabel = "Cancelar"
      listeningHint = "Escuchando..."
    default:
      title = prompt.isEmpty ? "Speak a Bible reference" : prompt
      doneLabel = "Use Reference"
      cancelLabel = "Cancel"
      listeningHint = "Listening..."
    }

    let alert = UIAlertController(
      title: title,
      message: listeningHint,
      preferredStyle: .alert
    )
    alert.addAction(
      UIAlertAction(title: doneLabel, style: .default) { [weak self] _ in
        guard let self = self else { return }
        self.listeningAlert = nil
        self.finishSession(deliverCandidates: self.latestCandidates)
      }
    )
    alert.addAction(
      UIAlertAction(title: cancelLabel, style: .cancel) { [weak self] _ in
        guard let self = self else { return }
        self.listeningAlert = nil
        self.finishSession(deliverCandidates: [])
      }
    )

    listeningAlert = alert
    presenter.present(alert, animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
      guard let self = self else { return }
      if UIAccessibility.isVoiceOverRunning {
        var didStartCapture = false
        let startCaptureOnce = { [weak self] in
          guard !didStartCapture else { return }
          didStartCapture = true
          self?.clearVoiceOverAnnouncementWait()
          onReadyToCapture()
        }
        self.announcementObserver = NotificationCenter.default.addObserver(
          forName: UIAccessibility.announcementDidFinishNotification,
          object: nil,
          queue: .main
        ) { _ in
          startCaptureOnce()
        }
        self.voiceOverStartFallbackTimer = Timer.scheduledTimer(
          withTimeInterval: Self.voiceOverAnnouncementFallbackSeconds,
          repeats: false
        ) { _ in
          startCaptureOnce()
        }
        UIAccessibility.post(notification: .announcement, argument: title)
      } else {
        onReadyToCapture()
      }
    }
  }

  private func clearVoiceOverAnnouncementWait() {
    voiceOverStartFallbackTimer?.invalidate()
    voiceOverStartFallbackTimer = nil
    if let observer = announcementObserver {
      NotificationCenter.default.removeObserver(observer)
      announcementObserver = nil
    }
  }

  private func finishSession(deliverCandidates: [String]) {
    clearVoiceOverAnnouncementWait()
    silenceTimer?.invalidate()
    silenceTimer = nil
    maxDurationTimer?.invalidate()
    maxDurationTimer = nil

    if audioEngine.isRunning {
      audioEngine.stop()
    }
    audioEngine.inputNode.removeTap(onBus: 0)
    recognitionRequest?.endAudio()
    recognitionRequest = nil
    recognitionTask?.cancel()
    recognitionTask = nil

    // Restore playback audio session so AVSpeechSynthesizer TTS continues seamlessly.
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(
      .playback,
      mode: .spokenAudio,
      options: [.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP]
    )
    try? session.setActive(false, options: .notifyOthersOnDeactivation)

    let callback = pendingResult
    let returnList = pendingReturnList
    pendingResult = nil
    pendingReturnList = false
    latestCandidates = []

    let completeCallback = {
      guard let callback = callback else { return }
      if returnList {
        callback(deliverCandidates)
      } else {
        callback(deliverCandidates.first)
      }
    }

    if let alert = listeningAlert {
      listeningAlert = nil
      alert.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) {
        completeCallback()
      }
    } else {
      completeCallback()
    }
  }

  private static func topViewController() -> UIViewController? {
    let activeScenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }

    let keyWindow = activeScenes
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)
      ?? activeScenes.flatMap(\.windows).first

    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}
