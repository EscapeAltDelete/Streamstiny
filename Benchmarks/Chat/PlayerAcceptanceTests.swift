import XCTest
import SwiftUI
import Vision
import AVFoundation
@preconcurrency import KSPlayer
@testable import ChatBenchmark

// No provider or network access required: exercise the native player surface.
@MainActor final class PlayerGestureTests: XCTestCase {
  func testVideoSurface() throws {
    let surface = VideoSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    let renderer = UIView()
    surface.setRenderingView(renderer, sourceID: "one", videoSize: surface.bounds.size)
    surface.configureAccessibility(resolution: "1280 × 720", chatEnabled: true)
    let controls = PlaybackControls()
    defer { controls.cancel() }
    var chatToggles = 0
    surface.tap = { count in controls.tap(count: count) { chatToggles += 1 } }

    let gestures = try XCTUnwrap(surface.gestureRecognizers)
    let taps = gestures.compactMap { $0 as? UITapGestureRecognizer }
    XCTAssertEqual(taps.map { $0.numberOfTapsRequired }.sorted(), [1, 2])
    let single = try XCTUnwrap(taps.first { $0.numberOfTapsRequired == 1 })
    let double = try XCTUnwrap(taps.first { $0.numberOfTapsRequired == 2 })
    let pinch = try XCTUnwrap(gestures.first { $0 is UIPinchGestureRecognizer })
    let pan = try XCTUnwrap(gestures.compactMap { $0 as? UIPanGestureRecognizer }.first)
    let hold = try XCTUnwrap(gestures.first { $0 is UILongPressGestureRecognizer })
    for delay in [0, 1_000] {
      surface.configureGestures(delayMS: delay, enabled: true)
      XCTAssertTrue(single.delegate?.gestureRecognizer?(single, shouldRequireFailureOf: double) == true,
        "A double tap always prevents the first tap from revealing the controls")
      XCTAssertFalse(surface.gestureRecognizer(double, shouldRequireFailureOf: single))
      for tap in taps {
        for other in [pan, pinch, hold] {
          XCTAssertTrue(tap.delegate?.gestureRecognizer?(tap, shouldRequireFailureOf: other) == true)
        }
      }
    }
    XCTAssertEqual(pan.maximumNumberOfTouches, 1)
    XCTAssertTrue(surface.gestureRecognizer(pan, shouldRecognizeSimultaneouslyWith: pinch),
      "A second finger can switch a pan into a pinch")
    XCTAssertTrue(surface.clipsToBounds)
    XCTAssertTrue(surface.isMultipleTouchEnabled)

    func perform(_ name: String) throws {
      let action = try XCTUnwrap(surface.accessibilityCustomActions?.first { $0.name == name })
      XCTAssertEqual(action.actionHandler?(action), true)
    }
    try perform("Toggle chat")
    XCTAssertEqual(chatToggles, 1)
    XCTAssertFalse(controls.visible)
    try perform("Zoom in")
    let picture = try XCTUnwrap(renderer.superview)
    XCTAssertEqual(picture.transform.a, 2)
    XCTAssertEqual(renderer.transform, .identity, "Zoom never changes the playback engine's own transform")
    XCTAssertEqual(surface.transform, .identity)
    XCTAssertEqual(surface.accessibilityValue, "1280 × 720, 200% zoom")
    surface.setRenderingView(renderer, sourceID: "one", videoSize: surface.bounds.size)
    XCTAssertEqual(picture.transform.a, 2, "A SwiftUI refresh must not reset zoom")
    try perform("Zoom out")
    XCTAssertEqual(picture.transform, .identity)
    try perform("Zoom in")
    surface.setRenderingView(renderer, sourceID: "two", videoSize: surface.bounds.size)
    XCTAssertEqual(picture.transform, .identity, "A reused engine must start a new stream at fit")
    XCTAssertFalse(controls.visible)
    surface.configureAccessibility(resolution: "", chatEnabled: false)
    XCTAssertFalse(surface.accessibilityCustomActions?.contains { $0.name == "Toggle chat" } == true)
    surface.configureGestures(delayMS: 500, enabled: false)
    XCTAssertFalse(surface.accessibilityActivate())
    XCTAssertFalse(controls.visible, "An inactive or covered surface cannot show playback controls")
    surface.configureGestures(delayMS: 0, enabled: true)
    XCTAssertTrue(surface.accessibilityActivate(), "VoiceOver activates controls directly without waiting for another tap")
    XCTAssertTrue(controls.visible)
    XCTAssertEqual(chatToggles, 1)
  }
}

