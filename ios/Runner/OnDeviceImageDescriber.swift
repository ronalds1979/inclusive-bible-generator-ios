import CoreGraphics
import Flutter
import Foundation
import ImageIO
import Vision

/// Zero-cost, 100% offline on-device image description bridge for iOS powered
/// by Apple's `Vision` scene taxonomy (`VNClassifyImageRequest`) combined with
/// CoreGraphics luminance & color-palette analysis.
///
/// Generates concise, screen-reader-friendly Alt-Text descriptions natively in
/// English (`en`), Brazilian Portuguese (`pt-BR`), and Spanish (`es`) with no
/// API keys, no network calls, and no model downloads required.
final class OnDeviceImageDescriber {
  static let channelName = "com.ronalds1979.inclusivebible/gemini_nano"

  private static let maxImageBytes: Int = 20 * 1024 * 1024
  private static let maxImageDimension: Int = 16_384
  private static let maxImagePixels: Int = 64_000_000

  private let workQueue = DispatchQueue(
    label: "com.ronalds1979.inclusivebible.vision_describer",
    qos: .userInitiated
  )

  enum LightingMood: Equatable {
    case nightDark
    case softDusk
    case balancedNatural
    case brightAiry
  }

  enum PaletteTone: Equatable {
    case goldenWarm
    case sereneBlue
    case lushGreen
    case warmTerracotta
    case softLavender
    case neutralMinimal
    case deepStarryNavy
  }

  struct SceneProfile: Equatable {
    let lighting: LightingMood
    let palette: PaletteTone
    let matchedThemes: [String]
  }

  func checkAvailability(completion: @escaping (String) -> Void) {
    DispatchQueue.main.async {
      completion("available")
    }
  }

  func describeImage(
    imageBytes: Data?,
    imagePath: String?,
    targetLanguage: String?,
    onSuccess: @escaping (String) -> Void,
    onError: @escaping (String, String) -> Void
  ) {
    let resolvedLang = Self.normalizeLanguage(targetLanguage)
    workQueue.async {
      guard let cgImage = Self.decodeValidatedThumbnail(
        imageBytes: imageBytes,
        imagePath: imagePath,
        maxPixelSize: 768
      ) else {
        DispatchQueue.main.async {
          onError("invalid_image", "Could not decode image for on-device Vision description.")
        }
        return
      }

      let (lighting, palette) = Self.analyzeColorAndLighting(cgImage: cgImage)
      let visionThemes = Self.classifySceneThemes(cgImage: cgImage)
      let profile = SceneProfile(
        lighting: lighting,
        palette: palette,
        matchedThemes: visionThemes
      )
      let description = Self.composeLocalizedDescription(
        profile: profile,
        language: resolvedLang
      )

      DispatchQueue.main.async {
        if description.isEmpty {
          onError("empty_result", "On-device Vision returned an empty description.")
        } else {
          onSuccess(description)
        }
      }
    }
  }

  static func normalizeLanguage(_ raw: String?) -> String {
    let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.hasPrefix("pt") { return "pt-BR" }
    if lower.hasPrefix("es") { return "es" }
    return "en"
  }

