import Foundation

struct HLSVariant: Identifiable, Equatable, Sendable {
  let url: URL
  let width: Int
  let height: Int
  let bandwidth: Double
  let frameRate: Double
  let externalMedia: Bool
  var codecs: String = ""
  // A second master (for example DASH) owns its own audio and video tracks.
  var trackManifest: URL?
  struct LiveAudio: Equatable, Sendable {
    let url: URL
    let duration: Int
    let bandwidth: Int
  }
  var liveAudio: LiveAudio?
  var manualOnly = false
  var isSource: Bool { width == 0 && height == 0 }
  var isPortrait: Bool { height > width }
  var id: String { "\(width)x\(height):\(Int(frameRate.rounded())):\(externalMedia):\(codecs)" }
  var label: String {
    guard height > 0 else { return "Source" }
    let codec = codecs.lowercased()
    let suffix: String
    if codec.contains("hvc") || codec.contains("hev") || codec.contains("h265") { suffix = " · HEVC" }
    else if codec.contains("vp9") || codec.contains("vp09") { suffix = " · VP9" }
    else if codec.contains("av01") { suffix = " · AV1" }
    else { suffix = "" }
    return "\(min(width, height))p" + (isPortrait ? " · Portrait" : "")
      + (frameRate > 30 ? " · \(Int(frameRate.rounded())) fps" : "") + suffix
      + (manualOnly ? " · Experimental" : "")
  }
  func playbackURL(master: URL) -> URL { trackManifest ?? (externalMedia ? master : url) }

  static func ranked(_ variants: [HLSVariant]) -> [HLSVariant] {
    variants.sorted {
      if $0.isSource != $1.isSource { return $0.isSource }
      let leftPixels = $0.width * $0.height, rightPixels = $1.width * $1.height
      if leftPixels != rightPixels { return leftPixels > rightPixels }
      if $0.isPortrait != $1.isPortrait { return !$0.isPortrait }
      if $0.frameRate != $1.frameRate { return $0.frameRate > $1.frameRate }
      return $0.bandwidth > $1.bandwidth
    }
  }

  static func merging(_ primary: [HLSVariant], with extra: [HLSVariant]) -> [HLSVariant] {
    var result = primary
    for candidate in extra where !result.contains(where: {
      $0.width == candidate.width && $0.height == candidate.height &&
        ($0.frameRate == 0 || candidate.frameRate == 0 || $0.frameRate.rounded() == candidate.frameRate.rounded())
    }) {
      result.append(candidate)
    }
    return ranked(result)
  }
}

enum HLSPlaylist {
  private static let attributePattern = try! NSRegularExpression(
    pattern: #"([A-Z0-9-]+)=("[^"]*"|[^,\r\n]*)"#)
  static func attributes(_ line: String) -> [String: String] {
    var result: [String: String] = [:]
    for match in attributePattern.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
      guard let key = Range(match.range(at: 1), in: line),
        let value = Range(match.range(at: 2), in: line)
      else { continue }
      result[String(line[key])] = String(line[value]).trimmingCharacters(
        in: CharacterSet(charactersIn: "\""))
    }
    return result
  }

  static func variants(_ text: String, base: URL) -> [HLSVariant] {
    guard text.hasPrefix("#EXTM3U") else { return [] }
    let lines = text.components(separatedBy: .newlines).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    let externalGroups = Set(
      lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }.compactMap { line -> String? in
        let fields = attributes(line)
        return fields["URI"] == nil ? nil : fields["GROUP-ID"]
      })
    var pending: [String: String]?
    var result: [HLSVariant] = []
    var indices: [String: Int] = [:]
    for line in lines {
      if line.hasPrefix("#EXT-X-STREAM-INF:") {
        pending = attributes(line)
        continue
      }
      guard !line.isEmpty, !line.hasPrefix("#"), let fields = pending else { continue }
      pending = nil
      let dimensions = (fields["RESOLUTION"] ?? "").split(separator: "x").compactMap { Int($0) }
      let sourceVideo = dimensions == [0, 0] && fields["VIDEO"] != nil
      let bandwidth = Double(fields["BANDWIDTH"] ?? "") ?? 0
      let frameRate = Double(fields["FRAME-RATE"] ?? "") ?? 0
      guard dimensions.count == 2,
        sourceVideo || dimensions.allSatisfy({ $0 > 0 && $0 <= 16_384 }),
        bandwidth.isFinite, bandwidth >= 0, bandwidth <= 1_000_000_000,
        frameRate.isFinite, frameRate >= 0, frameRate <= 240,
        let url = URL(string: line, relativeTo: base)?.absoluteURL,
        url.scheme == "https", url.host != nil, url.user == nil, url.password == nil
      else { continue }
      let external = [fields["AUDIO"], fields["VIDEO"]].compactMap { $0 }.contains {
        externalGroups.contains($0)
      }
      let variant = HLSVariant(
        url: url, width: dimensions[0], height: dimensions[1],
        bandwidth: bandwidth, frameRate: frameRate, externalMedia: external, codecs: fields["CODECS"] ?? "")
      let id = variant.id
      if let index = indices[id] {
        if bandwidth > result[index].bandwidth { result[index] = variant }
      } else {
        indices[id] = result.count
        result.append(variant)
      }
    }
    return HLSVariant.ranked(result)
  }
}

