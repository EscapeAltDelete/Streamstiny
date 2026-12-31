import Foundation
import JavaScriptCore

// Account UI and Keychain are outside these network tests; use guest credentials.
struct TwitchCredentials: Sendable {
  let token: String? = nil
  let deviceID = "playback-tests"
  let integrity: String? = nil
  let clientID = TwitchResolver.clientID
}
@MainActor final class TwitchAccount {
  static let shared = TwitchAccount()
  func credentials() -> TwitchCredentials { TwitchCredentials() }
  func signOut(expiredToken: String) async {}
  func refreshIntegrity() async -> TwitchCredentials? { nil }
}

private final class PlaybackProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  private static var replies: [String: (Int, String)] = [:]
  private static var requests = 0
  private static var bodies: [Data] = []
  static func prepare(_ replies: [String: (Int, String)]) {
    lock.lock()
    defer { lock.unlock() }
    self.replies = replies
    requests = 0
    bodies = []
  }
  static var variables: [[String: String]] {
    lock.lock()
    defer { lock.unlock() }
    return bodies.compactMap {
      (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["variables"] as? [String: String]
    }
  }
  static var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let url = request.url!
    let key = url.host! + URLComponents(url: url, resolvingAgainstBaseURL: false)!.path
    var body = request.httpBody
    if body == nil, let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
      while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer.prefix(count))
      }
      body = data
    }
    Self.lock.lock()
    Self.requests += 1
    if let body { Self.bodies.append(body) }
    let client = request.value(forHTTPHeaderField: "X-YouTube-Client-Name") ?? ""
    let reply = Self.replies[key + ":" + client] ?? Self.replies[key]
    Self.lock.unlock()
    guard let (status, body) = reply else { fatalError("Unexpected fixture request: \(key)") }
    if status == 0 { return } // Leave the request pending until cancelled.
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    self.client?.urlProtocol(self, didLoad: Data(body.utf8))
    self.client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

enum PlaybackResolverTests {
  private static func checkPlayerBridge() throws {
    // The CLI test bundle has no player resources. Exercise the real bridge
    // with an echo function, including script text that must stay data.
    let context = JSContext()!
    context.evaluateScript("""
      var jsc = { default(input) {
        if (!input.requests) throw new Error("missing requests");
        return { responses: [{ data: { sample: input.requests[0].challenges[0] } }],
                 preprocessed_player: input.player };
      }};
      """)
    let solve = try YouTubeNSolver.makeEntryPoint(in: context)
    let script = "line one\n\"quoted\" \\ 🎬"
    let input: [String: Any] = ["player": script, "requests": [["type": "n", "challenges": ["value"]]]]
    let result = solve.call(withArguments: [input])?.toDictionary()
    let responses = result?["responses"] as? [[String: Any]]
    let data = responses?.first?["data"] as? [String: Any]
    precondition(result?["preprocessed_player"] as? String == script && data?["sample"] as? String == "value")
    let failure = solve.call(withArguments: [[String: Any]()])?.toDictionary()
    precondition(failure?["message"] as? String == "missing requests")
  }