  private static func decodeValidatedThumbnail(
    imageBytes: Data?,
    imagePath: String?,
    maxPixelSize: Int
  ) -> CGImage? {
    let source: CGImageSource?
    if let bytes = imageBytes, !bytes.isEmpty {
      guard bytes.count <= maxImageBytes,
            VerseVideoMuxer.hasValidImageHeader(bytes)
      else {
        return nil
      }
      source = CGImageSourceCreateWithData(bytes as CFData, nil)
    } else if let path = imagePath, !path.isEmpty {
      let fm = FileManager.default
      // 🛡️ Sentinel: Reject symbolic links before opening local image paths
      guard fm.fileExists(atPath: path),
            let attrs = try? fm.attributesOfItem(atPath: path),
            (attrs[.type] as? FileAttributeType) != .typeSymbolicLink,
            let fileSize = attrs[.size] as? UInt64,
            fileSize > 0,
            fileSize <= UInt64(maxImageBytes)
      else {
        return nil
      }
      let url = URL(fileURLWithPath: path)
      guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
      let header = (try? handle.read(upToCount: 16)) ?? Data()
      try? handle.close()
      guard VerseVideoMuxer.hasValidImageHeader(header) else { return nil }
      source = CGImageSourceCreateWithURL(url as CFURL, nil)
    } else {
      return nil
    }

    guard let imageSource = source,
          let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int,
          w > 0, h > 0,
          w <= maxImageDimension, h <= maxImageDimension,
          w <= maxImagePixels / h
    else {
      return nil
    }

    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary)
  }

  private static func classifySceneThemes(cgImage: CGImage) -> [String] {
    var themes: [String] = []
    let classifyRequest = VNClassifyImageRequest()
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

    do {
      try handler.perform([classifyRequest])
      if let observations = classifyRequest.results {
        let confident = observations
          .filter { $0.confidence >= 0.18 }
          .prefix(8)
          .map { $0.identifier.lowercased() }
        themes = mapIdentifiersToSemanticThemes(confident)
      }
    } catch {
      // Simulator or restricted Vision context falls back to color & lighting synthesis.
    }
    return themes
  }

  static func mapIdentifiersToSemanticThemes(_ identifiers: [String]) -> [String] {
    var ordered: [String] = []
    func addUnique(_ key: String) {
      if !ordered.contains(key) && ordered.count < 2 {
        ordered.append(key)
      }
    }

    for raw in identifiers {
      if raw.contains("sunrise") || raw.contains("sunset") || raw.contains("dawn") || raw.contains("dusk") || raw.contains("horizon") {
        addUnique("horizon")
      } else if raw.contains("ocean") || raw.contains("sea") || raw.contains("water") || raw.contains("lake") || raw.contains("beach") || raw.contains("wave") || raw.contains("river") {
        addUnique("water")
      } else if raw.contains("mountain") || raw.contains("hill") || raw.contains("valley") || raw.contains("cliff") || raw.contains("canyon") {
        addUnique("mountains")
      } else if raw.contains("forest") || raw.contains("tree") || raw.contains("wood") || raw.contains("foliage") || raw.contains("plant") || raw.contains("leaf") || raw.contains("flower") || raw.contains("grass") {
        addUnique("foliage")
      } else if raw.contains("night") || raw.contains("star") || raw.contains("astronomy") || raw.contains("galaxy") {
        addUnique("stars")
      } else if raw.contains("sky") || raw.contains("cloud") {
        addUnique("sky")
      } else if raw.contains("road") || raw.contains("path") || raw.contains("trail") || raw.contains("walkway") {
        addUnique("path")
      } else if raw.contains("bread") || raw.contains("food") || raw.contains("wheat") || raw.contains("grain") {
        addUnique("bread")
      } else if raw.contains("person") || raw.contains("people") || raw.contains("adult") || raw.contains("hand") || raw.contains("portrait") {
        addUnique("people")
      }
    }
    return ordered
  }

  static func analyzeColorAndLighting(cgImage: CGImage) -> (LightingMood, PaletteTone) {
    let sampleSize = 32
    var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    guard let ctx = CGContext(
      data: &pixels,
      width: sampleSize,
      height: sampleSize,
      bitsPerComponent: 8,
      bytesPerRow: sampleSize * 4,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      return (.balancedNatural, .neutralMinimal)
    }

    ctx.interpolationQuality = .medium
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

    var rSum = 0.0
    var gSum = 0.0
    var bSum = 0.0
    var lumSum = 0.0
    let count = Double(sampleSize * sampleSize)

    for i in 0..<(sampleSize * sampleSize) {
      let base = i * 4
      let r = Double(pixels[base]) / 255.0
      let g = Double(pixels[base + 1]) / 255.0
      let b = Double(pixels[base + 2]) / 255.0
      rSum += r
      gSum += g
      bSum += b
      lumSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    let meanR = rSum / count
    let meanG = gSum / count
    let meanB = bSum / count
    let meanLum = lumSum / count

    let lighting: LightingMood
    if meanLum < 0.20 {
      lighting = .nightDark
    } else if meanLum < 0.42 {
      lighting = .softDusk
    } else if meanLum < 0.74 {
      lighting = .balancedNatural
    } else {
      lighting = .brightAiry
    }

    let maxCh = max(meanR, max(meanG, meanB))
    let minCh = min(meanR, min(meanG, meanB))
    let delta = maxCh - minCh
    let sat = maxCh > 0.001 ? (delta / maxCh) : 0.0

    if sat < 0.13 {
      return (lighting, meanLum < 0.22 ? .deepStarryNavy : .neutralMinimal)
    }

    var hue = 0.0
    if delta > 0.0001 {
      if maxCh == meanR {
        hue = 60.0 * (((meanG - meanB) / delta).truncatingRemainder(dividingBy: 6.0))
      } else if maxCh == meanG {
        hue = 60.0 * (((meanB - meanR) / delta) + 2.0)
      } else {
        hue = 60.0 * (((meanR - meanG) / delta) + 4.0)
      }
      if hue < 0 { hue += 360.0 }
    }

    let palette: PaletteTone
    if hue >= 22 && hue < 68 {
      palette = .goldenWarm
    } else if hue < 22 || hue >= 340 {
      palette = .warmTerracotta
    } else if hue >= 68 && hue < 168 {
      palette = .lushGreen
    } else if hue >= 168 && hue < 255 {
      palette = meanLum < 0.22 ? .deepStarryNavy : .sereneBlue
    } else {
      palette = .softLavender
    }

    return (lighting, palette)
  }

  static func composeLocalizedDescription(
    profile: SceneProfile,
    language: String
  ) -> String {
    let primaryTheme = profile.matchedThemes.first
    switch language {
    case "pt-BR":
      let subject = portugueseSubject(for: primaryTheme)
      let palette = portuguesePalette(for: profile.palette)
      let light = portugueseLighting(for: profile.lighting)
      return "\(subject) em \(palette), com \(light)."
    case "es":
      let subject = spanishSubject(for: primaryTheme)
      let palette = spanishPalette(for: profile.palette)
      let light = spanishLighting(for: profile.lighting)
      return "\(subject) en \(palette), con \(light)."
    default:
      let subject = englishSubject(for: primaryTheme)
      let palette = englishPalette(for: profile.palette)
      let light = englishLighting(for: profile.lighting)
      return "\(subject) in \(palette) with \(light)."
    }
  }

  private static func englishSubject(for theme: String?) -> String {
    switch theme {
    case "horizon": return "Serene horizon landscape at sunrise or sunset"
    case "water": return "Calm water and gentle waves scene"
    case "mountains": return "Tranquil mountain and hillside landscape"
    case "foliage": return "Peaceful natural foliage and botanical scene"
    case "stars": return "Quiet night sky scene"
    case "sky": return "Expansive sky with soft clouds"
    case "path": return "Peaceful sunlit path winding forward"
    case "bread": return "Warm rustic table scene with bread"
    case "people": return "Contemplative devotional scene with human figures"
    default: return "Serene devotional background backdrop"
    }
  }

  private static func englishPalette(for palette: PaletteTone) -> String {
    switch palette {
    case .goldenWarm: return "warm golden and amber tones"
    case .sereneBlue: return "calm ocean and sky-blue tones"
    case .lushGreen: return "natural forest-green tones"
    case .warmTerracotta: return "warm earthy terracotta tones"
    case .softLavender: return "soft twilight purple tones"
    case .neutralMinimal: return "clean neutral minimalist tones"
    case .deepStarryNavy: return "deep midnight-blue tones"
    }
  }

  private static func englishLighting(for lighting: LightingMood) -> String {
    switch lighting {
    case .nightDark: return "low, tranquil evening lighting"
    case .softDusk: return "soft, shaded atmospheric lighting"
    case .balancedNatural: return "balanced natural lighting"
    case .brightAiry: return "bright, airy illumination"
    }
  }

  private static func portugueseSubject(for theme: String?) -> String {
    switch theme {
    case "horizon": return "Paisagem serena de horizonte ao amanhecer ou pôr do sol"
    case "water": return "Cena tranquila de águas calmas e ondas suaves"
    case "mountains": return "Paisagem serena de montanhas e colinas"
    case "foliage": return "Cena natural tranquila com folhagens e vegetação"
    case "stars": return "Cena silenciosa de céu noturno"
    case "sky": return "Céu amplo com nuvens suaves"
    case "path": return "Caminho sereno seguindo adiante na paisagem"
    case "bread": return "Cena acolhedora de mesa rústica com pão"
    case "people": return "Cena devocional contemplativa com figuras humanas"
    default: return "Fundo devocional sereno e acolhedor"
    }
  }

  private static func portuguesePalette(for palette: PaletteTone) -> String {
    switch palette {
    case .goldenWarm: return "tons dourados e âmbar acolhedores"
    case .sereneBlue: return "tons serenos de azul celeste e oceano"
    case .lushGreen: return "tons verdes suaves da natureza"
    case .warmTerracotta: return "tons terrosos e terracota suaves"
    case .softLavender: return "tons suaves de lavanda e crepúsculo"
    case .neutralMinimal: return "tons neutros e minimalistas"
    case .deepStarryNavy: return "tons profundos de azul-marinho noturno"
    }
  }

  private static func portugueseLighting(for lighting: LightingMood) -> String {
    switch lighting {
    case .nightDark: return "iluminação noturna suave e tranquila"
    case .softDusk: return "luz suave de meia-luz"
    case .balancedNatural: return "iluminação natural equilibrada"
    case .brightAiry: return "iluminação clara e arejada"
    }
  }

  private static func spanishSubject(for theme: String?) -> String {
    switch theme {
    case "horizon": return "Paisaje sereno del horizonte al amanecer o atardecer"
    case "water": return "Escena tranquila de aguas calmas y olas suaves"
    case "mountains": return "Paisaje sereno de montañas y colinas"
    case "foliage": return "Escena natural tranquila con follaje y vegetación"
    case "stars": return "Escena silenciosa de cielo nocturno"
    case "sky": return "Cielo amplio con nubes suaves"
    case "path": return "Sendero sereno que avanza en el paisaje"
    case "bread": return "Escena cálida de mesa rústica con pan"
    case "people": return "Escena devocional contemplativa con figuras humanas"
    default: return "Fondo devocional sereno y acogedor"
    }
  }

  private static func spanishPalette(for palette: PaletteTone) -> String {
    switch palette {
    case .goldenWarm: return "tonos cálidos dorados y ámbar"
    case .sereneBlue: return "tonos serenos de azul cielo y océano"
    case .lushGreen: return "tonos verdes suaves de la naturaleza"
    case .warmTerracotta: return "tonos cálidos de terracota y tierra"
    case .softLavender: return "tonos suaves de lavanda crepuscular"
    case .neutralMinimal: return "tonos neutros y minimalistas"
    case .deepStarryNavy: return "tonos profundos de azul marino nocturno"
    }
  }

  private static func spanishLighting(for lighting: LightingMood) -> String {
    switch lighting {
    case .nightDark: return "iluminación nocturna tenue y tranquila"
    case .softDusk: return "luz suave y envolvente"
    case .balancedNatural: return "iluminación natural equilibrada"
    case .brightAiry: return "iluminación clara y luminosa"
    }
  }
}