@MainActor final class PlayerAcceptanceTests: XCTestCase {
  func testNativeResolutionSelection() async throws {
    let master = try XCTUnwrap(URL(string: "https://video.example/live.m3u8"))
    let dash = try XCTUnwrap(URL(string: "https://video.example/live.mpd"))
    XCTAssertEqual(try StreamSource.parse(dash.absoluteString).provider, .direct)
    let hls = HLSPlaylist.variants("""
      #EXTM3U
      #EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
      hd.m3u8
      """, base: master)
    let mpd = """
      <MPD xmlns="urn:mpeg:dash:schema:mpd:2011"><Period>
      <AdaptationSet mimeType="audio/mp4"><Representation bandwidth="128000"/></AdaptationSet>
      <AdaptationSet mimeType="video/mp4" frameRate="60000/1001" codecs="vp09.00">
      <Representation width="1920" height="1080" bandwidth="4000000"/>
      <Representation width="2560" height="1440" bandwidth="8000000"/>
      <Representation width="3840" height="2160" bandwidth="16000000"/>
      </AdaptationSet></Period></MPD>
      """
    let tracks = try DASHManifest(url: dash).variants(in: Data(mpd.utf8))
    var media = PlaybackMedia(master, variants: hls)
    media.additionalQualities = { (tracks, [2160, 4320]) }
    let expanded = try await media.expanded(with: hls)
    let choices = try XCTUnwrap(expanded.variants)
    XCTAssertEqual(choices.map(\.height), [2160, 1440, 1080])
    XCTAssertEqual(choices[0].label, "2160p · 60 fps · VP9")
    XCTAssertEqual(expanded.advertisedHeights.subtracting(choices.map(\.height)), [4320])
    XCTAssertEqual(NativePlayback.playbackURL(master: master, variant: choices[0], edgeURL: nil), dash)
    XCTAssertEqual(NativePlayback.playbackURL(master: master, variant: choices[2], edgeURL: nil).lastPathComponent, "hd.m3u8")
    XCTAssertEqual(NativePlayback.playbackURL(master: master, variant: nil, edgeURL: nil), master)
    for invalid in [mpd.replacingOccurrences(of: "audio/mp4", with: "text/plain"),
      mpd.replacingOccurrences(of: "<Period>", with: "<Period><ContentProtection/>")] {
      XCTAssertThrowsError(try DASHManifest(url: dash).variants(in: Data(invalid.utf8)))
    }
    let video = try XCTUnwrap(URL(string: "https://cdn.googlevideo.com/video?itag=313&live=1"))
    let audio = try XCTUnwrap(URL(string: "https://cdn.googlevideo.com/audio?itag=140&live=1"))
    let live = HLSVariant(url: video, width: 3840, height: 2160, bandwidth: 14000000,
      frameRate: 30, externalMedia: false, codecs: "vp9", liveAudio: .init(url: audio, duration: 5, bandwidth: 128000))
    let manifest = try YouTubeResolver.liveManifest(live, head: 101, now: Date(timeIntervalSince1970: 120))
    XCTAssertEqual(manifest.components(separatedBy: "startNumber=\"89\"").count, 3)
    XCTAssertEqual(manifest.components(separatedBy: "&amp;sq=$Number$").count, 3)
    XCTAssertTrue(manifest.contains("1970-01-01T00:01:00Z"))
    let gateway = try await PlaylistGateway.start(source: StreamSource(provider: .youtube, key: "video"),
      variants: [], resolver: PlaybackResolver())
    defer { gateway.stop() }
    let local = await gateway.publishDASH(manifest)
    let (data, response) = try await URLSession.shared.data(from: local)
    XCTAssertEqual(response.mimeType, "application/dash+xml")
    XCTAssertEqual(try DASHManifest(url: local).variants(in: data).map(\.height), [2160])
  }

