import Foundation

// Resolve on the viewing device: signed Google Video URLs can be tied to its connection.
// Only read the player script's timestamp; no JavaScript runtime or signature deciphering.
actor YouTubeResolver {
  private struct Bootstrap: Sendable {
    let visitor: String?
    let timestamp: Int?
    let created = Date()
  }

  private struct PlayerResponse: Decodable, Sendable {
    struct Status: Decodable, Sendable {
      let status: String
    }
    struct Details: Decodable, Sendable {
      let videoId: String
    }
    struct Streaming: Decodable, Sendable {
      struct Format: Decodable, Sendable {
        let height, width, bitrate, fps, targetDurationSec: Int?
        let mimeType, url: String?
      }
      let hlsManifestUrl: String?
      let dashManifestUrl: String?
      let adaptiveFormats: [Format]?
    }
    let playabilityStatus: Status?
    let videoDetails: Details?
    let streamingData: Streaming?
    var heights: Set<Int> {
      Set((streamingData?.adaptiveFormats ?? []).compactMap(\.height).filter { (1...16384).contains($0) })
    }
  }

  private enum Client: Sendable {
    // Recent Android responses can list VP9 without direct segment URLs.
    // Keep the older direct format request out of the startup race.
    case vision, android, androidDirect, vr

    var name: String { switch self { case .vision: "VISIONOS"; case .android, .androidDirect: "ANDROID"; case .vr: "ANDROID_VR" } }
    var version: String {
      switch self {
      case .vision: "1.02"
      case .android: "21.26.364"
      case .androidDirect: "20.10.38"
      case .vr: "1.65.10"
      }
    }
    var identifier: String { switch self { case .vision: "101"; case .android, .androidDirect: "3"; case .vr: "28" } }
    var userAgent: String {
      if self == .vr {
        return "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
      }
      return self == .vision
        ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        : "com.google.android.youtube/\(version) (Linux; U; Android 11) gzip"
    }
    var context: [String: Any] {
      var client: [String: Any] = [
        "clientName": name, "clientVersion": version, "userAgent": userAgent,
        "hl": "en", "timeZone": "UTC", "utcOffsetMinutes": 0,
      ]
      if self == .vision {
        client.merge([
          "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
          "osName": "visionOS", "osVersion": "26.5.23O471",
        ]) { _, new in new }
      } else if self == .vr {
        client.merge(["androidSdkVersion": 32, "osName": "Android", "osVersion": "12L",
          "deviceMake": "Oculus", "deviceModel": "Quest 3"]) { _, new in new }
      } else {
        client.merge(["androidSdkVersion": 30, "osName": "Android", "osVersion": "11"]) {
          _, new in new
        }
      }
      return ["client": client]
    }
  }

  private let session: URLSession
  private let decoder = JSONDecoder()
  private static let playerAssignment = try! NSRegularExpression(
    pattern: #"(?:ytInitialPlayerResponse\s*=|window\s*\[\s*["']ytInitialPlayerResponse["']\s*\]\s*=)\s*(\{)"#)
  private static let signatureTimestamp = try! NSRegularExpression(
    pattern: #"signatureTimestamp\s*[:=]\s*(\d{5,6})"#)
  private var bootstrap: Bootstrap?
  private var scriptTimestamp: (url: URL, value: Int)?

  init(session: URLSession) {
    self.session = session
    // Decline optional cookies so EU viewers receive public player data, not a consent page.
    if let cookie = HTTPCookie(properties: [
      .domain: ".youtube.com", .path: "/", .name: "SOCS", .value: "CAI", .secure: "TRUE",
    ]) {
      session.configuration.httpCookieStorage?.setCookie(cookie)
    }
  }

  func resolve(_ source: StreamSource) async throws -> PlaybackMedia {
    guard let pageURL = source.pageURL else { throw SourceError.invalid }
    // A cached session can expire early. Retry once with a fresh page.
    if !source.isYouTubeChannel, let cached = bootstrap, Date().timeIntervalSince(cached.created) < 1800 {
      do {
        return try await resolve(videoID: source.key, bootstrap: cached, page: nil)
      } catch {
        try Task.checkCancellation()
      }
    }
    let page = try await loadPage(pageURL)
    var videoID = source.key
    if source.isYouTubeChannel {
      guard let identifier = page.player?.videoDetails?.videoId else {
        if let status = page.player?.playabilityStatus { throw failure(status) }
        throw PlaybackFailure.offline
      }
      videoID = identifier
    }
    bootstrap = page.bootstrap
    return try await resolve(videoID: videoID, bootstrap: page.bootstrap, page: page.player)
  }

  private func resolve(videoID: String, bootstrap: Bootstrap, page: PlayerResponse?)
    async throws -> PlaybackMedia
  {
    // Prefer the page's directly supplied live HLS.
    if let page, page.videoDetails?.videoId == videoID,
      let media = try? await playable(page, videoID: videoID, bootstrap: bootstrap, pageHeights: page.heights)
    {
      try Task.checkCancellation()
      return media
    }
    // A slow client must not hold up another client's usable HLS response.
    return try await withThrowingTaskGroup(of: PlaybackMedia.self) { group in
      for client in [Client.vision, .android] {
        group.addTask {
          let response = try await self.player(videoID, client: client, bootstrap: bootstrap)
          guard response.videoDetails?.videoId == videoID else {
            throw response.playabilityStatus.map(self.failure) ?? PlaybackFailure.unavailable
          }
          return try await self.playable(response, videoID: videoID, bootstrap: bootstrap,
            pageHeights: page?.videoDetails?.videoId == videoID ? page?.heights ?? [] : [])
        }
      }
      var lastError: Error = PlaybackFailure.unavailable
      while !group.isEmpty {
        do {
          if let media = try await group.next() { group.cancelAll(); return media }
        } catch {
          try Task.checkCancellation()
          lastError = error
        }
      }
      throw lastError
    }
  }

  private func loadPage(_ url: URL) async throws -> (player: PlayerResponse?, bootstrap: Bootstrap) {
    let html = String(decoding: try await fetch(URLRequest(url: url)), as: UTF8.self)
    let player = pagePlayer(in: html)
    let context = PlaybackResolver.jsonObject(in: html, following: "\"INNERTUBE_CONTEXT\":")
    let client = context?["client"] as? [String: Any]
    let visitor = client?["visitorData"] as? String
    let script = PlaybackResolver.jsonString(in: html, named: "PLAYER_JS_URL")
      ?? PlaybackResolver.jsonString(in: html, named: "jsUrl")
    var timestamp: Int?
    let suppliedMedia = player?.streamingData?.hlsManifestUrl != nil
    if !suppliedMedia, player?.videoDetails != nil,
      let script, let url = URL(string: script, relativeTo: url)?.absoluteURL,
      url.scheme == "https", url.host == "www.youtube.com",
      url.path.hasPrefix("/s/player/"), url.pathExtension == "js"
    {
      if let cached = scriptTimestamp, cached.url == url {
        timestamp = cached.value
      } else {
        do {
          let text = String(decoding: try await fetch(URLRequest(url: url)), as: UTF8.self)
          timestamp = Self.timestamp(in: text)
          if let timestamp { scriptTimestamp = (url, timestamp) }
        } catch {
          try Task.checkCancellation()
          // Some public HLS responses do not need a script timestamp.
        }
      }
    }
    return (player, Bootstrap(visitor: visitor, timestamp: timestamp))
  }

  private func pagePlayer(in html: String) -> PlayerResponse? {
    // The name also appears in script strings before the actual JSON assignment.
    for match in Self.playerAssignment.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
      guard let range = Range(match.range(at: 1), in: html),
        let data = PlaybackResolver.jsonData(in: html, from: range.lowerBound),
        let player = try? decoder.decode(PlayerResponse.self, from: data),
        player.playabilityStatus != nil
      else { continue }
      return player
    }
    return nil
  }

  private func player(_ videoID: String, client: Client, bootstrap: Bootstrap)
    async throws -> PlayerResponse
  {
    var playback: [String: Any] = ["html5Preference": "HTML5_PREF_WANTS"]
    if let timestamp = bootstrap.timestamp { playback["signatureTimestamp"] = timestamp }
    let body: [String: Any] = [
      "context": client.context, "videoId": videoID,
      "playbackContext": ["contentPlaybackContext": playback],
      "contentCheckOk": true, "racyCheckOk": true,
    ]
    var request = URLRequest(
      url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(client.identifier, forHTTPHeaderField: "X-YouTube-Client-Name")
    request.setValue(client.version, forHTTPHeaderField: "X-YouTube-Client-Version")
    request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
    request.setValue(bootstrap.visitor, forHTTPHeaderField: "X-Goog-Visitor-Id")
    let data = try await fetch(request)
    return try decoder.decode(PlayerResponse.self, from: data)
  }

  private func playable(_ response: PlayerResponse, videoID: String, bootstrap: Bootstrap,
    pageHeights: Set<Int>) async throws -> PlaybackMedia {
    guard let status = response.playabilityStatus, status.status == "OK" else {
      throw response.playabilityStatus.map(failure) ?? PlaybackFailure.unavailable
    }
    let dash = response.streamingData?.dashManifestUrl.flatMap(Self.mediaURL)
    guard let url = response.streamingData?.hlsManifestUrl.flatMap(Self.mediaURL) else {
      guard let dash else { throw PlaybackFailure.unavailable }
      var media = PlaybackMedia(dash, variants: try await session.dashVariants(at: dash))
      media.advertisedHeights = response.heights.union(pageHeights)
      return media
    }
    let text = String(decoding: try await fetch(URLRequest(url: url)), as: UTF8.self)
    guard text.hasPrefix("#EXTM3U") else { throw PlaybackFailure.unavailable }
    let variants = HLSPlaylist.variants(text, base: url)
    var media = PlaybackMedia(url, variants: variants)
    let advertised = response.heights.union(pageHeights)
    media.advertisedHeights = advertised
    // Keep startup on the first working master. A different client can expose
    // extra renditions, but adaptive format metadata alone isn't a stream.
    media.additionalQualities = { [self] in
      let other = try await player(videoID, client: .vr, bootstrap: bootstrap)
      guard other.videoDetails?.videoId == videoID, other.playabilityStatus?.status == "OK" else {
        return ([], [])
      }
      var tracks = Self.liveTracks(other)
      var heights = advertised.union(other.heights)
      // Some broadcasts return only AVC to VR, even when the watch page lists
      // VP9. A cached session may have no page metadata at all.
      let highest = (variants + tracks).map(\.height).max() ?? 0
      if tracks.isEmpty || heights.contains(where: { $0 > highest }) {
        try Task.checkCancellation()
        if let direct = try? await player(videoID, client: .androidDirect, bootstrap: bootstrap),
          direct.videoDetails?.videoId == videoID, direct.playabilityStatus?.status == "OK" {
          tracks = HLSVariant.merging(tracks, with: Self.liveTracks(direct, manualOnly: true))
          heights.formUnion(direct.heights)
        }
        try Task.checkCancellation()
      }
      if !heights.isSubset(of: (variants + tracks).map(\.height)),
        let manifest = dash ?? other.streamingData?.dashManifestUrl.flatMap(Self.mediaURL),
        let extra = try? await session.dashVariants(at: manifest) {
        return (HLSVariant.merging(extra, with: tracks), heights)
      }
      return (tracks, heights)
    }
    return media
  }

  private static func liveTracks(_ response: PlayerResponse, manualOnly: Bool = false) -> [HLSVariant] {
    guard let formats = response.streamingData?.adaptiveFormats,
      let audio = formats.first(where: { $0.mimeType == "audio/mp4; codecs=\"mp4a.40.2\"" && $0.url != nil }),
      let audioURL = audio.url.flatMap(mediaURL), let duration = audio.targetDurationSec, (1...15).contains(duration),
      let rate = audio.bitrate, rate > 0 else { return [] }
    return formats.compactMap { format in
      guard format.mimeType == "video/webm; codecs=\"vp9\"", format.targetDurationSec == duration,
        let url = format.url.flatMap(mediaURL), let width = format.width, let height = format.height,
        (1...16384).contains(width), (1...16384).contains(height),
        let fps = format.fps, (1...240).contains(fps), let bandwidth = format.bitrate,
        (1...1_000_000_000).contains(bandwidth) else { return nil }
      return HLSVariant(url: url, width: width, height: height, bandwidth: Double(bandwidth),
        frameRate: Double(fps), externalMedia: false, codecs: "vp9",
        liveAudio: .init(url: audioURL, duration: duration, bandwidth: rate), manualOnly: manualOnly)
    }
  }

  // Both CDN tracks use the same sequence numbers. Give FFmpeg a rolling
  // window ending at the observed head, starting two segments behind it.
  static func liveManifest(_ variant: HLSVariant, head: Int, now: Date) throws -> String {
    guard let audio = variant.liveAudio, head >= 2 else { throw PlaybackFailure.unavailable }
    let window = min(12, head)
    let depth = window * audio.duration
    let start = ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(depth)))
    func template(_ url: URL) throws -> String {
      guard let query = url.query, !query.isEmpty, url.fragment == nil, !query.contains("$"),
        mediaURL(url.absoluteString) != nil else { throw PlaybackFailure.unavailable }
      let escaped = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
      return """
        <SegmentTemplate timescale="1" duration="\(audio.duration)" startNumber="\(head - window)" media="\(escaped)&amp;sq=$Number$"/>
        """
    }
    return """
      <?xml version="1.0"?>
      <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" profiles="urn:mpeg:dash:profile:isoff-live:2011" type="dynamic"
        availabilityStartTime="\(start)" suggestedPresentationDelay="PT\(2 * audio.duration)S" minBufferTime="PT1S" timeShiftBufferDepth="PT\(depth)S">
      <Period start="PT0S">
      <AdaptationSet mimeType="video/webm">
      <Representation id="1" bandwidth="\(Int(variant.bandwidth))" codecs="vp9" width="\(variant.width)" height="\(variant.height)">
      \(try template(variant.url))
      </Representation></AdaptationSet>
      <AdaptationSet mimeType="audio/mp4">
      <Representation id="2" bandwidth="\(audio.bandwidth)" codecs="mp4a.40.2">
      \(try template(audio.url))
      </Representation></AdaptationSet>
      </Period></MPD>
      """
  }

  private func fetch(_ request: URLRequest) async throws -> Data {
    try Task.checkCancellation()
    var request = request
    request.timeoutInterval = 10
    if request.value(forHTTPHeaderField: "User-Agent") == nil {
      request.setValue(Client.vision.userAgent, forHTTPHeaderField: "User-Agent")
    }
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
    return try await session.playbackData(for: request)
  }

  nonisolated private func failure(_ status: PlayerResponse.Status) -> Error {
    if status.status == "LIVE_STREAM_OFFLINE" { return PlaybackFailure.offline }
    if status.status == "LOGIN_REQUIRED" || status.status == "AGE_CHECK_REQUIRED" {
      return PlaybackFailure.restricted
    }
    return PlaybackFailure.unavailable
  }

  private static func mediaURL(_ address: String) -> URL? {
    guard let url = URL(string: address), url.scheme == "https", let host = url.host,
      host.hasSuffix(".googlevideo.com"), url.user == nil, url.password == nil
    else { return nil }
    return url
  }

  private static func timestamp(in script: String) -> Int? {
    guard let match = signatureTimestamp.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
      let range = Range(match.range(at: 1), in: script)
    else { return nil }
    return Int(script[range])
  }

}
