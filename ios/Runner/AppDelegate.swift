import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let imageDescriber = OnDeviceImageDescriber()
  private let voiceRecognizer = VoiceVerseRecognizer()
  private let ttsExporter = IosTtsAudioExporter()
  private let mediaSharer = IosMediaSharer()
  private var channelsRegistered = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(
      forPlugin: "InclusiveBibleNativeBridge"
    ) {
      registerNativeChannels(messenger: registrar.messenger())
    }
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    voiceRecognizer.cancelAndCleanup()
    ttsExporter.cancelActiveSynthesis()
    super.applicationWillTerminate(application)
  }

  private func registerNativeChannels(messenger: FlutterBinaryMessenger) {
    guard !channelsRegistered else { return }
    channelsRegistered = true

    // 1. On-Device Image Description (Apple Vision + CoreGraphics palette/lighting)
    let visionChannel = FlutterMethodChannel(
      name: OnDeviceImageDescriber.channelName,
      binaryMessenger: messenger
    )
    visionChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "unavailable", message: "AppDelegate released.", details: nil))
        return
      }
      switch call.method {
      case "checkAvailability":
        self.imageDescriber.checkAvailability { status in
          result(status)
        }
      case "describeImage":
        let args = call.arguments as? [String: Any]
        let typedBytes = args?["imageBytes"] as? FlutterStandardTypedData
        let imagePath = args?["imagePath"] as? String
        let targetLanguage = args?["targetLanguage"] as? String
        self.imageDescriber.describeImage(
          imageBytes: typedBytes?.data,
          imagePath: imagePath,
          targetLanguage: targetLanguage,
          onSuccess: { description in
            result(description)
          },
          onError: { code, message in
            result(FlutterError(code: code, message: message, details: nil))
          }
        )
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 2. Hands-Free Voice-to-Verse Speech Recognition (SFSpeechRecognizer + AVAudioEngine)
    let voiceChannel = FlutterMethodChannel(
      name: VoiceVerseRecognizer.channelName,
      binaryMessenger: messenger
    )
    voiceChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      self.voiceRecognizer.handle(call, result: result)
    }

    // 3. Hardware-Accelerated H.264 + AAC MP4 Verse Video Muxer (AVAssetWriter)
    let muxChannel = FlutterMethodChannel(
      name: VerseVideoMuxer.channelName,
      binaryMessenger: messenger
    )
    muxChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "muxImageAndAudio":
        guard let args = call.arguments as? [String: Any],
              let imagePath = args["imagePath"] as? String,
              let audioPath = args["audioPath"] as? String,
              let outputPath = args["outputPath"] as? String,
              !imagePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !audioPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
          result(
            FlutterError(
              code: "invalid_args",
              message: "imagePath, audioPath, and outputPath are required.",
              details: nil
            )
          )
          return
        }
        let accessibilityDescription = args["accessibilityDescription"] as? String
        let title = args["title"] as? String
        let languageCode = args["languageCode"] as? String
        let spokenCaption =
          (args["spokenCaption"] as? String) ?? (args["captionText"] as? String)
        VerseVideoMuxer.muxImageAndAudio(
          imagePath: imagePath,
          audioPath: audioPath,
          outputPath: outputPath,
          accessibilityDescription: accessibilityDescription,
          title: title,
          languageCode: languageCode,
          spokenCaption: spokenCaption
        ) { muxResult in
          DispatchQueue.main.async {
            switch muxResult {
            case .success(let path):
              result(path)
            case .failure(let error):
              result(
                FlutterError(
                  code: "mux_failed",
                  message: error.localizedDescription,
                  details: nil
                )
              )
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 4. Deterministic 16-bit PCM WAV TTS Audio Exporter & Native Narrator (AVSpeechSynthesizer)
    let ttsExportChannel = FlutterMethodChannel(
      name: IosTtsAudioExporter.channelName,
      binaryMessenger: messenger
    )
    ttsExporter.attachChannel(ttsExportChannel)
    ttsExportChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "unavailable", message: "AppDelegate released.", details: nil))
        return
      }
      self.ttsExporter.handle(call, result: result)
    }

    // 5. Native iOS Media Sharer & PNG Accessibility Metadata Embedder
    let mediaShareChannel = FlutterMethodChannel(
      name: IosMediaSharer.channelName,
      binaryMessenger: messenger
    )
    mediaShareChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(false)
        return
      }
      self.mediaSharer.handle(call, result: result)
    }

    // 6. iOS System Accessibility Traits Query (Differentiate Without Color / Darker Colors / VoiceOver)
    let a11yChannel = FlutterMethodChannel(
      name: "com.ronalds1979.inclusivebible/accessibility",
      binaryMessenger: messenger
    )
    a11yChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "getSystemAccessibilitySettings":
        result([
          "differentiateWithoutColor": UIAccessibility.shouldDifferentiateWithoutColor,
          "darkerSystemColors": UIAccessibility.isDarkerSystemColorsEnabled,
          "boldText": UIAccessibility.isBoldTextEnabled,
          "voiceOverRunning": UIAccessibility.isVoiceOverRunning,
        ])
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