  func testFailedSwitchReleasesPreviousStream() async {
    let playback = NativePlayback()
    defer { playback.stop() }
    await playback.load(StreamSource(provider: .direct, key: "https://127.0.0.1:1/live.m3u8"))
    XCTAssertNotNil(playback.hls)
    let invalid = StreamSource(provider: .direct, key: "https://[")
    XCTAssertNil(invalid.pageURL)
    await playback.load(invalid)
    XCTAssertNil(playback.hls)
  }
  func testAudioGraphWaitsForPCMAndReusesSource() throws {
    let output = AudioEnginePlayer()
    defer { output.pause() }
    func sources() -> [AVAudioSourceNode] {
      output.engine.attachedNodes.compactMap { $0 as? AVAudioSourceNode }
    }
    output.play()
    XCTAssertTrue(output.needsFirstFrame)
    XCTAssertFalse(output.engine.isRunning)
    XCTAssertTrue(sources().isEmpty)
    XCTAssertFalse(output.engine.attachedNodes.contains { $0 is AVAudioUnitTimePitch })

    let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    output.prepare(audioFormat: stereo)
    let original = try XCTUnwrap(sources().first)
    output.prepare(audioFormat: stereo)
    XCTAssertTrue(sources().first === original)
    output.prepare(audioFormat: try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)))
    XCTAssertEqual(sources().count, 1)
    XCTAssertFalse(sources().first === original)
    XCTAssertEqual(output.engine.attachedNodes.filter { $0 is AVAudioUnitTimePitch }.count, 1)
  }

  func testBufferingProgressDoesNotRefreshPlayback() {
    var updates = 0
    let playback = HLSPlayback(url: URL(string: "https://example.com/live.m3u8")!, variant: nil,
      headers: [:], provider: .direct, playing: false) { updates += 1 }
    defer { playback.stop() }
    let before = updates
    for progress in 0...100 { playback.changeBuffering(player: playback.engine, progress: progress) }
    XCTAssertEqual(updates, before)
    playback.changeLoadState(player: playback.engine)
    XCTAssertEqual(updates, before + 1)
  }

  func testStreamBookmarksPersistWithoutPlayback() throws {
    let suite = "gg.streamstiny.bookmarks." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let custom = try StreamSource.parse("https://example.com/live.m3u8")
    let watched = StreamSource(provider: .youtube, key: "UC554eY5jNUfDq3yDOJYirOQ")
    let library = StreamLibrary(defaults: defaults)
    library.benchmarkConsume(.embeds([DirectoryItem(source: custom, name: "Saved custom", live: true, viewers: 0, dggViewers: 0)]))
    library.select(custom); library.togglePin(custom)
    library.select(watched)
    library.benchmarkConsume(.embeds([]))
    XCTAssertTrue(library.directory.isEmpty)
    XCTAssertEqual(library.pinned.map(\.source), [custom])
    XCTAssertEqual(library.pinned.first?.name, "Saved custom")
    defaults.set(false, forKey: "enableStreamPinning")
    let restarted = StreamLibrary(defaults: defaults)
    XCTAssertFalse(restarted.connected, "Loading bookmarks does not connect discovery or create a player")
    XCTAssertEqual(restarted.pinned, library.pinned)
    XCTAssertEqual(restarted.selected, watched)
    restarted.select(try XCTUnwrap(restarted.pinned.first?.source))
    XCTAssertEqual(restarted.selected, custom)
    XCTAssertEqual(restarted.name(for: custom), "Saved custom")
    XCTAssertEqual(restarted.pinned.count, 1)
    restarted.togglePin(custom)
    XCTAssertTrue(StreamLibrary(defaults: defaults).pinned.isEmpty)
    let duplicate = StreamBookmark(source: custom, name: "Saved custom")
    let invalid = StreamBookmark(source: StreamSource(provider: .direct, key: "http://invalid.test"), name: "Invalid")
    defaults.set(try JSONEncoder().encode([duplicate, duplicate, invalid]), forKey: "pinnedStreams")
    XCTAssertEqual(StreamLibrary(defaults: defaults).pinned, [duplicate], "Ignore invalid and duplicate persisted identities")
    defaults.set(Data("invalid".utf8), forKey: "pinnedStreams")
    XCTAssertTrue(StreamLibrary(defaults: defaults).pinned.isEmpty)
  }

  private func waitForMenu(_ host: UIViewController, presented: Bool) async throws {
    for _ in 0..<200 {
      if presented {
        if let menu = host.presentedViewController, menu.view.window != nil,
          !menu.isBeingPresented, !menu.isBeingDismissed, menu.transitionCoordinator == nil { return }
      } else if host.presentedViewController == nil { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Stream menu transition did not finish")
  }

  func testStreamMenuPinningPresentation() async throws {
    let defaults = UserDefaults.standard, previous = defaults.object(forKey: "enableStreamPinning")
    defaults.set(true, forKey: "enableStreamPinning")
    defer { defaults.set(previous, forKey: "enableStreamPinning") }
    let suite = "gg.streamstiny.menu." + UUID().uuidString
    let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { storage.removePersistentDomain(forName: suite) }
    let library = StreamLibrary(defaults: storage), controls = PlaybackControls()
    defer { controls.cancel() }
    let saved = try StreamSource.parse("https://example.com/live.m3u8")
    library.benchmarkConsume(.embeds([DirectoryItem(source: saved, name: "Saved custom", live: true, viewers: 0, dggViewers: 0)]))
    library.togglePin(saved)
    library.select(StreamSource.initial)
    let window = try XCTUnwrap((UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first)
    let host = UIHostingController(rootView: StreamMenu(library: library, controls: controls, addStream: {}))
    window.rootViewController = host; window.makeKeyAndVisible(); host.view.layoutIfNeeded()
    defer { window.rootViewController = UIViewController() }
    controls.menuPresented = true
    try await waitForMenu(host, presented: true)
    let labels = try text(in: snapshot(window, name: "stream-menu-pinned"))
    XCTAssertTrue(labels.localizedCaseInsensitiveContains("Pinned"), labels)
    XCTAssertEqual(labels.components(separatedBy: "Saved custom").count - 1, 1, "Pinned and discovery sections must not duplicate a stream")
    controls.menuPresented = false
    try await waitForMenu(host, presented: false)
    defaults.set(false, forKey: "enableStreamPinning")
    try await Task.sleep(for: .milliseconds(300))
    controls.menuPresented = true
    try await waitForMenu(host, presented: true)
    let disabled = try text(in: snapshot(window, name: "stream-menu-pinning-disabled"))
    XCTAssertFalse(disabled.localizedCaseInsensitiveContains("Pinned"), disabled)
    XCTAssertEqual(library.pinned.count, 1, "Disabling the UI preserves bookmarks")
    library.benchmarkConsume(.embeds([]))
    controls.menuPresented = false
    try await waitForMenu(host, presented: false)
    defaults.set(true, forKey: "enableStreamPinning")
    try await Task.sleep(for: .milliseconds(300))
    controls.menuPresented = true
    try await waitForMenu(host, presented: true)
    let missing = try text(in: snapshot(window, name: "stream-menu-bookmark-after-discovery"))
    XCTAssertTrue(missing.contains("Saved custom"), missing)
    library.select(saved)
    try await Task.sleep(for: .milliseconds(300))
    let selected = try text(in: snapshot(window, name: "stream-menu-selected-bookmark"))
    XCTAssertEqual(selected.components(separatedBy: "Saved custom").count - 1, 1)
    XCTAssertFalse(selected.localizedCaseInsensitiveContains("Pinned"), selected)
  }

  func testTwitchBitrateAndQualitySwitch() async throws { try await verifyProvider(.twitch, channel: "saltybet") }
  func testKickBitrateAndQualitySwitch() async throws { try await verifyProvider(.kick, channel: "xqc") }
  private func verifyProvider(_ provider: StreamSource.Provider, channel: String) async throws {
    let defaults = UserDefaults.standard
    let keys = ["showBitrate", "showViewers", "showDGGViewers"]
    let previous = keys.map { defaults.object(forKey: $0) }
    for key in keys { defaults.set(true, forKey: key) }
    defer { for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) } }
    let suite = "gg.streamstiny.provider." + UUID().uuidString
    let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { storage.removePersistentDomain(forName: suite) }
    let playback = NativePlayback(), controls = PlaybackControls(), library = StreamLibrary(defaults: storage)
    defer { playback.stop(); controls.cancel() }
    playback.configure(automatic: false, target: 3, highest: false, showBitrate: true)
    let source = StreamSource(provider: provider, key: channel)
    do { _ = try await PlaybackResolver().resolve(source) }
    catch { throw XCTSkip("External \(provider.rawValue) preflight: \(error.localizedDescription)") }
    await playback.load(source)
    if playback.status == .ended { throw XCTSkip("Public \(provider.rawValue) test channel is offline") }
    if let error = playback.error { throw XCTSkip("External \(provider.rawValue) resolver unavailable: \(error)") }
    library.select(source)
    library.benchmarkConsume(.embeds([DirectoryItem(source: source, name: channel, live: true, viewers: 1234, dggViewers: 56)]))
    let window = try XCTUnwrap((UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first)
    // This manually hosted controller has no SwiftUI Scene ancestor.
    func player(obscured: Bool = false, phase: ScenePhase = .active) -> some View {
      PlayerView(source: source, chatGesturesEnabled: false, playback: playback, controls: controls,
        library: library, gesturesBlocked: obscured, addStream: {}, toggleChat: {})
        .environment(\.scenePhase, phase)
    }
    let host = UIHostingController(rootView: player())
    window.rootViewController = host; window.makeKeyAndVisible(); host.view.layoutIfNeeded()
    defer { window.rootViewController = UIViewController() }
    try await Task.sleep(for: .milliseconds(300))
    controls.show(); controls.cancel()
    for _ in 0..<200 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNotNil(playback.bitrate, playback.error ?? "Missing UI metric; engine=\(playback.hls?.engine.dynamicInfo?.videoBitrate ?? 0), controls=\(controls.visible), app=\(UIApplication.shared.applicationState.rawValue)")
    let playerEngine = try XCTUnwrap(playback.hls?.engine)
    if playerEngine.tracks(mediaType: .audio).contains(where: { $0.isEnabled }) {
      let output = try XCTUnwrap(playerEngine.audioOutput as? AudioEnginePlayer)
      XCTAssertFalse(output.needsFirstFrame)
      XCTAssertTrue(output.engine.isRunning)
      let pitch = try XCTUnwrap(output.engine.attachedNodes.first { $0 is AVAudioUnitTimePitch })
      let format = pitch.outputFormat(forBus: 0)
      XCTAssertGreaterThan(format.channelCount, 0)
      XCTAssertTrue(format.sampleRate.isFinite && format.sampleRate > 0)
    }
    XCTAssertEqual(playback.buffered, 0, "Hidden quality info needs no buffer samples with catch-up off")
    playback.setQualityInfoVisible(true)
    XCTAssertEqual(playback.buffered, max(0, playerEngine.playableTime - playerEngine.currentPlaybackTime), accuracy: 0.1)
    playback.setQualityInfoVisible(false)
    let hiddenBuffer = playback.buffered
    let metrics = try XCTUnwrap(playerEngine.dynamicInfo)
    let dropped = metrics.droppedVideoFrameCount
    var measurements = Set<Int64>()
    for _ in 0..<6 {
      if let value = playback.bitrate { measurements.insert(value.bitsPerSecond) }
      try await Task.sleep(for: .seconds(1))
    }
    XCTAssertEqual(playback.buffered, hiddenBuffer)
    print("VIDEO_RENDER \(provider.rawValue) fps=\(metrics.displayFPS) dropped=\(Int(metrics.droppedVideoFrameCount) - Int(dropped)) sync=\(metrics.audioVideoSyncDiff)")
    print("DYNAMIC_VIDEO_BITRATE \(provider.rawValue) " + measurements.sorted().map(String.init).joined(separator: ","))
    let displayed = try statisticsText(in: host.view, name: "\(provider.rawValue)-original-statistics")
    XCTAssertTrue(displayed.localizedCaseInsensitiveContains("kbps"), displayed)
    XCTAssertFalse(displayed.localizedCaseInsensitiveContains("Mbps"), displayed)
    XCTAssertTrue(displayed.contains("DGG"), displayed)
    XCTAssertTrue(displayed.contains("56"), displayed)
    XCTAssertTrue(displayed.contains("1,234") || displayed.contains("1234"), displayed)
    let ids: [String?] = playback.variants.prefix(2).map { Optional($0.id) } + [nil]
    for id in ids {
      playback.chooseQuality(id)
      for _ in 0..<200 {
        if !playback.switching, playback.hls?.engine.isReadyToPlay == true, playback.bitrate != nil { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTAssertEqual(playback.qualityID, id)
      XCTAssertNotNil(playback.bitrate, playback.error ?? "Bitrate missing after quality change")
    }
    let engine = playback.hls
    library.togglePin(try StreamSource.parse("https://example.com/live.m3u8"))
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(playback.hls === engine, "Bookmarking preserves the existing player")
    XCTAssertEqual(library.selected, source)
    host.rootView = player(obscured: true)
    try await Task.sleep(for: .milliseconds(300))
    let coveredSamples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertGreaterThan(ChatBenchmarkMetrics.bitrateSamples, coveredSamples)
    XCTAssertNotNil(playback.bitrate)
    XCTAssertTrue(playback.hls === engine)
    host.rootView = player()
    for _ in 0..<100 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNotNil(playback.bitrate)
    host.rootView = player(phase: .background)
    try await Task.sleep(for: .milliseconds(300))
    let backgroundSamples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertEqual(ChatBenchmarkMetrics.bitrateSamples, backgroundSamples, "Background scenes suspend statistics")
    XCTAssertNil(playback.bitrate)
    host.rootView = player()
    try await Task.sleep(for: .milliseconds(300))
    controls.show(); controls.cancel()
    for _ in 0..<100 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNotNil(playback.bitrate)
    controls.menuPresented = true
    try await Task.sleep(for: .milliseconds(300))
    let samples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertGreaterThan(ChatBenchmarkMetrics.bitrateSamples, samples, "Stream menu keeps statistics live")
    XCTAssertNotNil(playback.bitrate)
    controls.menuPresented = false
    try await Task.sleep(for: .milliseconds(500))
    controls.settingsPresented = true
    let qualitySamples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertGreaterThan(ChatBenchmarkMetrics.bitrateSamples, qualitySamples, "Quality menu keeps statistics live")
    XCTAssertNotNil(playback.bitrate)
    controls.settingsPresented = false
    try await Task.sleep(for: .seconds(4))
    XCTAssertFalse(controls.visible)
    XCTAssertNil(playback.bitrate)
    let idleSamples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertEqual(ChatBenchmarkMetrics.bitrateSamples, idleSamples, "Idle controls stop sampling")
    controls.show(); controls.cancel()
    for _ in 0..<100 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNotNil(playback.bitrate)
    defaults.set(false, forKey: "showBitrate")
    try await Task.sleep(for: .milliseconds(300))
    let disabledSamples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertNil(playback.bitrate)
    XCTAssertEqual(ChatBenchmarkMetrics.bitrateSamples, disabledSamples, "Disabled bitrate does no metric work")
    let disabled = try statisticsText(in: host.view, name: "\(provider.rawValue)-statistics-disabled")
    XCTAssertFalse(disabled.localizedCaseInsensitiveContains("kbps"), disabled)
  }
  private func snapshot(_ view: UIView, name: String) -> UIImage {
    view.layoutIfNeeded()
    let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
      view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: image)
    attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    return image
  }
  private func statisticsText(in view: UIView, name: String) throws -> String {
    // Inspect the original header, excluding unrelated text inside the live video.
    try text(in: snapshot(view, name: name), region: CGRect(x: 0, y: 0.75, width: 1, height: 0.25))
  }
  private func text(in image: UIImage, region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) throws -> String {
    let request = VNRecognizeTextRequest()
    request.minimumTextHeight = 0.005
    request.regionOfInterest = region
    try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
  }
  func testGeneralOpensWithTheSavedTapDelay() async throws {
    let defaults = UserDefaults.standard
    let key = PlaybackTapTiming.preferenceKey
    let previous = defaults.object(forKey: key)
    let window = try XCTUnwrap((UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first)
    let original = window.rootViewController
    defer {
      defaults.set(previous, forKey: key)
      window.rootViewController = original
    }

    func labels(name: String) async throws -> String {
      let host = UIHostingController(rootView: NavigationStack { GeneralPreferencesView() })
      window.rootViewController = host
      window.makeKeyAndVisible()
      host.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(300))
      return try text(in: snapshot(host.view, name: name))
    }

    defaults.removeObject(forKey: key)
    let initial = try await labels(name: "general-default-tap-delay")
    XCTAssertTrue(initial.contains("\(PlaybackTapTiming.defaultDelayMS) ms"), initial)
    XCTAssertNil(defaults.object(forKey: key), "Browsing General must not write the default")
    defaults.set(475, forKey: key)
    let reopened = try await labels(name: "general-saved-tap-delay")
    XCTAssertTrue(reopened.contains("475 ms"), reopened)
    XCTAssertEqual(defaults.integer(forKey: key), 475)
    for endpoint in [0, 1_000] {
      defaults.set(endpoint, forKey: key)
      let shown = try await labels(name: "general-tap-delay-\(endpoint)")
      XCTAssertTrue(shown.contains("\(endpoint) ms"), shown)
      XCTAssertEqual(defaults.integer(forKey: key), endpoint)
    }
  }

  func testAngelThumpStatisticsAndRecovery() async throws {
    let defaults = UserDefaults.standard, previous = UserDefaults.standard.object(forKey: "showBitrate")
    let previousLatency = defaults.object(forKey: HLSLowLatency.preferenceKey)
    defaults.set(true, forKey: HLSLowLatency.preferenceKey)
    defer { defaults.set(previous, forKey: "showBitrate"); defaults.set(previousLatency, forKey: HLSLowLatency.preferenceKey) }
    defaults.set(true, forKey: "showBitrate")
    let playback = NativePlayback()
    defer { playback.stop() }
    playback.configure(automatic: false, target: 3, highest: false, showBitrate: true)
    let source = StreamSource(provider: .angelthump, key: "beetlorddwight")
    await playback.load(source)
    if playback.status == .ended { throw XCTSkip("Public live test channel is offline") }
    for _ in 0..<150 {
      if playback.hls?.engine.isReadyToPlay == true, !playback.variants.isEmpty { break }
      try await Task.sleep(for: .milliseconds(200))
    }
    XCTAssertTrue(playback.hls?.engine.isReadyToPlay == true, playback.error ?? "No ready player")
    XCTAssertNil(playback.bitrate, "Hidden controls perform no bitrate-specific updates")
    let window = try XCTUnwrap((UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first)
    let controls = PlaybackControls()
    let host = UIHostingController(rootView: PlayerView(source: source, chatGesturesEnabled: false,
      playback: playback, controls: controls, library: StreamLibrary(), addStream: {}, toggleChat: {}).environment(\.scenePhase, .active))
    window.rootViewController = host; window.makeKeyAndVisible(); host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(300))
    controls.show(); controls.cancel()
    defer { controls.cancel() }
    for _ in 0..<100 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let bitrate = try XCTUnwrap(playback.bitrate, "The real decoder and playlist must populate the information row")
    try await Task.sleep(for: .milliseconds(300))
    let displayed = try statisticsText(in: host.view, name: "live-bitrate-information")
    XCTAssertTrue(displayed.localizedCaseInsensitiveContains("kbps"), displayed)
    print("PLAYER_BITRATE " + bitrate.title + " " + bitrate.label + " resolution=" + playback.resolution)
    defaults.set(false, forKey: "showBitrate")
    playback.configure(automatic: false, target: 3, highest: false, showBitrate: false)
    try await Task.sleep(for: .milliseconds(300))
    let disabled = try statisticsText(in: host.view, name: "bitrate-disabled")
    XCTAssertFalse(disabled.localizedCaseInsensitiveContains("kbps"), disabled)
    XCTAssertNil(playback.bitrate)
    defaults.set(true, forKey: "showBitrate")
    playback.configure(automatic: false, target: 3, highest: false, showBitrate: true)
    for _ in 0..<20 {
      if playback.bitrate != nil { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertNotNil(playback.bitrate)
    controls.tap(count: 1, toggleChat: {})
    controls.cancel()
    try await Task.sleep(for: .milliseconds(100))
    let samples = ChatBenchmarkMetrics.bitrateSamples
    try await Task.sleep(for: .seconds(2))
    XCTAssertEqual(ChatBenchmarkMetrics.bitrateSamples, samples, "Hidden controls stop bitrate-specific work")
    XCTAssertNil(playback.bitrate)
    if let quality = playback.variants.first?.id {
      playback.chooseQuality(quality)
      for _ in 0..<100 {
        if !playback.switching, playback.playing { break }
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    let quality = playback.qualityID
    let hls = try XCTUnwrap(playback.hls)
    hls.finish(player: hls.engine, error: nil)
    XCTAssertNotEqual(playback.status, .ended, "A decoder callback is not authoritative stream-end evidence")
    for _ in 0..<100 {
      if !hls.finished, playback.playing { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(playback.hls === hls, "Recover the existing player rather than replacing its ownership")
    XCTAssertFalse(hls.finished, playback.error ?? "Recovery did not reinstall live media")
    XCTAssertTrue(playback.playing, playback.error ?? "Recovered media did not resume")
    XCTAssertEqual(playback.qualityID, quality, "Automatic recovery preserves the selected quality")
    XCTAssertNotEqual(playback.status, .ended)
    let settings = UIHostingController(rootView: SettingsView(chat: ChatStore()))
    window.rootViewController = settings; settings.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(300))
    let labels = try text(in: snapshot(settings.view, name: "settings-categories"))
    for category in ["General", "Player", "Chat", "Notifications", "Accounts"] { XCTAssertTrue(labels.contains(category), labels) }
    XCTAssertEqual(defaults.bool(forKey: "showBitrate"), true, "Navigation must not reset preferences")
    window.rootViewController = UIViewController()
  }
}