// Expose advertised open segments to the existing reader; media stays on the CDN.
enum HLSLowLatency {
  static let preferenceKey = "lowLatency"

  static func migratePreference() {
    let defaults = UserDefaults.standard
    guard defaults.object(forKey: preferenceKey) == nil else { return }
    let legacy = ["twitchLowLatency", "kickLowLatency", "youtubeLowLatency", "angelthumpLowLatency", "linkersLowLatency"]
    defaults.set(legacy.contains { defaults.bool(forKey: $0) }, forKey: preferenceKey)
  }

  static func supports(_ provider: StreamSource.Provider) -> Bool {
    switch provider {
    case .twitch, .kick, .youtube, .angelthump, .linkers: return true
    default: return false
    }
  }

  static func enabled(for provider: StreamSource.Provider) -> Bool {
    supports(provider) && UserDefaults.standard.bool(forKey: preferenceKey)
  }

  static func expand(_ text: String, provider: StreamSource.Provider = .twitch) -> String {
    let prefetch = provider == .kick ? "#EXT-X-PREFETCH" : "#EXT-X-TWITCH-PREFETCH"
    guard (provider == .twitch || provider == .kick) && text.contains(prefetch + ":"),
      !text.contains("#EXT-X-ENDLIST"), let playlist = TwitchAdPlaylist(text),
      provider != .twitch || !playlist.hasAds,
      !playlist.segments.contains(where: { $0.encrypted }) else { return text }
    let duration = playlist.segments.reduce(0) { $0 + $1.duration } / Double(playlist.segments.count)
    var seen = Set(playlist.segments.compactMap { $0.lines.last })
    var lines: [String] = []
    var discontinuity = false
    for line in text.components(separatedBy: .newlines) {
      if line == "#EXT-X-DISCONTINUITY" || line == prefetch + "-DISCONTINUITY" { discontinuity = true }
      if !line.isEmpty, !line.hasPrefix("#") { discontinuity = false }
      if line.hasPrefix(prefetch + ":"), !discontinuity {
        let address = String(line.dropFirst(prefetch.count + 1))
        guard let url = URL(string: address), url.scheme == nil || url.scheme == "https",
          !address.isEmpty, seen.insert(address).inserted else { continue }
        lines += ["#EXTINF:\(duration),live", address]
      } else { lines.append(line) }
    }
    return lines.joined(separator: "\n")
  }
}

enum AngelEdge: String, CaseIterable, Identifiable, Sendable {
  case newYork = "nyc1"
  case sanFrancisco = "sfo1"
  case amsterdam = "ams1"
  case frankfurt = "fra1"
  case singapore = "sgp1"
  var id: String { rawValue }
  var name: String {
    switch self {
    case .newYork: return "New York"
    case .sanFrancisco: return "San Francisco"
    case .amsterdam: return "Amsterdam"
    case .frankfurt: return "Frankfurt"
    case .singapore: return "Singapore"
    }
  }
  func replacingHost(in url: URL) -> URL? {
    guard url.scheme == "https", let host = url.host,
      host.hasSuffix(".angelthump.com"),
      !["vigor.angelthump.com", "api.angelthump.com"].contains(host),
      url.path.hasPrefix("/hls/")
    else { return nil }
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    components?.host = "\(rawValue).angelthump.com"
    return components?.url
  }
}
