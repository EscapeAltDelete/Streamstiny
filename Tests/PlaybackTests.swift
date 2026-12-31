import AVFoundation
import Foundation

@main struct PlaybackTests {
  static func main() async throws {
    for (input, provider, key) in [
      ("https://www.twitch.tv/channel", StreamSource.Provider.twitch, "channel"),
      ("https://player.twitch.tv/?channel=channel", .twitch, "channel"),
      ("https://kick.com/channel", .kick, "channel"),
      ("https://angelthump.com/channel", .angelthump, "channel"),
      ("https://www.destiny.gg/bigscreen#linkers/ozma", .linkers, "ozma"),
      ("#linkers/ozma", .linkers, "ozma"),
      ("https://linkers.ooo/user/ozma", .linkers, "ozma"),
      ("https://www.linkers.ooo/user/Ozma_42/?ref=chat", .linkers, "Ozma_42"),
      ("https://linkers.ooo/streaming/channels/ozma", .linkers, "ozma"),
      ("https://www.linkers.ooo/streaming/channels/ozma/?autoplay=1", .linkers, "ozma"),
      ("https://linkers.ooo/streaming/embed/channels/ozma", .linkers, "ozma"),
      ("https://linkers.ooo/streaming/embed/player/ozma?autoplay=1", .linkers, "ozma"),
      ("https://www.youtube.com/@channel/live", .youtube, "@channel"),
      ("https://www.youtube.com/watch?v=live-id", .youtube, "live-id"),
      ("https://rumble.com/embed/id/", .rumble, "id"),
      ("https://vimeo.com/123", .vimeo, "123"),
      ("https://facebook.com/channel/live", .facebook, "channel/live"),
      ("https://video.example/live.m3u8", .direct, "https://video.example/live.m3u8"),
      ("#direct/https://video.example/live.m3u8", .direct, "https://video.example/live.m3u8"),
    ] {
      let source = try StreamSource.parse(input)
      precondition(source.provider == provider && source.key == key)
      let decoded = try JSONDecoder().decode(StreamSource.self, from: JSONEncoder().encode(source))
      precondition(decoded == source)
    }
    for input in ["https:///live.m3u8", "https://name@video.example/live.m3u8",
      "#direct/https://name@video.example/live.m3u8"] {
      do { _ = try StreamSource.parse(input); preconditionFailure("Direct video URLs require a host without credentials") }
      catch SourceError.invalid {}
    }
    let linkers = try StreamSource.parse("ozma", provider: .linkers)
    precondition(linkers.id == "linkers:ozma" && linkers.matches(StreamSource(provider: .linkers, key: "Ozma")))
    precondition(linkers.pageURL?.absoluteString == "https://linkers.ooo/user/ozma")
    let roundTrip = try StreamSource.parse(linkers.pageURL!.absoluteString)
    precondition(roundTrip == linkers)
    for invalid in ["https://linkers.ooo/", "https://linkers.ooo/streaming",
      "https://linkers.ooo/user/", "https://linkers.ooo/user/ozma/extra", "https://linkers.ooo/user/a.b",
      "https://linkers.ooo.evil.example/user/ozma", "http://linkers.ooo/user/ozma", "https://name@linkers.ooo/user/ozma",
      "https://linkers.ooo/streaming/channels/", "https://linkers.ooo/streaming/channels/ozma/extra",
      "https://linkers.ooo.evil.example/streaming/channels/ozma",
      "https://linkers.ooo/streaming/embed/player/ozma/extra", "https://linkers.ooo/streaming?channel=ozma"] {
      do { _ = try StreamSource.parse(invalid); preconditionFailure("Invalid Linkers channel") }
      catch SourceError.invalid {}
    }
    let base = URL(string: "https://video.example/master.m3u8")!
    let mixed = """
      #EXTM3U
      #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1080x1920,FRAME-RATE=60,CODECS="hvc1.1.6.L123"
      portrait.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=2560x1440,FRAME-RATE=60,CODECS="hvc1.1.6.L123"
      landscape.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=12000000,RESOLUTION=1920x1080,FRAME-RATE=60,CODECS="avc1.640028"
      hd.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=3840x2160,FRAME-RATE=60,CODECS="hvc1.1.6.L153"
      uhd.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=0x0,VIDEO="chunked",CODECS="hvc1.1.6.L153"
      source.m3u8
      """
    let ranked = HLSPlaylist.variants(mixed, base: base)
    precondition(ranked.map { $0.url.lastPathComponent } == ["source.m3u8", "uhd.m3u8", "landscape.m3u8", "hd.m3u8", "portrait.m3u8"])
    precondition(ranked[4].label == "1080p · Portrait · 60 fps · HEVC")
    precondition(ranked.first?.label == "Source")
    precondition(ranked[1].playbackURL(master: base) == ranked[1].url)
    let encodings = [5, 8, 6].map {
      "#EXT-X-STREAM-INF:BANDWIDTH=\($0)000000,RESOLUTION=1920x1080,FRAME-RATE=60\n\($0).m3u8"
    }
    for order in [encodings, Array(encodings.reversed()), [encodings[1], encodings[0], encodings[2]]] {
      let choices = HLSPlaylist.variants("#EXTM3U\n" + order.joined(separator: "\n"), base: base)
      precondition(choices.count == 1 && choices[0].url.lastPathComponent == "8.m3u8")
    }
    let external = HLSVariant(url: ranked[1].url, width: 3840, height: 2160, bandwidth: 9000000, frameRate: 60, externalMedia: true)
    precondition(external.playbackURL(master: base) == base, "Keep alternate audio on its master")
    var split = ranked[1]
    split.liveAudio = .init(url: base, duration: 5, bandwidth: 128000)
    precondition(!PlaybackStatus.useMasterOnRetry(split, master: base, attempt: 1))
    precondition(PlaybackStatus.useMasterOnRetry(split, master: base, attempt: 2))
    precondition(PlaybackStatus.useMasterOnRetry(split, master: base, attempt: 3))
    precondition(!PlaybackStatus.useMasterOnRetry(external, master: base, attempt: 2))
    precondition(!PlaybackStatus.useMasterOnRetry(nil, master: base, attempt: 2))
    var supplemental = external
    supplemental.trackManifest = external.url
    precondition(PlaybackStatus.useMasterOnRetry(supplemental, master: base, attempt: 2))
    precondition(!PlaybackStatus.useMasterOnRetry(supplemental, master: external.url, attempt: 2))
    try ChatEncodingTests.run()
    try ChatPollTests.run()
    try await ChatUserRosterTests.run()
    try await ChatAssetsTests.run()
    ChatImageFormatTests.run()
    TwitchPlaybackTests.run()
    LowLatencyTests.run()
    PlaybackGestureTests.run()
    precondition([0, 1, 2].compactMap { PlaybackStatus.retryDelay(attempt: $0) } == [1, 2, 4])
    precondition(PlaybackStatus.retryDelay(attempt: 3) == nil && PlaybackStatus.retryDelay(attempt: -1) == nil)
    for code in [403, 404, 408, 429, 500, 502, 503, 504] {
      precondition(PlaybackStatus.recoverable(PlaybackFailure.http(code)), "Transient/CDN failures are not stream-ended evidence")
    }
    precondition(!PlaybackStatus.recoverable(PlaybackFailure.offline) && !PlaybackStatus.recoverable(PlaybackFailure.restricted))
    precondition(!PlaybackStatus.recoverable(CancellationError()))
    precondition(PlaybackStatus.recovering.error == nil && PlaybackStatus.buffering.error == nil)
    precondition(PlaybackStatus.ended.error == "This stream has ended.")
    precondition(StreamBitrate(6_250_000)?.label == "6250 kbps")
    precondition(StreamBitrate(128_000)?.label == "128 kbps")
    precondition(StreamBitrate(1_234_000)?.label == "1234 kbps")
    precondition(StreamBitrate(128_000)?.title == "Estimated video bitrate")
    precondition(StreamBitrate(6_250_000) != StreamBitrate(4_000_000), "Changing video packet measurements must change the display")
    precondition(StreamBitrate(0) == nil && StreamBitrate(-1) == nil)
    var connectivity = PlaybackConnectivity()
    precondition(!connectivity.update(available: true), "An initial healthy path must not restart CDN retries")
    precondition(!connectivity.update(available: false))
    precondition(!connectivity.update(available: false))
    precondition(connectivity.update(available: true), "A genuine reconnection can resume bounded recovery")
    precondition(!connectivity.update(available: true), "Duplicate path notifications cannot create a retry loop")
    try await TwitchBackupTests.run()
    try await PlaybackResolverTests.run()
    print("Passed live-source parsing, persistence, and quality regressions")
  }
}