  static func run() async throws {
    try checkPlayerBridge()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlaybackProtocol.self]
    let resolver = PlaybackResolver(configuration: config)
    let url = URL(string: "https://video.example/master.m3u8")!
    let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,CODECS=\"avc1.64001F,mp4a.40.2\"\nmedia.m3u8\n"
    PlaybackProtocol.prepare(["video.example/master.m3u8": (200, master)])
    let choices = try await resolver.variants(at: url)
    precondition(choices.count == 1 && choices[0].url.path == "/media.m3u8")
    precondition(PlaybackProtocol.count == 1, "Quality discovery only downloads the master")
    let live = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:100\n#EXTINF:2,live\n100.ts\n"
    for ended in [false, true] {
      PlaybackProtocol.prepare(["video.example/master.m3u8": (200, master),
        "video.example/media.m3u8": (200, live + (ended ? "#EXT-X-ENDLIST\n" : ""))])
      let verified = try await resolver.ended(at: url)
      precondition(verified == ended && PlaybackProtocol.count == 2)
    }
    for status in [403, 404, 429, 500, 503] {
      PlaybackProtocol.prepare(["video.example/master.m3u8": (status, "")])
      do { _ = try await resolver.ended(at: url); preconditionFailure("HTTP failures must not become authoritative stream termination") }
      catch PlaybackFailure.http(let code) { precondition(code == status) }
    }
    for invalid in ["", "<html>Temporary error</html>", "#EXTM3U\n#EXT-X-ENDLIST\n"] {
      PlaybackProtocol.prepare(["video.example/master.m3u8": (200, invalid)])
      do { _ = try await resolver.ended(at: url); preconditionFailure("Only a validated media playlist can confirm an end") }
      catch PlaybackFailure.unavailable {}
    }
    PlaybackProtocol.prepare([:])
    let none = try await resolver.variants(at: URL(string: "https://video.example/no-playlist")!)
    precondition(none.isEmpty && PlaybackProtocol.count == 0)
    PlaybackProtocol.prepare(["video.example/master.m3u8": (500, "")])
    do {
      _ = try await resolver.variants(at: url)
      preconditionFailure("Failed playlist fetches must remain retryable errors")
    } catch PlaybackFailure.unavailable {}

    let linkers = StreamSource(provider: .linkers, key: "ozma")
    let bootstrap = "linkers.ooo/streaming/api/v1/bootstrap"
    let linkersURL = "https://media.linkers.ooo/live/channel/generation/master.m3u8"
    for state in ["live", "reconnecting", "starting"] {
      let body = #"{"channel":{"state":"\#(state)","playback":{"url":"\#(linkersURL)","protocol":"hls","generationId":"generation"}}}"#
      PlaybackProtocol.prepare([bootstrap: (200, body), "media.linkers.ooo/live/channel/generation/master.m3u8": (200, master)])
      let media = try await resolver.resolve(linkers)
      precondition(media.url.absoluteString == linkersURL && PlaybackProtocol.count == 1)
      let variants = try await resolver.variants(at: media.url)
      precondition(variants.count == 1 && variants[0].url.host == "media.linkers.ooo" && PlaybackProtocol.count == 2)
    }
    let nuddel = StreamSource(provider: .linkers, key: "nuddel")
    let regionalURL = "https://live-r2.linkers.ooo/live/channel/generation/master.m3u8"
    let regionalBody = #"{"channel":{"name":"Nuddel","slug":"nuddel","state":"live","playback":{"url":"\#(regionalURL)","protocol":"hls","latencyMode":"standard"}}}"#
    PlaybackProtocol.prepare([bootstrap: (200, regionalBody), "live-r2.linkers.ooo/live/channel/generation/master.m3u8": (200, master)])
    let regionalMedia = try await resolver.resolve(nuddel)
    precondition(regionalMedia.url.absoluteString == regionalURL && PlaybackProtocol.count == 1)
    let regionalVariants = try await resolver.variants(at: regionalMedia.url)
    precondition(regionalVariants.count == 1 && regionalVariants[0].url.host == "live-r2.linkers.ooo" && PlaybackProtocol.count == 2)
    for body in [#"{"channel":null}"#, #"{"channel":{"state":"offline","playback":null}}"#] {
      PlaybackProtocol.prepare([bootstrap: (200, body)])
      do { _ = try await resolver.resolve(linkers); preconditionFailure("Offline Linkers channel") }
      catch PlaybackFailure.offline {}
      precondition(PlaybackProtocol.count == 1)
    }
    for body in [#"{"channel":{"state":"starting","playback":null}}"#,
      #"{"channel":{"state":"reconnecting","playback":null}}"#,
      #"{"channel":{"state":"live","playback":{"url":"https://media.linkers.ooo.evil.example/master.m3u8"}}}"#,
      #"{"channel":{"state":"live","playback":{"url":"https://live-r2.linkers.ooo.evil.example/master.m3u8"}}}"#,
      #"{"channel":{"state":"live","playback":{"url":"https://evil-linkers.ooo/master.m3u8"}}}"#,
      #"{"channel":{"state":"live","playback":{"url":"http://media.linkers.ooo/master.m3u8"}}}"#,
      #"{"channel":{"state":"live","playback":{"url":"https://user:password@media.linkers.ooo/master.m3u8"}}}"#,
      #"{"channel":{"state":"live","playback":{"url":"https://media.linkers.ooo/not-a-playlist"}}}"#,
      #"{"error":"unavailable"}"#] {
      PlaybackProtocol.prepare([bootstrap: (200, body)])
      do { _ = try await resolver.resolve(linkers); preconditionFailure("Unplayable Linkers response") }
      catch PlaybackFailure.unavailable {}
      precondition(PlaybackProtocol.count == 1)
    }
    PlaybackProtocol.prepare([bootstrap: (503, "")])
    do { _ = try await resolver.resolve(linkers); preconditionFailure("Linkers HTTP failure must propagate") }
    catch PlaybackFailure.http(let status) { precondition(status == 503) }
    print("Passed Linkers HLS resolution, quality discovery, offline, recovery, and media URL validation regressions")

