import Foundation

// Resolve on the viewing device: signed Google Video URLs can be tied to its connection.
// The long-lived tv_samsung URLs carry locked n-parameters; the bundled solver
// deciphers them by running YouTube's own web player script.
actor YouTubeResolver {
  private struct Bootstrap: Sendable {
    let visitor: String?
    var timestamp: Int?
    // The watch page's web player script. tv_samsung requests and the n-solver
    // both need it, but downloading it must never slow startup.
    let scriptURL: URL?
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
    case vision, android, vr, tvSamsung

    var name: String {
      switch self {
      case .vision: "VISIONOS"
      case .android: "ANDROID"
      case .vr: "ANDROID_VR"
      case .tvSamsung: "TVHTML5"
      }
    }
    var version: String {
      switch self {
      case .vision: "1.02"
      case .android: "21.26.364"
      case .vr: "1.65.10"
      case .tvSamsung: "5.20260707"
      }
    }
    var identifier: String {
      switch self {
      case .vision: "101"
      case .android: "3"
      case .vr: "28"
      case .tvSamsung: "7"
      }
    }
    var userAgent: String {
      if self == .vr {
        return "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
      }
      if self == .tvSamsung {
        return "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1"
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
      } else if self == .tvSamsung {
        client.merge(["deviceMake": "Samsung", "deviceModel": "UKS9800", "osName": "Tizen", "osVersion": "2.4.0"]) {
          _, new in new
        }
      } else {
        client.merge(["androidSdkVersion": 30, "osName": "Android", "osVersion": "11"]) {
          _, new in new
        }
      }
      return ["client": client]
    }
  }

  private let session: URLSession
  private let solver = YouTubeNSolver()
  private let decoder = JSONDecoder()
  private static let playerAssignment = try! NSRegularExpression(
    pattern: #"(?:ytInitialPlayerResponse\s*=|window\s*\[\s*["']ytInitialPlayerResponse["']\s*\]\s*=)\s*(\{)"#)
  private static let signatureTimestamp = try! NSRegularExpression(
    pattern: #"signatureTimestamp\s*[:=]\s*(\d{7,9})"#)
  private static let lockedNParam = try! NSRegularExpression(pattern: #"([?&])n=[^&]*"#)
  private var bootstrap: Bootstrap?
  // One cached copy of the player script per resolver; it is megabytes, so
  // only playback that actually needs it ever downloads it.
  private var script: (url: URL, content: String, timestamp: Int?)?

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
        return try await resolve(videoID: source.key, bootstrap: cached, pageHeights: [])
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
    var context = page.bootstrap
    let matching = page.player?.videoDetails?.videoId == videoID ? page.player : nil
    // Both HLS and DASH from the watch page can start without the player script.
    if let matching,
      let media = try? await playable(matching, videoID: videoID, bootstrap: context, pageHeights: [])
    {
      try Task.checkCancellation()
      bootstrap = context
      return media
    }
    try Task.checkCancellation()
    if page.player?.videoDetails != nil, page.player?.streamingData?.hlsManifestUrl == nil,
      let url = context.scriptURL {
      // Some public HLS responses still work if the timestamp is unavailable.
      context.timestamp = try? await playerScript(url).timestamp
      try Task.checkCancellation()
    }
    bootstrap = context
    return try await resolve(videoID: videoID, bootstrap: context, pageHeights: matching?.heights ?? [])
  }

  private func resolve(videoID: String, bootstrap: Bootstrap, pageHeights: Set<Int>)
    async throws -> PlaybackMedia
  {
    // A slow client must not hold up another client's usable HLS response.
    return try await withThrowingTaskGroup(of: PlaybackMedia.self) { group in
      for client in [Client.vision, .android] {
        group.addTask {
          let response = try await self.player(videoID, client: client, bootstrap: bootstrap)
          guard response.videoDetails?.videoId == videoID else {
            throw response.playabilityStatus.map(self.failure) ?? PlaybackFailure.unavailable
          }
          return try await self.playable(response, videoID: videoID, bootstrap: bootstrap,
            pageHeights: pageHeights)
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
    let scriptURL: URL? = script.flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }).flatMap { candidate in
      guard candidate.scheme == "https", candidate.host == "www.youtube.com",
        candidate.path.hasPrefix("/s/player/"), candidate.pathExtension == "js"
      else { return nil }
      return candidate
    }
    return (player, Bootstrap(visitor: visitor, timestamp: nil, scriptURL: scriptURL))
  }

  private func pagePlayer(in html: String) -> PlayerResponse? {
    // The name also appears in script strings before the actual JSON assignment.
    var remaining = NSRange(html.startIndex..., in: html)
    while let match = Self.playerAssignment.firstMatch(in: html, range: remaining) {
      let next = match.range.location + match.range.length
      remaining = NSRange(location: next, length: remaining.location + remaining.length - next)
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
    let advertised = response.heights.union(pageHeights)
    let url: URL
    let text: String
    do {
      guard let hls = response.streamingData?.hlsManifestUrl.flatMap(Self.mediaURL) else {
        throw PlaybackFailure.unavailable
      }
      url = hls
      text = String(decoding: try await fetch(URLRequest(url: hls)), as: UTF8.self)
      guard text.hasPrefix("#EXTM3U") else { throw PlaybackFailure.unavailable }
    } catch {
      try Task.checkCancellation()
      guard let dash else { throw error }
      var media = PlaybackMedia(dash, variants: try await session.dashVariants(at: dash))
      media.advertisedHeights = advertised
      return media
    }
    let variants = HLSPlaylist.variants(text, base: url)
    var media = PlaybackMedia(url, variants: variants)
    media.advertisedHeights = advertised
    // Keep startup on the first working master. A different client can expose
    // extra renditions, but adaptive format metadata alone isn't a stream.
    media.additionalQualities = { [self] in
      // Prefer the provider's synchronized MPD over constructing a live window.
      // Some broadcasts supply it without listing any adaptive format heights.
      func completeManifest(_ tracks: [HLSVariant], covering heights: Set<Int>) -> Bool {
        tracks.contains { $0.height >= 2160 } &&
          heights.isSubset(of: (variants + tracks).map(\.height))
      }
      var manifestTracks: [HLSVariant] = []
      if let dash {
        manifestTracks = (try? await session.dashVariants(at: dash)) ?? []
        try Task.checkCancellation()
        if completeManifest(manifestTracks, covering: advertised) {
          return (manifestTracks, advertised)
        }
      }
      let other: PlayerResponse
      do {
        other = try await player(videoID, client: .vr, bootstrap: bootstrap)
      } catch {
        try Task.checkCancellation()
        guard !manifestTracks.isEmpty else { throw error }
        return (manifestTracks, advertised)
      }
      guard other.videoDetails?.videoId == videoID, other.playabilityStatus?.status == "OK" else {
        return (manifestTracks, advertised)
      }
      var heights = advertised.union(other.heights)
      if let alternate = other.streamingData?.dashManifestUrl.flatMap(Self.mediaURL), alternate != dash,
        let extra = try? await session.dashVariants(at: alternate) {
        manifestTracks = HLSVariant.merging(manifestTracks, with: extra)
      }
      try Task.checkCancellation()
      let live = Self.liveTracks(other)
      // The alternate MPD can be complete even when VR has no direct VP9 URLs.
      if live.isEmpty, completeManifest(manifestTracks, covering: heights) {
        return (manifestTracks, heights)
      }
      var tracks = HLSVariant.merging(manifestTracks, with: live)
      // Some broadcasts return only AVC to VR, even when the watch page lists
      // VP9. A cached session may have no page metadata at all.
      let highest = (variants + tracks).map(\.height).max() ?? 0
      if live.isEmpty || heights.contains(where: { $0 > highest }) {
        try Task.checkCancellation()
        // tv_samsung serves the longest-lived URLs of any client; every one
        // carries a locked n that the solver rewrites before it is offered.
        if let samsung = try? await self.samsungTracks(videoID, bootstrap: bootstrap),
          !samsung.tracks.isEmpty
        {
          tracks = HLSVariant.merging(tracks, with: samsung.tracks)
          heights.formUnion(samsung.heights)
        }
        try Task.checkCancellation()
      }
      return (tracks, heights)
    }
    return media
  }

  // With a decipher map, every locked n must be rewritten before the track is
  // offered; a locked n that stayed locked is a dead 403 URL.
  private static func liveTracks(_ response: PlayerResponse, deciphered: [String: String]? = nil) -> [HLSVariant] {
    guard let formats = response.streamingData?.adaptiveFormats,
      let audio = formats.first(where: { $0.mimeType == "audio/mp4; codecs=\"mp4a.40.2\"" && $0.url != nil }),
      let audioURL = audio.url.flatMap({ openURL($0, deciphered) }), let duration = audio.targetDurationSec,
      (1...15).contains(duration), let rate = audio.bitrate, rate > 0
    else { return [] }
    return formats.compactMap { format in
      guard format.mimeType == "video/webm; codecs=\"vp9\"", format.targetDurationSec == duration,
        let url = format.url.flatMap({ openURL($0, deciphered) }), let width = format.width,
        let height = format.height, (1...16384).contains(width), (1...16384).contains(height),
        let fps = format.fps, (1...240).contains(fps), let bandwidth = format.bitrate,
        (1...1_000_000_000).contains(bandwidth)
      else { return nil }
      return HLSVariant(url: url, width: width, height: height, bandwidth: Double(bandwidth),
        frameRate: Double(fps), externalMedia: false, codecs: "vp9",
        liveAudio: .init(url: audioURL, duration: duration, bandwidth: rate))
    }
  }

  // tv_samsung answers with the longest-lived URLs of any client, but its
  // n-parameters stay locked until the web player script deciphers them, and
  // the request itself comes back UNPLAYABLE without that script's timestamp.
  private func samsungTracks(_ videoID: String, bootstrap: Bootstrap)
    async throws -> (tracks: [HLSVariant], heights: Set<Int>)
  {
    guard let scriptURL = bootstrap.scriptURL else { return ([], []) }
    let script = try await playerScript(scriptURL)
    guard let timestamp = script.timestamp ?? bootstrap.timestamp else { return ([], []) }
    let tv = try await player(videoID, client: .tvSamsung,
      bootstrap: Bootstrap(visitor: bootstrap.visitor, timestamp: timestamp, scriptURL: scriptURL))
    guard tv.videoDetails?.videoId == videoID, tv.playabilityStatus?.status == "OK" else {
      return ([], [])
    }
    // One solver call rewrites every locked n: the shared audio track plus
    // each VP9 rendition.
    var challenges: [String] = []
    for address in (tv.streamingData?.adaptiveFormats ?? []).compactMap(\.url) {
      if let locked = Self.lockedN(address), !challenges.contains(locked) { challenges.append(locked) }
    }
    let deciphered = try await solver.decipher(challenges, player: script.content, scriptURL: scriptURL)
    return (Self.liveTracks(tv, deciphered: challenges.isEmpty ? nil : deciphered), tv.heights)
  }

  private func playerScript(_ url: URL) async throws -> (url: URL, content: String, timestamp: Int?) {
    if let cached = script, cached.url == url { return cached }
    let text = String(decoding: try await fetch(URLRequest(url: url)), as: UTF8.self)
    let loaded = (url: url, content: text, timestamp: Self.timestamp(in: text))
    // A transient HTML/error response must not poison future attempts.
    if loaded.timestamp != nil { script = loaded }
    return loaded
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

  // A locked n stays dead until the solver rewrites it; open URLs pass
  // through untouched. Only the n value changes: every other byte of a
  // working googlevideo URL must stay identical or the CDN rejects it.
  private static func openURL(_ address: String, _ deciphered: [String: String]?) -> URL? {
    guard let deciphered, let locked = lockedN(address) else { return mediaURL(address) }
    guard let value = deciphered[locked], let swapped = swappedN(address, value) else { return nil }
    return mediaURL(swapped)
  }

  private static func lockedN(_ address: String) -> String? {
    guard let url = URL(string: address),
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    return items.first(where: { $0.name == "n" })?.value
  }

  private static func swappedN(_ address: String, _ value: String) -> String? {
    guard let match = lockedNParam.firstMatch(in: address, range: NSRange(address.startIndex..., in: address)),
      let full = Range(match.range, in: address), let delimiter = Range(match.range(at: 1), in: address)
    else { return nil }
    var swapped = address
    swapped.replaceSubrange(full, with: String(address[delimiter]) + "n=" + value)
    return swapped
  }

}
