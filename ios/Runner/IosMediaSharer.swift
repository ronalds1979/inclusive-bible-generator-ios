import Flutter
import Foundation
import ImageIO
import LinkPresentation
import UIKit
import UniformTypeIdentifiers

/// Native iOS & iPadOS Share Sheet + PNG Accessibility Metadata embedder.
///
/// Addresses two iOS sharing gaps:
/// 1. Embeds the full Alt-Text (`kCGImagePropertyPNGDescription`,
///    `kCGImagePropertyTIFFImageDescription`, XMP `dc:description`) and caption
///    directly into exported PNG images via ImageIO.
/// 2. Presents `UIActivityViewController` using clean `UIActivityItemSource`
///    implementations (media file URL + full Alt-Text & Caption string) and
///    places the combined Alt-Text & Caption on `UIPasteboard` as a safety net
///    for third-party extensions (such as WhatsApp or Instagram) that strip
///    accompanying `NSString` items when receiving an image or video.
final class IosMediaSharer: NSObject {
  static let channelName = "com.ronalds1979.inclusivebible/media_sharer"
  private static let maxImageBytes: UInt64 = 20 * 1024 * 1024

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "embedPngAccessibilityMetadata":
      guard let args = call.arguments as? [String: Any],
            let imagePath = args["imagePath"] as? String,
            let altText = args["altText"] as? String,
            !imagePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !altText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        result(false)
        return
      }
      let caption = args["caption"] as? String
      let title = args["title"] as? String
      DispatchQueue.global(qos: .userInitiated).async {
        let ok = Self.embedPngAccessibilityMetadata(
          imagePath: imagePath,
          altText: altText,
          caption: caption,
          title: title
        )
        DispatchQueue.main.async {
          result(ok)
        }
      }

    case "shareMediaWithText":
      guard let args = call.arguments as? [String: Any],
            let filePath = args["filePath"] as? String,
            let mimeType = args["mimeType"] as? String,
            let text = args["text"] as? String,
            !filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        result(false)
        return
      }
      let altText = (args["altText"] as? String) ?? ""
      let caption = (args["caption"] as? String) ?? ""
      let title = args["title"] as? String
      let clipboardText = args["clipboardText"] as? String
      let originX = (args["originX"] as? Double) ?? 0.0
      let originY = (args["originY"] as? Double) ?? 0.0
      let originWidth = (args["originWidth"] as? Double) ?? 1.0
      let originHeight = (args["originHeight"] as? Double) ?? 1.0
      let originRect = CGRect(
        x: originX,
        y: originY,
        width: max(1.0, originWidth),
        height: max(1.0, originHeight)
      )

      shareMediaWithText(
        filePath: filePath,
        mimeType: mimeType,
        text: text,
        altText: altText,
        caption: caption,
        title: title,
        clipboardText: clipboardText,
        originRect: originRect,
        result: result
      )

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Embeds Alt-Text and caption into PNG, TIFF, and XMP `dc:description` metadata atomically.
  static func embedPngAccessibilityMetadata(
    imagePath: String,
    altText: String,
    caption: String? = nil,
    title: String? = nil
  ) -> Bool {
    let cleanAlt = altText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanAlt.isEmpty else { return false }

    let fm = FileManager.default
    guard let attrs = try? fm.attributesOfItem(atPath: imagePath),
          (attrs[.type] as? FileAttributeType) != .typeSymbolicLink,
          let fileSize = attrs[.size] as? UInt64,
          fileSize > 8,
          fileSize <= maxImageBytes
    else {
      return false
    }

    let sourceURL = URL(fileURLWithPath: imagePath)
    guard let headerHandle = try? FileHandle(forReadingFrom: sourceURL),
          let headerData = try? headerHandle.read(upToCount: 8)
    else {
      return false
    }
    try? headerHandle.close()
    let headerBytes = [UInt8](headerData)
    guard headerBytes.count >= 4,
          headerBytes[0] == 0x89,
          headerBytes[1] == 0x50,
          headerBytes[2] == 0x4E,
          headerBytes[3] == 0x47
    else {
      return false
    }

    // 🛡️ Sentinel: Verify image pixel dimensions before full CGImage decode to prevent pixel-bomb OOMs
    guard let imageSource = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int,
          w > 0, h > 0, w <= 16_384, h <= 16_384, w <= 64_000_000 / h,
          let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
    else {
      return false
    }

    let tempURL = sourceURL.deletingLastPathComponent()
      .appendingPathComponent(".\(UUID().uuidString)_\(sourceURL.lastPathComponent)")
    defer {
      try? fm.removeItem(at: tempURL)
    }

    guard let destination = CGImageDestinationCreateWithURL(
      tempURL as CFURL,
      UTType.png.identifier as CFString,
      1,
      nil
    ) else {
      return false
    }

    var pngDict: [CFString: Any] = [
      kCGImagePropertyPNGDescription: cleanAlt,
    ]
    if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanTitle.isEmpty
    {
      pngDict[kCGImagePropertyPNGTitle] = cleanTitle
    }
    if let cleanCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanCaption.isEmpty
    {
      pngDict[kCGImagePropertyPNGComment] = cleanCaption
    }

    let tiffDict: [CFString: Any] = [
      kCGImagePropertyTIFFImageDescription: cleanAlt,
    ]

    let properties: [CFString: Any] = [
      kCGImagePropertyPNGDictionary: pngDict,
      kCGImagePropertyTIFFDictionary: tiffDict,
    ]

    let mutableMetadata = CGImageMetadataCreateMutable()
    if let tag = CGImageMetadataTagCreate(
         kCGImageMetadataNamespaceDublinCore,
         kCGImageMetadataPrefixDublinCore,
         "description" as CFString,
         .string,
         cleanAlt as CFString
       )
    {
      CGImageMetadataSetTagWithPath(mutableMetadata, nil, "dc:description" as CFString, tag)
      CGImageDestinationAddImageAndMetadata(
        destination,
        cgImage,
        mutableMetadata,
        properties as CFDictionary
      )
    } else {
      CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
    }

    guard CGImageDestinationFinalize(destination) else {
      return false
    }

    do {
      _ = try fm.replaceItemAt(sourceURL, withItemAt: tempURL)
      return true
    } catch {
      return false
    }
  }

  private func shareMediaWithText(
    filePath: String,
    mimeType: String,
    text: String,
    altText: String,
    caption: String,
    title: String?,
    clipboardText: String?,
    originRect: CGRect,
    result: @escaping FlutterResult
  ) {
    let cleanAlt = altText.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanClipboard = clipboardText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effectiveClipboard = !cleanClipboard.isEmpty ? cleanClipboard : cleanText

    DispatchQueue.global(qos: .userInitiated).async {
      if mimeType.lowercased().hasPrefix("image/png") && !cleanAlt.isEmpty {
        _ = Self.embedPngAccessibilityMetadata(
          imagePath: filePath,
          altText: cleanAlt,
          caption: caption,
          title: title
        )
      }

      DispatchQueue.main.async {
        guard FileManager.default.fileExists(atPath: filePath) else {
          result(false)
          return
        }

        if !effectiveClipboard.isEmpty {
          UIPasteboard.general.string = effectiveClipboard
        }

        let fileURL = URL(fileURLWithPath: filePath)
        let mediaSource = AccessibleMediaActivityItemSource(
          fileURL: fileURL,
          mimeType: mimeType,
          title: title,
          altText: cleanAlt
        )
        var activityItems: [Any] = [mediaSource]
        if !cleanText.isEmpty {
          activityItems.append(
            AccessibleTextActivityItemSource(
              text: cleanText,
              subject: title
            )
          )
        }

        guard let topVC = Self.topViewController() else {
          result(false)
          return
        }

        let activityVC = UIActivityViewController(
          activityItems: activityItems,
          applicationActivities: nil
        )
        if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanTitle.isEmpty
        {
          activityVC.setValue(cleanTitle, forKey: "subject")
        }

        let isIpad = UIDevice.current.userInterfaceIdiom == .pad
        if isIpad, let popover = activityVC.popoverPresentationController {
          popover.sourceView = topVC.view
          var sourceRect = originRect
          if topVC.view.window != nil && !sourceRect.isEmpty {
            sourceRect = topVC.view.convert(originRect, from: nil)
          }
          if sourceRect.isEmpty {
            let bounds = topVC.view.bounds
            sourceRect = CGRect(
              x: bounds.midX - 1.0,
              y: bounds.midY - 1.0,
              width: 2.0,
              height: 2.0
            )
          }
          popover.sourceRect = sourceRect
        }

        var didCompleteCallback = false
        activityVC.completionWithItemsHandler = { _, _, _, _ in
          guard !didCompleteCallback else { return }
          didCompleteCallback = true
          result(true)
        }

        topVC.present(activityVC, animated: true, completion: nil)
      }
    }
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes
      .flatMap(\.windows)
      .first(where: { $0.isKeyWindow }) ?? scenes.flatMap(\.windows).first
    guard var current = keyWindow?.rootViewController else {
      return nil
    }
    while let presented = current.presentedViewController {
      current = presented
    }
    if let nav = current as? UINavigationController, let visible = nav.visibleViewController {
      return visible
    }
    return current
  }
}