    let metadata: [(StreamSource.Provider, String, String, String, Int)] = [
      (.kick, "channel", "kick.com/api/v2/channels/channel", #"{"livestream":{},"playback_url":"https://video.example/master.m3u8"}"#, 1),
      (.angelthump, "channel", "api.angelthump.com/v3/streams", #"[{"type":"live","user":{}}]"#, 2),
      (.rumble, "id", "rumble.com/embedJS/u3/", #"{"u":{"hls":"https://video.example/master.m3u8"}}"#, 1),
      (.vimeo, "123", "player.vimeo.com/video/123/config", #"{"request":{"files":{"hls":{"default_cdn":"test","cdns":{"test":{"url":"https://video.example/master.m3u8"}}}}}}"#, 1),
      (.facebook, "id", "www.facebook.com/id", #"{"playable_url":"https://video.example/master.m3u8"}"#, 1),
    ]
    for (provider, key, path, json, requests) in metadata {
      PlaybackProtocol.prepare([path: (200, json), "vigor.angelthump.com/channel/token": (200, #"{"token":"fixture"}"#)])
      let media = try await resolver.resolve(StreamSource(provider: provider, key: key))
      precondition(media.url.scheme == "https" && media.url.pathExtension == "m3u8")
      precondition(PlaybackProtocol.count == requests, "Unexpected metadata requests: \(provider)")
    }
    PlaybackProtocol.prepare([:])
    _ = try await resolver.resolve(StreamSource(provider: .direct, key: url.absoluteString))
    precondition(PlaybackProtocol.count == 0)
    for (provider, key, path, json) in [
      (StreamSource.Provider.kick, "channel", "kick.com/api/v2/channels/channel", #"{"livestream":null}"#),
      (.angelthump, "channel", "api.angelthump.com/v3/streams", "[]"),
    ] {
      PlaybackProtocol.prepare([path: (200, json)])
      do {
        _ = try await resolver.resolve(StreamSource(provider: provider, key: key))
        preconditionFailure("Offline channels must stop before requesting media")
      } catch PlaybackFailure.offline {}
      precondition(PlaybackProtocol.count == 1)
    }
    for body in [#"{"error":"temporarily unavailable"}"#, #"[{"error":"upstream unavailable"}]"#] {
      PlaybackProtocol.prepare(["api.angelthump.com/v3/streams": (200, body)])
      do {
        _ = try await resolver.resolve(StreamSource(provider: .angelthump, key: "channel"))
        preconditionFailure("Malformed provider state must remain recoverable")
      } catch PlaybackFailure.unavailable {}
    }
    PlaybackProtocol.prepare(["api.angelthump.com/v3/streams": (200, #"[{"type":"live","user":{"password_protect":true}}]"#)])
    do {
      _ = try await resolver.resolve(StreamSource(provider: .angelthump, key: "channel"))
      preconditionFailure("Protected channels must not request a public token")
    } catch PlaybackFailure.restricted {}
    precondition(PlaybackProtocol.count == 1)

    let twitch = #"{"data":{"streamPlaybackAccessToken":{"value":"{}","signature":"fixture"}}}"#
    let previous = UserDefaults.standard.object(forKey: HLSLowLatency.preferenceKey)
    defer { UserDefaults.standard.set(previous, forKey: HLSLowLatency.preferenceKey) }
    for enabled in [false, true] {
      UserDefaults.standard.set(enabled, forKey: HLSLowLatency.preferenceKey)
      PlaybackProtocol.prepare(["gql.twitch.tv/gql": (200, twitch), "usher.ttvnw.net/api/v2/channel/hls/channel.m3u8": (200, master)])
      let media = try await resolver.resolve(StreamSource(provider: .twitch, key: "channel"))
      precondition(media.variants?.count == 1 && PlaybackProtocol.count == 2)
      precondition(PlaybackProtocol.variables.first?["playerType"] == "popout")
      precondition(PlaybackProtocol.variables.first?["platform"] == "web")
      let query = URLComponents(url: media.url, resolvingAgainstBaseURL: false)!.queryItems!
      precondition(query.first { $0.name == "fast_bread" }?.value == String(enabled))
    }
    for context in ["embed", "popout", "site", "mobile_web", "autoplay"] {
      PlaybackProtocol.prepare(["gql.twitch.tv/gql": (200, twitch), "usher.ttvnw.net/api/v2/channel/hls/channel.m3u8": (200, master)])
      let media = try await resolver.twitchAlternative(StreamSource(provider: .twitch, key: "channel"), playerType: context)
      precondition(media.variants?.count == 1 && PlaybackProtocol.count == 2)
      precondition(PlaybackProtocol.variables.first?["playerType"] == context)
      precondition(PlaybackProtocol.variables.first?["platform"] == (context == "autoplay" ? "android" : "web"))
    }
    PlaybackProtocol.prepare(["gql.twitch.tv/gql": (401, "")])
    do {
      _ = try await resolver.resolve(StreamSource(provider: .twitch, key: "channel"))
      preconditionFailure("Authorization failures must not become retry loops")
    } catch TwitchFailure.signIn {}
    precondition(PlaybackProtocol.count == 1)

    // Exercise the real gateway cache: a fallback must be usable immediately,
    // then upgraded when a matching clean rendition becomes available.
    do {
      let previousBlocking = UserDefaults.standard.object(forKey: "twitchAdBlocking")
      UserDefaults.standard.set(true, forKey: "twitchAdBlocking")
      defer { UserDefaults.standard.set(previousBlocking, forKey: "twitchAdBlocking") }
      let primaryURL = URL(string: "https://video.ttvnw.net/primary.m3u8")!
      let primary = HLSVariant(url: primaryURL, width: 1920, height: 1080,
        bandwidth: 6_000_000, frameRate: 60, externalMedia: false, codecs: "avc1.640028,mp4a.40.2")
      let backups = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,FRAME-RATE=60,CODECS="avc1.640028,mp4a.40.2"
        https://video.ttvnw.net/hd.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360,FRAME-RATE=30,CODECS="avc1.42001E,mp4a.40.2"
        https://video.ttvnw.net/sd.m3u8
        """
      func media(_ name: String, _ sequence: Int, ad: Bool = false) -> String {
        "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:\(sequence)\n#EXTINF:2,\(ad ? "advertisement" : "live")\nhttps://video.ttvnw.net/\(name).ts\n"
      }
      func fixtures(hd: String) -> [String: (Int, String)] {
        ["gql.twitch.tv/gql": (200, twitch),
         "usher.ttvnw.net/api/v2/channel/hls/channel.m3u8": (200, backups),
         "video.ttvnw.net/primary.m3u8": (200, media("ad", 100, ad: true)),
         "video.ttvnw.net/hd.m3u8": (200, hd),
         "video.ttvnw.net/sd.m3u8": (200, media("sd", 100))]
      }
      PlaybackProtocol.prepare(fixtures(hd: media("hd-ad", 100, ad: true)))
      let session = PlaylistSession(source: StreamSource(provider: .twitch, key: "channel"),
        variants: [primary], resolver: resolver, configuration: config)
      let local = await session.route(primaryURL, port: 12345)
      let fallback = await session.response(path: local.path)
      precondition(fallback.status == 200 && fallback.text.contains("/sd.ts") && !fallback.text.contains("/ad.ts"))
      let initialRequests = PlaybackProtocol.count
      let cached = await session.response(path: local.path)
      precondition(cached.text == fallback.text && PlaybackProtocol.count == initialRequests + 2,
        "A warm backup reuses its grant and only fetches primary and backup manifests")
      try await Task.sleep(for: .milliseconds(5100))
      PlaybackProtocol.prepare(fixtures(hd: media("hd", 200)))
      let continuing = await session.response(path: local.path)
      precondition(continuing.text.contains("/sd.ts"), "Playback continues while the upgrade is searched")
      var upgraded = false
      for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(25))
        let result = await session.response(path: local.path)
        if result.text.contains("/hd.ts") {
          precondition(result.text.contains("#EXT-X-DISCONTINUITY"))
          upgraded = true; break
        }
      }
      precondition(upgraded, "A clean cached 360p backup must not lock playback below 1080p60")
      await session.stop()
      print("Passed Twitch gateway warm-cache reuse and live fallback-to-1080p60 upgrade regressions")
    }

    do {
      let keys = [HLSLowLatency.preferenceKey, "twitchAdBlocking"]
      let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
      defer { for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) } }
      UserDefaults.standard.set(true, forKey: "twitchAdBlocking")
      let masterURL = URL(string: "https://test.playback.live-video.net/master.m3u8")!
      let kickMaster = "#EXTM3U\r\n#EXT-X-SESSION-DATA:DATA-ID=\"info\",URI=\"meta.json\"\r\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,FRAME-RATE=60\r\nhttps://test.playlist.live-video.net/hd.m3u8\r\n"
      let kickMedia = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:100
        #EXTINF:4.167,advertisement
        https://test.hls.live-video.net/100.ts
        #EXT-X-PREFETCH:https://test.hls.live-video.net/101.ts
        """ + "\n"
      for enabled in [false, true] {
        UserDefaults.standard.set(enabled, forKey: HLSLowLatency.preferenceKey)
        PlaybackProtocol.prepare([
          "test.playback.live-video.net/master.m3u8": (200, kickMaster),
          "test.playlist.live-video.net/hd.m3u8": (200, kickMedia),
        ])
        let session = PlaylistSession(source: StreamSource(provider: .kick, key: "channel"),
          variants: [], resolver: resolver, configuration: config)
        let route = await session.route(masterURL, port: 12345)
        let root = await session.response(path: route.path)
        precondition(root.text.contains("URI=\"https://test.playback.live-video.net/meta.json\"\n#EXT-X-STREAM-INF:"))
        precondition(!root.text.contains("\r") && root.text.hasSuffix("\n"))
        let child = URL(string: root.text.components(separatedBy: .newlines).first { $0.hasPrefix("http://127.0.0.1:") }!)!
        let media = await session.response(path: child.path)
        precondition(root.status == 200 && media.status == 200)
        precondition(media.text.contains("advertisement"), "Twitch ad blocking never filters Kick media")
        precondition(media.text.contains("https://test.hls.live-video.net/101.ts"))
        precondition(media.text.contains("#EXT-X-PREFETCH:") == !enabled)
        precondition(media.text.components(separatedBy: "#EXTINF:").count == (enabled ? 3 : 2))
        precondition(!media.text.contains("127.0.0.1"), "Media goes directly to the CDN without whole-segment proxy buffering")
        precondition(PlaybackProtocol.count == 2)
        let waiting = await session.waiting
        precondition(!waiting)
        for address in ["https://video.ttvnw.net/foreign.m3u8", "https://test.playlist.live-video.net.evil.example/foreign.m3u8",
          "http://test.playlist.live-video.net/foreign.m3u8", "https://user:password@test.playlist.live-video.net/foreign.m3u8"] {
          let invalid = await session.route(URL(string: address)!, port: 12345)
          let rejected = await session.response(path: invalid.path)
          precondition(rejected.status == 502 && PlaybackProtocol.count == 2, "Reject invalid provider URLs before making a request")
        }
        await session.stop()
        let late = await session.response(path: route.path)
        precondition(late.status == 502 && PlaybackProtocol.count == 2, "A stopped session must reject late manifest requests without touching URLSession")
        let clean = await session.waitForClean()
        precondition(!clean, "A stopped session must not report a clean stream")
        await session.stop()
      }
      let stalledURL = URL(string: "https://test.playback.live-video.net/shutdown.m3u8")!
      PlaybackProtocol.prepare(["test.playback.live-video.net/shutdown.m3u8": (0, "")])
      let session = PlaylistSession(source: StreamSource(provider: .kick, key: "channel"),
        variants: [], resolver: resolver, configuration: config)
      let route = await session.route(stalledURL, port: 12345)
      let pending = Task { await session.response(path: route.path) }
      let clock = ContinuousClock()
      let deadline = clock.now + .seconds(2)
      while PlaybackProtocol.count == 0, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      precondition(PlaybackProtocol.count == 1, "The fixture request must be in flight before shutdown")
      let stopped = clock.now
      await session.stop()
      let result = await pending.value
      precondition(result.status == 502 && stopped.duration(to: clock.now) < .seconds(2),
        "Shutdown must cancel an in-flight manifest request promptly")
      await withTaskGroup(of: Int.self) { group in
        for _ in 0..<16 {
          group.addTask { await session.response(path: route.path).status }
        }
        for await status in group { precondition(status == 502) }
      }
      precondition(PlaybackProtocol.count == 1, "Concurrent late requests must not create network tasks")
      print("Passed Kick gateway toggles, master routing, direct media, provider isolation, URL validation, and in-flight/late shutdown regressions")
    }

    let player = #"{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"video"},"streamingData":{"hlsManifestUrl":"https://manifest.googlevideo.com/master.m3u8"}}"#
    let dual = player.replacingOccurrences(of: #""hlsManifestUrl""#,
      with: #""dashManifestUrl":"https://manifest.googlevideo.com/live.mpd","hlsManifestUrl""#)
    let liveMPD = """
      <MPD><Period>
      <AdaptationSet mimeType="audio/mp4"><Representation bandwidth="128000"/></AdaptationSet>
      <AdaptationSet mimeType="video/webm" codecs="vp9" frameRate="60">
      <Representation width="3840" height="2160" bandwidth="18000000"/>
      </AdaptationSet></Period></MPD>
      """
    let manifestKey = "manifest.googlevideo.com/live.mpd"
    let scriptField = #","PLAYER_JS_URL":"/s/player/test/base.js""#
    do {
      let fresh = PlaybackResolver(configuration: config)
      let prefix = #"var ytInitialPlayerResponse = {}; 🎬 var ytInitialPlayerResponse = "#
      let dashOnly = player.replacingOccurrences(of: "hlsManifestUrl", with: "dashManifestUrl")
        .replacingOccurrences(of: "master.m3u8", with: "live.mpd")
        .replacingOccurrences(of: #""videoDetails":"#, with: #""title":"🎬 \"} {\\","videoDetails":"#)
      PlaybackProtocol.prepare(["www.youtube.com/watch": (200, prefix + dashOnly + scriptField),
        manifestKey: (200, liveMPD)])
      let direct = try await fresh.resolve(StreamSource(provider: .youtube, key: "video"))
      precondition(direct.variants?.first?.height == 2160 && PlaybackProtocol.count == 2,
        "Direct DASH playback needs only the watch page and MPD")
    }
    for status in [200, 503] {
      let fresh = PlaybackResolver(configuration: config)
      PlaybackProtocol.prepare(["www.youtube.com/watch": (200, "var ytInitialPlayerResponse = " + dual),
        "manifest.googlevideo.com/master.m3u8": (status, master), manifestKey: (200, liveMPD)])
      let initial = try await fresh.resolve(StreamSource(provider: .youtube, key: "video"))
      if status == 200 {
        precondition(PlaybackProtocol.count == 2 && initial.variants?.first?.height == 720)
      } else {
        precondition(initial.url.path == "/live.mpd" && initial.variants?.first?.height == 2160)
      }
      let discovered = try await initial.expanded(with: initial.variants ?? [])
      precondition(discovered.variants?.first?.trackManifest?.path == "/live.mpd")
      precondition(discovered.variants?.map(\.height) == (status == 200 ? [2160, 720] : [2160]))
      precondition(PlaybackProtocol.count == 3, "A complete 4K MPD needs no extra player requests")
    }
    PlaybackProtocol.prepare(["www.youtube.com/watch": (200, "var ytInitialPlayerResponse = " + player), "manifest.googlevideo.com/master.m3u8": (200, master)])
    let youtube = try await resolver.resolve(StreamSource(provider: .youtube, key: "video"))
    precondition(youtube.variants?.count == 1 && PlaybackProtocol.count == 2)
    let adaptive = #"""
      {"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"video"},"streamingData":{"adaptiveFormats":[
        {"mimeType":"video/webm; codecs=\"vp9\"","url":"https://cdn.googlevideo.com/video?live=1","width":3840,"height":2160,"fps":60,"bitrate":18000000,"targetDurationSec":5},
        {"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","url":"https://cdn.googlevideo.com/audio?live=1","bitrate":144000,"targetDurationSec":5},
        {"height":1440}
      ]}}
      """#
    let endpoint = "www.youtube.com/youtubei/v1/player:28"
    PlaybackProtocol.prepare([endpoint: (200, adaptive)])
    let expanded = try await youtube.expanded(with: youtube.variants ?? [])
    precondition(expanded.variants?.map(\.height) == [2160, 720] && expanded.advertisedHeights == [2160, 1440])
    precondition(expanded.variants?.first?.liveAudio?.url.path == "/audio" && PlaybackProtocol.count == 1)
    let avcOnly = #"{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"video"},"streamingData":{"adaptiveFormats":[{"height":720}]}}"#
    // A client response whose audio is off-CDN or whose video id does not match
    // must never contribute a track, however good its video rendition looks.
    for rejected in [adaptive.replacingOccurrences(of: "cdn.googlevideo.com/audio", with: "example.com/audio"),
      adaptive.replacingOccurrences(of: #""videoId":"video""#, with: #""videoId":"other""#)] {
      PlaybackProtocol.prepare([endpoint: (200, rejected)])
      let limited = try await youtube.expanded(with: youtube.variants ?? [])
      precondition(limited.variants == youtube.variants, "Never offer video without its matching broadcast and audio")
    }
    PlaybackProtocol.prepare(["www.youtube.com/youtubei/v1/player:101": (403, ""), "www.youtube.com/youtubei/v1/player:3": (200, player), "manifest.googlevideo.com/master.m3u8": (200, master)])
    let fallback = try await resolver.resolve(StreamSource(provider: .youtube, key: "video"))
    precondition(fallback.variants?.count == 1, "One failed client must not hide the other client's media")
    PlaybackProtocol.prepare(["www.youtube.com/youtubei/v1/player": (403, ""),
      "www.youtube.com/watch": (200, "var ytInitialPlayerResponse = " + player),
      "manifest.googlevideo.com/master.m3u8": (200, master)])
    let refreshed = try await resolver.resolve(StreamSource(provider: .youtube, key: "video"))
    precondition(refreshed.variants?.count == 1 && PlaybackProtocol.count == 4,
      "After both cached clients fail, refresh the watch page once and use its live manifest")

    // The tv client is the source of the long-lived 4K renditions, and it needs
    // the watch page's player script for its timestamp. These open tv URLs need
    // no solver, so the CLI bundle still exercises the whole path: the script is
    // downloaded for the timestamp, the tv client is asked, and its tracks are
    // merged into the master. Locked-n rewriting runs against the real solver
    // end to end; a locked n it cannot rewrite is dropped, never served.
    PlaybackProtocol.prepare(["www.youtube.com/youtubei/v1/player:101": (403, ""),
      "www.youtube.com/youtubei/v1/player:3": (403, ""),
      "www.youtube.com/watch": (200, "var ytInitialPlayerResponse = " + player
        + scriptField),
      "manifest.googlevideo.com/master.m3u8": (200, master)])
    let withScript = try await resolver.resolve(StreamSource(provider: .youtube, key: "video"))
    precondition(PlaybackProtocol.count == 4, "A stale cached session must refresh the page before the tv path can run")
    let scriptBody = #"function base() { signatureTimestamp: 12345678 }"#
    let tvOpen = #"{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"video"},"streamingData":{"adaptiveFormats":[{"mimeType":"video/webm; codecs=\"vp9\"","url":"https://cdn.googlevideo.com/video?live=1","width":3840,"height":2160,"fps":60,"bitrate":18000000,"targetDurationSec":5},{"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","url":"https://cdn.googlevideo.com/audio?live=1","bitrate":144000,"targetDurationSec":5}]}}"#
    PlaybackProtocol.prepare(["www.youtube.com/youtubei/v1/player:28": (200, avcOnly),
      "www.youtube.com/s/player/test/base.js": (200, scriptBody),
      "www.youtube.com/youtubei/v1/player:7": (200, tvOpen)])
    let tele = try await withScript.expanded(with: withScript.variants ?? [])
    let served = tele.variants ?? []
    precondition(served.map(\.height) == [2160, 720] && served.allSatisfy { !$0.url.absoluteString.contains("n=") }
      && PlaybackProtocol.count == 3,
      "The tv client must be asked with the script timestamp and its open tracks merged into the master")
    precondition(served.first?.liveAudio?.url.path == "/audio")

    let alternate = avcOnly.replacingOccurrences(of: #""adaptiveFormats":"#,
      with: #""dashManifestUrl":"https://manifest.googlevideo.com/live.mpd","adaptiveFormats":"#)
    PlaybackProtocol.prepare([endpoint: (200, alternate), manifestKey: (200, liveMPD)])
    let complete = try await withScript.expanded(with: withScript.variants ?? [])
    precondition(complete.variants?.map(\.height) == [2160, 720] && PlaybackProtocol.count == 2,
      "A complete alternate MPD needs no TV player request")

    let missing = alternate.replacingOccurrences(of: "720", with: "1440")
    let intermediate = tvOpen.replacingOccurrences(of: "3840", with: "2560")
      .replacingOccurrences(of: "2160", with: "1440")
    PlaybackProtocol.prepare([endpoint: (200, missing), manifestKey: (200, liveMPD),
      "www.youtube.com/youtubei/v1/player:7": (200, intermediate)])
    let filled = try await withScript.expanded(with: withScript.variants ?? [])
    precondition(filled.variants?.map(\.height) == [2160, 1440, 720] && PlaybackProtocol.count == 3,
      "Keep looking for advertised resolutions missing from the alternate MPD")

    do {
      let fresh = PlaybackResolver(configuration: config)
      PlaybackProtocol.prepare(["www.youtube.com/watch": (200, "var ytInitialPlayerResponse = " + avcOnly + scriptField),
        "www.youtube.com/s/player/test/base.js": (200, scriptBody),
        "www.youtube.com/youtubei/v1/player:101": (403, ""),
        "www.youtube.com/youtubei/v1/player:3": (200, player),
        "manifest.googlevideo.com/master.m3u8": (200, master),
        endpoint: (200, avcOnly), "www.youtube.com/youtubei/v1/player:7": (200, tvOpen)])
      let initial = try await fresh.resolve(StreamSource(provider: .youtube, key: "video"))
      let before = PlaybackProtocol.count
      let upgraded = try await initial.expanded(with: initial.variants ?? [])
      precondition(upgraded.variants?.map(\.height) == [2160, 720] && PlaybackProtocol.count == before + 2,
        "4K discovery should reuse the script fetched for startup")
    }

    // Cancellation may finish URLProtocol callbacks after the task returns; test it last.
    PlaybackProtocol.prepare(["video.example/master.m3u8": (200, master)])
    let cancelled = Task { try await resolver.variants(at: url) }
    cancelled.cancel()
    do {
      _ = try await cancelled.value
      preconditionFailure("Playlist requests must propagate cancellation")
    } catch is CancellationError {} catch let error as URLError {
      precondition(error.code == .cancelled)
    }
    print("Passed all-provider resolver, request-count, authorization, offline, and cancellation regressions")
  }
}
