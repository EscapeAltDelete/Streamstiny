import Foundation

struct PlaybackMedia: Sendable {
  let url: URL
  let variants: [HLSVariant]?
  let headers: [String: String]
  var additionalQualities: (@Sendable () async throws -> (tracks: [HLSVariant], heights: Set<Int>))?
  var advertisedHeights: Set<Int> = []
  func expanded(with primary: [HLSVariant]) async throws -> PlaybackMedia {
    guard let additionalQualities else { return self }
    let extra = try await additionalQualities()
    var result = PlaybackMedia(url, variants: HLSVariant.merging(primary, with: extra.tracks), headers: headers)
    result.advertisedHeights = advertisedHeights.union(extra.heights)
    return result
  }
  init(
    _ url: URL, variants: [HLSVariant]? = nil,
    headers: [String: String] = [:]
  ) {
    self.url = url
    self.variants = variants
    self.headers = headers
  }
}

enum PlaybackFailure: LocalizedError {
  case offline, unavailable, restricted
  case http(Int)
  var errorDescription: String? {
    switch self {
    case .offline: return "This channel is offline. Choose another stream from the player menu."
    case .unavailable:
      return "This provider has not supplied playable native video for this source."
    case .restricted:
      return "This video requires provider authorization or an unsupported protected player."
    case .http(let status):
      return "The playback service returned HTTP \(status). Try again shortly."
    }
  }
}

extension URLSession {
  func dashVariants(at url: URL) async throws -> [HLSVariant] {
    let data = try await playbackData(for: URLRequest(url: url))
    return try DASHManifest(url: url).variants(in: data)
  }

  func playbackData(for request: URLRequest) async throws -> Data {
    let (data, response) = try await self.data(for: request)
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    guard response.statusCode == 200 else { throw PlaybackFailure.http(response.statusCode) }
    guard data.count <= 8 * 1024 * 1024 else { throw PlaybackFailure.unavailable }
    return data
  }
}

// Read the track list only. KSPlayer handles timing, live updates and audio
// synchronization by opening the original MPD, never a video-only segment.
final class DASHManifest: NSObject, XMLParserDelegate {
  private let url: URL
  private var adaptation: [String: String] = [:]
  private var video: [HLSVariant] = []
  private var hasAudio = false
  private var protected = false
  private var periods = 0

  init(url: URL) { self.url = url }

  func variants(in data: Data) throws -> [HLSVariant] {
    guard data.range(of: Data("<!DOCTYPE".utf8)) == nil else { throw PlaybackFailure.unavailable }
    let parser = XMLParser(data: data)
    parser.delegate = self
    parser.shouldResolveExternalEntities = false
    guard parser.parse(), periods == 1 else { throw PlaybackFailure.unavailable }
    guard !protected else { throw PlaybackFailure.restricted }
    guard hasAudio, !video.isEmpty else { throw PlaybackFailure.unavailable }
    return HLSVariant.merging([], with: HLSVariant.ranked(video))
  }

  func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
    qualifiedName: String?, attributes fields: [String: String]) {
    switch name {
    case "Period": periods += 1
    case "ContentProtection": protected = true
    case "AdaptationSet": adaptation = fields
    case "Representation":
      func value(_ key: String) -> String? { fields[key] ?? adaptation[key] }
      let mime = value("mimeType") ?? ""
      if mime.hasPrefix("audio/") || value("contentType") == "audio" { hasAudio = true; return }
      guard mime.hasPrefix("video/") || value("contentType") == "video",
        let width = value("width").flatMap(Int.init), let height = value("height").flatMap(Int.init),
        (1...16384).contains(width), (1...16384).contains(height),
        let bandwidth = value("bandwidth").flatMap(Double.init), bandwidth.isFinite, bandwidth > 0 else { return }
      let rate = (value("frameRate") ?? "0").split(separator: "/", maxSplits: 1)
      guard let first = rate.first, let numerator = Double(first) else { return }
      let fps = numerator / (rate.count == 2 ? Double(rate[1]) ?? 0 : 1)
      guard (0...240).contains(fps) else { return }
      video.append(HLSVariant(url: url, width: width, height: height, bandwidth: bandwidth,
        frameRate: fps, externalMedia: true, codecs: value("codecs") ?? "", trackManifest: url))
    default: break
    }
  }
}