private final class AccessibleMediaActivityItemSource: NSObject, UIActivityItemSource {
  private let fileURL: URL
  private let mimeType: String
  private let title: String?
  private let altText: String

  init(fileURL: URL, mimeType: String, title: String?, altText: String) {
    self.fileURL = fileURL
    self.mimeType = mimeType.lowercased()
    self.title = title
    self.altText = altText
    super.init()
  }

  func activityViewControllerPlaceholderItem(
    _ activityViewController: UIActivityViewController
  ) -> Any {
    return fileURL
  }

  func activityViewController(
    _ activityViewController: UIActivityViewController,
    itemForActivityType activityType: UIActivity.ActivityType?
  ) -> Any? {
    return fileURL
  }

  func activityViewController(
    _ activityViewController: UIActivityViewController,
    dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?
  ) -> String {
    if mimeType.hasPrefix("video/") {
      return UTType.mpeg4Movie.identifier
    }
    return UTType.png.identifier
  }

  func activityViewControllerLinkMetadata(
    _ activityViewController: UIActivityViewController
  ) -> LPLinkMetadata? {
    let metadata = LPLinkMetadata()
    metadata.originalURL = fileURL
    metadata.url = fileURL
    if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
       !cleanTitle.isEmpty
    {
      metadata.title = cleanTitle
    } else if !altText.isEmpty {
      metadata.title = altText
    }
    if mimeType.hasPrefix("image/"), let image = UIImage(contentsOfFile: fileURL.path) {
      metadata.imageProvider = NSItemProvider(object: image)
    }
    return metadata
  }
}

private final class AccessibleTextActivityItemSource: NSObject, UIActivityItemSource {
  private let text: String
  private let subject: String?

  init(text: String, subject: String?) {
    self.text = text
    self.subject = subject
    super.init()
  }

  func activityViewControllerPlaceholderItem(
    _ activityViewController: UIActivityViewController
  ) -> Any {
    return text
  }

  func activityViewController(
    _ activityViewController: UIActivityViewController,
    itemForActivityType activityType: UIActivity.ActivityType?
  ) -> Any? {
    return text
  }

  func activityViewController(
    _ activityViewController: UIActivityViewController,
    subjectForActivityType activityType: UIActivity.ActivityType?
  ) -> String {
    return subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  func activityViewControllerLinkMetadata(
    _ activityViewController: UIActivityViewController
  ) -> LPLinkMetadata? {
    // Return nil so Item 1's rich media preview thumbnail is preserved in the Share Sheet.
    return nil
  }
}