// Only media returned by public viewer interfaces is used.
actor PlaybackResolver {
  static let userAgent =
    "Streamstiny/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")"
  private let session: URLSession
  private lazy var youtube = YouTubeResolver(session: session)
  private lazy var twitch = TwitchResolver(session: session)
  private lazy var linkersViewer = UUID().uuidString.lowercased()
  init(configuration config: URLSessionConfiguration = .ephemeral) {
    config.timeoutIntervalForRequest = 20
    config.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
    config.httpMaximumConnectionsPerHost = 4
    session = URLSession(configuration: config)
  }

  deinit { session.invalidateAndCancel() }

  func liveManifest(for variant: HLSVariant) async throws -> String {
    guard let audio = variant.liveAudio else { throw PlaybackFailure.unavailable }
    async let videoHead = liveSequence(variant.url, signature: [0x1a, 0x45, 0xdf, 0xa3])
    async let audioHead = liveSequence(audio.url, signature: Array("ftyp".utf8), offset: 4)
    let (video, sound) = try await (videoHead, audioHead)
    guard abs(video - sound) <= 1 else { throw PlaybackFailure.unavailable }
    return try YouTubeResolver.liveManifest(variant, head: min(video, sound), now: Date())
  }

  private func liveSequence(_ url: URL, signature: [UInt8], offset: Int = 0) async throws -> Int {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
    request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 206,
      data.dropFirst(offset).starts(with: signature),
      let head = http.value(forHTTPHeaderField: "X-Head-Seqnum").flatMap(Int.init),
      (1...Int(Int32.max)).contains(head) else { throw PlaybackFailure.unavailable }
    return head
  }

  func twitchAlternative(_ source: StreamSource, playerType: String) async throws -> PlaybackMedia {
    try await twitch.alternative(source, playerType: playerType)
  }

  // Decoder EOF is not stream termination. Only a valid media playlist can
  // confirm ENDLIST; HTTP failures and malformed responses remain retryable.
  func ended(at url: URL) async throws -> Bool {
    func playlist(_ url: URL) async throws -> (String, URL) {
      let (data, response) = try await session.data(from: url)
      try Task.checkCancellation()
      guard let response = response as? HTTPURLResponse else { throw PlaybackFailure.unavailable }
      guard response.statusCode == 200 else { throw PlaybackFailure.http(response.statusCode) }
      guard data.count <= 2 * 1024 * 1024 else { throw PlaybackFailure.unavailable }
      let text = String(decoding: data, as: UTF8.self)
      guard text.hasPrefix("#EXTM3U") else { throw PlaybackFailure.unavailable }
      return (text, response.url ?? url)
    }
    let (initial, base) = try await playlist(url)
    let text: String
    if initial.contains("#EXT-X-STREAM-INF:") {
      guard let variant = HLSPlaylist.variants(initial, base: base).first else { throw PlaybackFailure.unavailable }
      text = try await playlist(variant.url).0
    } else { text = initial }
    guard text.contains("#EXTINF:") else { throw PlaybackFailure.unavailable }
    return text.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "#EXT-X-ENDLIST" }
  }

  func variants(at url: URL) async throws -> [HLSVariant] {
    if url.pathExtension.lowercased() == "mpd" {
      return try await session.dashVariants(at: url)
    }
    guard url.pathExtension.lowercased() == "m3u8" else { return [] }
    let (data, response) = try await session.data(from: url)
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      data.count <= 2 * 1024 * 1024
    else { throw PlaybackFailure.unavailable }
    let text = String(decoding: data, as: UTF8.self)
    guard text.hasPrefix("#EXTM3U") else { throw PlaybackFailure.unavailable }
    return HLSPlaylist.variants(text, base: response.url ?? url)
  }

  func verifiedEdge(_ edge: AngelEdge, variant: HLSVariant) async throws -> URL {
    guard !variant.externalMedia, let url = edge.replacingHost(in: variant.url) else {
      throw PlaybackFailure.unavailable
    }
    var request = URLRequest(url: url)
    request.timeoutInterval = 5
    let (data, response) = try await session.data(for: request)
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      response.url?.host == url.host,
      data.count <= 2 * 1024 * 1024
    else { throw PlaybackFailure.unavailable }
    let text = String(decoding: data, as: UTF8.self)
    guard text.hasPrefix("#EXTM3U"),
      let line = text.components(separatedBy: .newlines).last(where: {
        !$0.isEmpty && !$0.hasPrefix("#")
      }),
      let segment = URL(string: line, relativeTo: response.url)?.absoluteURL,
      segment.scheme == "https", segment.host == url.host
    else {
      throw PlaybackFailure.unavailable
    }
    var probe = URLRequest(url: segment)
    probe.timeoutInterval = 5
    probe.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
    let (bytes, result) = try await session.data(for: probe)
    guard let result = result as? HTTPURLResponse, [200, 206].contains(result.statusCode),
      result.url?.host == url.host,
      !bytes.isEmpty, bytes.count <= 8 * 1024 * 1024
    else { throw PlaybackFailure.unavailable }
    return url
  }

  func resolve(_ source: StreamSource) async throws -> PlaybackMedia {
    switch source.provider {
    case .direct:
      guard let url = source.pageURL else { throw SourceError.invalid }
      if url.pathExtension.lowercased() == "mpd" {
        return PlaybackMedia(url, variants: try await session.dashVariants(at: url))
      }
      return PlaybackMedia(url)
    case .kick:
      let json = try await object("https://kick.com/api/v2/channels/\(source.key)")
      guard json["livestream"] is [String: Any] else { throw PlaybackFailure.offline }
      return try media(json["playback_url"] as? String)
    case .linkers:
      var endpoint = URLComponents(string: "https://linkers.ooo/streaming/api/v1/bootstrap")!
      endpoint.queryItems = [URLQueryItem(name: "channel", value: source.key),
        URLQueryItem(name: "viewer", value: linkersViewer)]
      let json = try await object(endpoint.url!.absoluteString, headers: ["Accept": "application/json"])
      try Task.checkCancellation()
      guard let channel = json["channel"] as? [String: Any] else {
        if json["channel"] is NSNull { throw PlaybackFailure.offline }
        throw PlaybackFailure.unavailable
      }
      guard let state = channel["state"] as? String else { throw PlaybackFailure.unavailable }
      if state == "offline" { throw PlaybackFailure.offline }
      guard ["live", "starting", "reconnecting"].contains(state),
        let playback = channel["playback"] as? [String: Any],
        let address = playback["url"] as? String, let url = URL(string: address),
        let host = url.host?.lowercased(), host.hasSuffix(".linkers.ooo"),
        url.pathExtension.lowercased() == "m3u8"
      else { throw PlaybackFailure.unavailable }
      return try media(address)
    case .angelthump:
      let data = try await fetch("https://api.angelthump.com/v3/streams?username=\(source.key)")
      guard let streams = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw PlaybackFailure.unavailable }
      guard let stream = streams.first else { throw PlaybackFailure.offline }
      guard stream["type"] as? String == "live" else { throw PlaybackFailure.unavailable }
      let user = stream["user"] as? [String: Any] ?? [:]
      guard user["password_protect"] as? Bool != true, user["banned"] as? Bool != true else {
        throw PlaybackFailure.restricted
      }
      // Public player identifier, not an account credential. Patreon access stays false.
      let grant = try await object(
        "https://vigor.angelthump.com/\(source.key)/token",
        body: Data(#"{"patreon":false}"#.utf8), headers: ["Identifier": "SwnpX0RnA99YdRj0SPqs"])
      guard let token = grant["token"] as? String else { throw PlaybackFailure.restricted }
      var url = URLComponents(string: "https://vigor.angelthump.com/hls/\(source.key).m3u8")!
      url.queryItems = [URLQueryItem(name: "token", value: token)]
      guard let address = url.url else { throw SourceError.invalid }
      return PlaybackMedia(address)
    case .rumble:
      let json = try await object(
        "https://rumble.com/embedJS/u3/?request=video&ver=2&v=\(source.key)")
      return try media(Self.rumbleURL(json))
    case .vimeo:
      let json = try await object("https://player.vimeo.com/video/\(source.key)/config")
      let request = json["request"] as? [String: Any] ?? [:]
      let files = request["files"] as? [String: Any] ?? [:]
      let progressive = (files["progressive"] as? [[String: Any]] ?? []).compactMap(Self.progressiveVariant)
      if let hls = files["hls"] as? [String: Any],
        let cdns = hls["cdns"] as? [String: [String: Any]]
      {
        let name = hls["default_cdn"] as? String ?? ""
        if let url = cdns[name]?["url"] as? String {
          var result = try media(url)
          if !progressive.isEmpty { result.additionalQualities = { (progressive, []) } }
          return result
        }
      }
      if let best = HLSVariant.ranked(progressive).first {
        return PlaybackMedia(best.url, variants: HLSVariant.merging([], with: progressive))
      }
      throw PlaybackFailure.unavailable
    case .youtube:
      return try await youtube.resolve(source)
    case .facebook:
      guard let page = source.pageURL else { throw SourceError.invalid }
      let html = String(decoding: try await fetch(page.absoluteString), as: UTF8.self)
      return try media(Self.jsonString(in: html, named: "playable_url"))
    case .twitch:
      return try await twitch.resolve(source)
    }
  }

  private static func progressiveVariant(_ file: [String: Any]) -> HLSVariant? {
    guard let address = file["url"] as? String, let url = URL(string: address),
      url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
      let width = file["width"] as? Int, let height = file["height"] as? Int,
      (1...16384).contains(width), (1...16384).contains(height) else { return nil }
    let fps = file["fps"] as? Double ?? 0
    guard (0...240).contains(fps) else { return nil }
    return HLSVariant(url: url, width: width, height: height, bandwidth: 0,
      frameRate: fps, externalMedia: false, codecs: file["codec"] as? String ?? "")
  }

  private func media(_ text: String?) throws -> PlaybackMedia {
    guard let text, let url = URL(string: text), url.scheme == "https", url.host != nil,
      url.user == nil, url.password == nil
    else { throw PlaybackFailure.unavailable }
    return PlaybackMedia(url)
  }
  private func object(_ address: String, body: Data? = nil, headers: [String: String] = [:])
    async throws -> [String: Any]
  {
    let data = try await fetch(address, body: body, headers: headers)
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw PlaybackFailure.unavailable
    }
    return json
  }
  private func fetch(_ address: String, body: Data? = nil, headers: [String: String] = [:])
    async throws -> Data
  {
    guard let url = URL(string: address) else { throw SourceError.invalid }
    var request = URLRequest(url: url)
    request.httpBody = body
    if body != nil {
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    return try await session.playbackData(for: request)
  }

  static func rumbleURL(_ json: [String: Any]) -> String? {
    // Rumble's viewer configuration has used both grouped streams and ua/u maps.
    func urls(_ value: Any) -> [String] {
      if let string = value as? String { return [string] }
      if let dictionary = value as? [String: Any] {
        return dictionary.keys.sorted().flatMap { urls(dictionary[$0]!) }
      }
      if let array = value as? [Any] { return array.flatMap(urls) }
      return []
    }
    return (urls(json["u"] ?? [:]) + urls(json["ua"] ?? [:]))
      .first { URL(string: $0)?.pathExtension.lowercased() == "m3u8" }
  }

  static func jsonObject(in html: String, following marker: String) -> [String: Any]? {
    guard let range = html.range(of: marker),
      let start = html[range.upperBound...].firstIndex(of: "{")
    else { return nil }
    return jsonObject(in: html, from: start)
  }
  static func jsonObject(in html: String, from start: String.Index) -> [String: Any]? {
    guard let data = jsonData(in: html, from: start) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  static func jsonData(in html: String, from start: String.Index) -> Data? {
    var depth = 0
    var quoted = false
    var escaped = false
    // JSON delimiters are ASCII. Scan the watch page's UTF-8 bytes directly,
    // avoiding grapheme segmentation for large embedded player responses.
    let bytes = html.utf8[start...]
    for index in bytes.indices {
      let byte = bytes[index]
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 0x5C { // backslash
          escaped = true
        } else if byte == 0x22 {
          quoted = false
        }
      } else if byte == 0x22 { // quote
        quoted = true
      } else if byte == 0x7B { // {
        depth += 1
      } else if byte == 0x7D { // }
        depth -= 1
        if depth == 0 {
          return Data(bytes[...index])
        }
      }
    }
    return nil
  }
  static func jsonString(in html: String, named name: String) -> String? {
    guard
      let regex = try? NSRegularExpression(
        pattern: "\"" + NSRegularExpression.escapedPattern(for: name)
          + "\"\\s*:\\s*(\"(?:[^\"\\\\]|\\\\.)*\")"),
      let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
      let range = Range(match.range(at: 1), in: html)
    else { return nil }
    return try? JSONSerialization.jsonObject(
      with: Data(html[range].utf8), options: .fragmentsAllowed) as? String
  }
}
