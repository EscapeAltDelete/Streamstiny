import AVFoundation
import AVKit
import MediaPlayer
import Observation
@preconcurrency import Network
import SwiftUI
import UIKit

@MainActor @Observable final class NativePlayback: NSObject, AVPictureInPictureControllerDelegate {
  private(set) var hls: HLSPlayback?
  private(set) var title = ""
  private(set) var status: PlaybackStatus = .stopped
  var loading: Bool { status == .connecting }
  var buffering: Bool { status == .buffering || status == .recovering }
  var playing: Bool { status == .playing }
  var error: String? { status.error }
  private var pipelineFailed: Bool { hls?.finished == true }
  private(set) var variants: [HLSVariant] = []
  var unavailableHeights: [Int] {
    (media?.advertisedHeights ?? []).subtracting(variants.map(\.height)).sorted(by: >)
  }
  private(set) var qualityID: String?
  private(set) var edge: AngelEdge?
  private(set) var discovering = false
  private(set) var switching = false
  private(set) var settingsError: String?
  private var videoSize = CGSize.zero
  var resolution: String {
    videoSize.height > 0 ? "\(Int(videoSize.width)) × \(Int(videoSize.height))" : ""
  }
  private(set) var bitrate: StreamBitrate?
  private var reportsBitrate = false
  private var informationVisible = false
  private var nextBitrateCheck = 0.0
  private(set) var buffered = 0.0
  @ObservationIgnored private var qualityInfoVisible = false
  private(set) var waitingForAds = false
  private(set) var catchingUp = false
  private(set) var automaticallyCatchingUp = false
  private var automaticCatchUp = false
  private var targetBuffer = 3.0
  private var highestQuality = false
  private var nextBufferCheck = 0.0
  private(set) var playbackRate: Float = 0
  private struct NowPlayingState: Equatable {
    let title: String
    let rate: Float
  }
  private var nowPlayingState: NowPlayingState?
  private var previousDefaultRate: Float = 1
  private var media: PlaybackMedia?
  private var discovery: Task<Void, Never>?
  private var selection: Task<Void, Never>?
  private var selectionVersion = 0
  @ObservationIgnored private var stall: Task<Void, Never>?
  var supportsEdges: Bool {
    source?.provider == .angelthump
      && variants.contains {
        !$0.externalMedia && AngelEdge.amsterdam.replacingHost(in: $0.url) != nil
      }
  }
  private let resolver = PlaybackResolver()
  private var source: StreamSource?
  private var playlistGateway: PlaylistGateway?
  @ObservationIgnored private var retry: Task<Void, Never>?
  private var retryVersion = 0
  private var generation = 0
  private var failures = 0
  private var healthySince: Date?
  @ObservationIgnored private var network: NWPathMonitor?
  private var networkVersion = 0
  private var connectivity = PlaybackConnectivity()
  private var wantsPlayback = true
  private var commands: [PlaybackCommandTarget] = []

  deinit { network?.cancel(); retry?.cancel(); stall?.cancel() }

  var pipActive: Bool { hls?.engine.pipController?.isPictureInPictureActive == true }

  nonisolated func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (
      Bool
    ) -> Void
  ) {
    completionHandler(true)
  }
  func load(_ source: StreamSource, force: Bool = false, verifyEnd: Bool = false) async {
    guard force || self.source != source || hls == nil else {
      return
    }
    endCatchUp()
    setAutomaticCatchUp(false)
    generation += 1
    let version = generation
    selectionVersion += 1
    selection?.cancel()
    discovery?.cancel()
    discovering = false
    switching = false
    if !force {
      qualityID = nil
      edge = nil
      variants = []
      media = nil
      settingsError = nil
      videoSize = .zero
      buffered = 0
      stall?.cancel()
      stall = nil
      wantsPlayback = true
      failures = 0
      cancelRetry()
    }
    self.source = source
    if wantsPlayback { monitorNetwork() }
    title = source.title
    status = .connecting
    clearBitrate()
    nextBitrateCheck = 0
    healthySince = nil
    if !force {
      hls?.pause()
      playlistGateway?.stop()
      playlistGateway = nil
    }
    // Reuse the engine on a successful switch, but never leave the old
    // stream attached if resolving its replacement fails.
    var installed = false
    defer {
      if !force, !installed, version == generation {
        hls?.stop()
        hls = nil
      }
    }
    do {
      var media = try await resolver.resolve(source)
      if verifyEnd, source.provider == .direct, media.url.pathExtension.lowercased() == "m3u8",
        try await resolver.ended(at: media.url) {
        guard version == generation, !Task.isCancelled else { return }
        streamEnded(); return
      }
      let preferred = variants.first { $0.id == qualityID }
      let starting = self.media == nil
      var choices = media.variants
      try Task.checkCancellation()
      guard version == generation else { return }
      if choices == nil, highestQuality || (force && qualityID != nil) {
        choices = try await resolver.variants(at: media.url)
        guard version == generation, !Task.isCancelled else { return }
      }
      if force, source.provider == .youtube,
        PlaybackStatus.useMasterOnRetry(preferred, master: media.url, attempt: failures) {
        qualityID = nil
        settingsError = "The selected resolution kept failing. Switched to Auto."
      } else if force, let preferred, let primary = choices, media.additionalQualities != nil,
        !primary.contains(where: { $0.id == preferred.id }) {
        do {
          media = try await media.expanded(with: primary)
          choices = media.variants
        } catch {
          guard version == generation, !Task.isCancelled else { return }
          settingsError = "Couldn’t restore the selected resolution."
        }
        guard version == generation, !Task.isCancelled else { return }
      }
      if let choices { variants = choices }
      self.media = media
      var edgeURL: URL?
      var variant: HLSVariant?
      if highestQuality, !force || starting {
        variant = variants.first
        qualityID = variant?.id
      }
      if force, qualityID != nil {
        variant = variants.first { $0.id == qualityID }
          ?? preferred.flatMap { requested in variants.first {
            $0.width == requested.width && $0.height == requested.height
              && $0.frameRate.rounded() == requested.frameRate.rounded() && $0.externalMedia == requested.externalMedia
          } }
        qualityID = variant?.id
        if let edge, let variant,
          let verified = try? await resolver.verifiedEdge(edge, variant: variant)
        {
          edgeURL = verified
        } else if edge != nil {
          edge = nil
          settingsError = "That edge is unavailable. Using the provider’s default server."
        }
        guard version == generation, !Task.isCancelled else { return }
      }
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
      try AVAudioSession.sharedInstance().setActive(true)
      var gateway: PlaylistGateway?
      if source.provider == .twitch || source.provider == .kick,
        HLSLowLatency.enabled(for: source.provider) || (source.provider == .twitch && UserDefaults.standard.bool(forKey: "twitchAdBlocking")) {
        gateway = try await PlaylistGateway.start(source: source, variants: variants, resolver: resolver)
        guard version == generation, !Task.isCancelled else { gateway?.stop(); return }
      }
      let remoteURL = Self.playbackURL(master: media.url, variant: variant, edgeURL: edgeURL)
      let playbackURL: URL
      if let variant, variant.liveAudio != nil {
        let live = try await liveStream(variant, source: source)
        gateway = live.gateway
        playbackURL = live.url
      } else {
        playbackURL = await gateway?.url(for: remoteURL) ?? remoteURL
      }
      guard version == generation, !Task.isCancelled else { gateway?.stop(); return }
      installHLS(playbackURL, variant: variant)
      installed = true
      playlistGateway?.stop()
      playlistGateway = gateway
      if commands.isEmpty { configureRemoteCommands() }
      status = wantsPlayback ? .buffering : .paused
      stall?.cancel()
      stall = nil
      // Discovery during recovery must not immediately reselect the failed stream.
      let upgrade = highestQuality && !(force && failures > 0 && source.provider == .youtube && !starting)
      if choices == nil || (media.additionalQualities != nil && (upgrade || qualityInfoVisible)) {
        discover(media, version: version, upgrade: upgrade)
      }
      updateTime()
    } catch is CancellationError { if version == generation { status = .paused } }
    catch PlaybackFailure.offline {
      guard version == generation, !Task.isCancelled else { return }
      streamEnded()
    } catch {
      guard version == generation else { return }
      guard !Task.isCancelled else { status = .paused; return }
      if PlaybackStatus.recoverable(error) {
        status = .unavailable(error.localizedDescription)
        recoverFailure(verifyEnd: verifyEnd)
      } else { status = .failed(error.localizedDescription); hls?.pause(); stopNetworkMonitor() }
    }
  }
  static func playbackURL(master: URL, variant: HLSVariant?, edgeURL: URL?) -> URL {
    edgeURL ?? variant?.playbackURL(master: master) ?? master
  }

  private func liveStream(_ variant: HLSVariant, source: StreamSource) async throws -> (gateway: PlaylistGateway, url: URL) {
    let manifest = try await resolver.liveManifest(for: variant)
    try Task.checkCancellation()
    let gateway = try await PlaylistGateway.start(source: source, variants: [], resolver: resolver)
    return (gateway, await gateway.publishDASH(manifest))
  }

  private func installHLS(_ url: URL, variant: HLSVariant?) {
    guard let provider = source?.provider else { return }
    if let hls {
      hls.replace(url: url, variant: variant, headers: media?.headers ?? [:], provider: provider, playing: wantsPlayback)
      return
    }
    hls = HLSPlayback(url: url, variant: variant, headers: media?.headers ?? [:], provider: provider, playing: wantsPlayback) {
      [weak self] in
      self?.updateTime()
    }
    hls?.start()
  }

  private func discover(_ media: PlaybackMedia, version: Int, upgrade: Bool = false) {
    discovering = true
    let change = selectionVersion
    discovery = Task { [weak self] in
      guard let self else { return }
      do {
        let choices: [HLSVariant]
        if let primary = media.variants { choices = primary }
        else { choices = try await resolver.variants(at: media.url) }
        guard generation == version, !Task.isCancelled else { return }
        variants = choices
        let expanded = try await media.expanded(with: choices)
        guard generation == version, !Task.isCancelled else { return }
        self.media = expanded
        variants = expanded.variants ?? choices
        if upgrade, change == selectionVersion { selectPreferredQuality() }
      } catch {
        guard generation == version, !Task.isCancelled else { return }
        settingsError = "Couldn’t load resolutions."
      }
      discovering = false
    }
  }

  func configure(automatic: Bool, target: Double, highest: Bool, showBitrate: Bool = false) {
    let changedQuality = highest && !highestQuality
    automaticCatchUp = automatic
    targetBuffer = target.isFinite ? min(20, max(0, target)) : 3
    highestQuality = highest
    reportsBitrate = showBitrate
    if !showBitrate { clearBitrate() }
    nextBitrateCheck = 0
    nextBufferCheck = 0
    if changedQuality {
      if let media, media.additionalQualities != nil, !discovering { discover(media, version: generation, upgrade: true) }
      else { selectPreferredQuality() }
    }
    updateTime()
  }

  func setInformationVisible(_ visible: Bool) {
    guard informationVisible != visible else { return }
    informationVisible = visible
    nextBitrateCheck = 0
    if !visible { clearBitrate() }
    else { updateTime() }
  }

  func setQualityInfoVisible(_ visible: Bool) {
    qualityInfoVisible = visible
    if visible, !loading, !discovering, let media, media.additionalQualities != nil {
      discover(media, version: generation)
    }
    if visible { updateTime() }
  }

  private func selectPreferredQuality() {
    guard highestQuality, let best = variants.first, !loading, !switching else { return }
    chooseQuality(best.id, edge: edge)
  }

  private func adjustAutomaticCatchUp() {
    guard automaticCatchUp, wantsPlayback, playing, !loading, !switching,
      !catchingUp, error == nil, hls?.error == nil
    else {
      setAutomaticCatchUp(false)
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    guard now >= nextBufferCheck else { return }
    nextBufferCheck = now + 1
    if automaticallyCatchingUp {
      if buffered <= targetBuffer { setAutomaticCatchUp(false) }
    } else if buffered > targetBuffer + 1 {
      setAutomaticCatchUp(true)
    }
  }

  private func setAutomaticCatchUp(_ active: Bool) {
    guard automaticallyCatchingUp != active else { return }
    automaticallyCatchingUp = active
    let rate: Float = active ? 2 : 1
    hls?.setRate(rate)
    if playing { playbackRate = rate }
  }

  func retryChoices() {
    guard let media else { return }
    discovery?.cancel()
    settingsError = nil
    discover(media, version: generation)
  }

  func chooseQuality(_ id: String?, edge requestedEdge: AngelEdge? = nil) {
    guard !loading, let media, let source else { return }
    guard id != qualityID || requestedEdge != edge else { return }
    let variant = variants.first { $0.id == id }
    guard id == nil || variant != nil else { return }
    cancelRetry()
    endCatchUp()
    setAutomaticCatchUp(false)
    selection?.cancel()
    selectionVersion += 1
    let change = selectionVersion
    let version = generation
    switching = true
    clearBitrate()
    nextBitrateCheck = 0
    settingsError = nil
    selection = Task { [weak self] in
      guard let self else { return }
      do {
        var edgeURL: URL?
        if let requestedEdge, let variant {
          edgeURL = try await resolver.verifiedEdge(requestedEdge, variant: variant)
        }
        guard generation == version, selectionVersion == change, !Task.isCancelled else { return }
        let remoteURL = Self.playbackURL(master: media.url, variant: variant, edgeURL: edgeURL)
        let playbackURL: URL
        if source.provider == .youtube {
          var next: PlaylistGateway?
          if let variant, variant.liveAudio != nil {
            let live = try await liveStream(variant, source: source)
            next = live.gateway
            playbackURL = live.url
          } else { playbackURL = remoteURL }
          guard generation == version, selectionVersion == change, !Task.isCancelled else { next?.stop(); return }
          playlistGateway?.stop()
          playlistGateway = next
        } else {
          playbackURL = await playlistGateway?.url(for: remoteURL) ?? remoteURL
        }
        guard generation == version, selectionVersion == change, !Task.isCancelled else { return }
        installHLS(playbackURL, variant: variant)
        qualityID = id
        edge = requestedEdge
        failures = 0
        stall?.cancel()
        stall = nil
        if wantsPlayback { hls?.play() }
      } catch {
        guard generation == version, selectionVersion == change, !Task.isCancelled else { return }
        settingsError = variant?.liveAudio == nil
          ? "That server didn’t return playable media. Your current stream was kept."
          : "Couldn’t open both audio and video for that resolution. Your current stream was kept."
      }
      switching = false
      updateTime()
    }
  }

  func chooseEdge(_ edge: AngelEdge?) {
    if edge == nil {
      chooseQuality(qualityID)
      return
    }
    let variant = variants.first { $0.id == qualityID } ?? variants.first { !$0.externalMedia }
    guard let variant else { return }
    chooseQuality(variant.id, edge: edge)
  }

  func reload(resume: Bool = false) {
    guard let source else { return }
    if resume { wantsPlayback = true }
    failures = 0
    cancelRetry()
    let attempt = retryVersion
    retry = Task { [weak self] in
      defer { if let self, self.retryVersion == attempt { self.retry = nil } }
      guard let self else { return }
      await load(source, force: true)
      resumeRecovery(after: attempt)
    }
  }
  func toggle() {
    endCatchUp()
    wantsPlayback = !(playing || buffering)
    setPlayback(wantsPlayback)
    updateTime()
  }
  func stop() {
    stopNetworkMonitor()
    endCatchUp()
    setAutomaticCatchUp(false)
    generation += 1
    selectionVersion += 1
    discovery?.cancel()
    selection?.cancel()
    discovery = nil
    selection = nil
    discovering = false
    switching = false
    cancelRetry()
    stall?.cancel()
    stall = nil
    commands.removeAll()
    hls?.stop()
    hls = nil
    playlistGateway?.stop()
    playlistGateway = nil
    source = nil
    media = nil
    variants = []
    qualityID = nil
    edge = nil
    status = .stopped
    waitingForAds = false
    playbackRate = 0
    videoSize = .zero
    clearBitrate()
    buffered = 0
    settingsError = nil
    title = ""
    wantsPlayback = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    nowPlayingState = nil
  }
  private func cancelRetry() {
    retryVersion += 1
    retry?.cancel()
    retry = nil
  }

  private func streamEnded() {
    stopNetworkMonitor()
    status = .ended
    clearBitrate()
    wantsPlayback = false
    endCatchUp()
    setAutomaticCatchUp(false)
    hls?.pause()
    cancelRetry()
    stall?.cancel()
    stall = nil
    playbackRate = 0
    updateNowPlaying()
  }

  private func recoverFailure(verifyEnd: Bool = false) {
    guard retry == nil, !loading, !switching, wantsPlayback, !Task.isCancelled else { return }
    healthySince = nil
    if waitingForAds, let gateway = playlistGateway, let source, let media {
      let version = generation
      retryVersion += 1
      let attempt = retryVersion
      retry = Task { [weak self] in
        defer { if let self, self.retryVersion == attempt { self.retry = nil } }
        let clean = await gateway.waitForClean()
        guard let self, generation == version, !Task.isCancelled else { return }
        if clean {
          let variant = variants.first { $0.id == self.qualityID }
          let url = await gateway.url(for: Self.playbackURL(master: media.url, variant: variant, edgeURL: nil))
          guard generation == version, !Task.isCancelled else { return }
          installHLS(url, variant: variant)
        } else { await load(source, force: true) }
        resumeRecovery(after: attempt)
      }
      return
    }
    guard PlaybackStatus.retryDelay(attempt: failures) != nil, let source else {
      status = .unavailable("Video playback is temporarily unavailable after refreshing its source. Retry to reconnect.")
      clearBitrate()
      hls?.pause()
      return
    }
    status = .recovering
    retryVersion += 1
    let attempt = retryVersion
    retry = Task { [weak self] in
      defer { if let self, self.retryVersion == attempt { self.retry = nil } }
      guard let self else { return }
      while let delay = PlaybackStatus.retryDelay(attempt: failures) {
        failures += 1
        status = .recovering
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard retryVersion == attempt, self.source == source, wantsPlayback, !Task.isCancelled else { return }
        await load(source, force: true, verifyEnd: verifyEnd)
        guard retryVersion == attempt, !Task.isCancelled else { return }
        if case .unavailable = status { continue }
        guard status.error == nil else { return }
        if pipelineFailed { continue }
        return
      }
      if status.error == nil { status = .unavailable("Video playback is temporarily unavailable after refreshing its source. Retry to reconnect.") }
      clearBitrate()
      hls?.pause()
    }
  }
  private func resumeRecovery(after attempt: Int) {
    guard retryVersion == attempt, !Task.isCancelled else { return }
    if case .unavailable = status { retry = nil; recoverFailure() }
    else if status.error == nil, pipelineFailed { retry = nil; recoverFailure(verifyEnd: true) }
  }
  private func updateTime() {
    guard status.error == nil else { return }
    let waiting = playlistGateway?.waiting ?? false
    if waitingForAds != waiting { waitingForAds = waiting }
    if let hls {
      let engine = hls.engine
      if pipelineFailed {
        recoverFailure(verifyEnd: true)
        return
      }
      if !loading, retry == nil {
        let next: PlaybackStatus = !wantsPlayback ? .paused : engine.loadState != .playable ? .buffering : engine.isPlaying ? .playing : .paused
        if status != next { status = next }
      }
      if playing {
        if healthySince == nil { healthySince = Date() }
        if failures > 0, let healthySince, Date().timeIntervalSince(healthySince) >= 30 { failures = 0 }
      } else if healthySince != nil { healthySince = nil }
      if qualityInfoVisible || catchingUp || automaticCatchUp {
        let available = max(0, engine.playableTime - engine.currentPlaybackTime)
        if buffered != available { buffered = available }
      }
      if catchingUp, wantsPlayback {
        hls.setRate(buffered > (engine.playbackRate > 1 ? 0.5 : 1) ? 2 : 1)
      }
      let rate = playing ? engine.playbackRate : 0
      if playbackRate != rate { playbackRate = rate }
      let size = engine.naturalSize
      if videoSize != size { videoSize = size }
      if informationVisible, reportsBitrate, !loading, !switching, engine.isReadyToPlay,
        ProcessInfo.processInfo.systemUptime >= nextBitrateCheck {
        nextBitrateCheck = ProcessInfo.processInfo.systemUptime + 1
        // KSPlayer already divides compressed video packet bytes by media time.
        // This excludes audio/container bytes and is not download throughput.
        let value = StreamBitrate(Int64(engine.dynamicInfo?.videoBitrate ?? 0))
        if bitrate != value { bitrate = value }
      }
      if let controller = engine.pipController, controller.delegate !== self {
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
      }
    } else { return }
    if buffering && wantsPlayback && !loading && !catchingUp && !waitingForAds && hls?.error == nil {
      scheduleRecovery()
    } else if stall != nil {
      stall?.cancel()
      stall = nil
    }
    adjustAutomaticCatchUp()
    updateNowPlaying()
  }

  private func clearBitrate() {
    bitrate = nil
  }

  private func updateNowPlaying() {
    let state = NowPlayingState(title: title, rate: playbackRate)
    guard nowPlayingState != state else { return }
    nowPlayingState = state
    let info: [String: Any] = [
      MPMediaItemPropertyTitle: title,
      MPNowPlayingInfoPropertyPlaybackRate: Double(playbackRate),
      MPNowPlayingInfoPropertyIsLiveStream: true,
    ]
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }
  func beginCatchUp() {
    updateTime()
    guard wantsPlayback, !catchingUp,
      hls?.engine.isReadyToPlay == true
    else { return }
    setAutomaticCatchUp(false)
    previousDefaultRate = hls?.engine.playbackRate ?? 1
    catchingUp = true
    hls?.play()
  }

  func endCatchUp() {
    guard catchingUp else { return }
    catchingUp = false
    hls?.setRate(previousDefaultRate)
    updateTime()
  }

  private func setPlayback(_ active: Bool) {
    if active { monitorNetwork(); status = .buffering; hls?.play() }
    else {
      stopNetworkMonitor()
      cancelRetry(); stall?.cancel(); stall = nil
      status = .paused
      hls?.pause()
    }
  }

  private func monitorNetwork() {
    guard network == nil else { return }
    networkVersion += 1
    let version = networkVersion
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      let available = path.status == .satisfied
      Task { @MainActor [weak self] in
        guard let self, networkVersion == version else { return }
        let restored = connectivity.update(available: available)
        if restored, wantsPlayback, case .unavailable = status {
          failures = 0
          recoverFailure(verifyEnd: true)
        }
      }
    }
    network = monitor
    monitor.start(queue: DispatchQueue(label: "Streamstiny.PlaybackNetwork"))
  }
  private func stopNetworkMonitor() {
    networkVersion += 1
    network?.cancel(); network = nil
    connectivity = PlaybackConnectivity()
  }

  private func scheduleRecovery() {
    guard !waitingForAds, retry == nil, stall == nil
    else { return }
    let version = generation
    stall = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(12)) } catch { return }
      guard let self, generation == version, wantsPlayback, !catchingUp, buffering
      else { return }
      // Return an unresponsive manual edge to the provider route before refreshing its grant.
      edge = nil
      stall = nil
      recoverFailure(verifyEnd: true)
    }
  }

  private func configureRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    for (command, active) in [(center.playCommand, true), (center.pauseCommand, false)] {
      commands.append(PlaybackCommandTarget(command: command, token: command.addTarget { [weak self] _ in
        Task { @MainActor in
          self?.endCatchUp()
          self?.wantsPlayback = active
          self?.setPlayback(active)
        }
        return .success
      }))
    }
    center.changePlaybackPositionCommand.isEnabled = false
  }
}

private final class PlaybackCommandTarget {
  let command: MPRemoteCommand
  let token: Any
  init(command: MPRemoteCommand, token: Any) {
    self.command = command
    self.token = token
  }
  deinit { command.removeTarget(token) }
}

struct PlayerView: View {
  let source: StreamSource
  var blocked: String? = nil
  let chatGesturesEnabled: Bool
  let playback: NativePlayback
  let controls: PlaybackControls
  let library: StreamLibrary
  var gesturesBlocked = false
  let addStream: () -> Void
  let toggleChat: () -> Void
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(HLSLowLatency.preferenceKey) private var lowLatency = false
  @AppStorage("automaticCatchUp") private var automaticCatchUp = false
  @AppStorage("targetBuffer") private var targetBuffer = 3.0
  @AppStorage("highestQuality") private var highestQuality = false
  @AppStorage("showBitrate") private var showBitrate = false
  @AppStorage(PlaybackTapTiming.preferenceKey) private var tapDelayMS = PlaybackTapTiming.defaultDelayMS

  private var videoContent: some View {
    ZStack {
      NativeVideoLayer(
        playback: playback, sourceID: source.id,
        tapDelayMS: tapDelayMS, gesturesEnabled: gesturesEnabled,
        tap: { count in
          controls.tap(count: count, doubleTapEnabled: chatGesturesEnabled, toggleChat: toggleChat)
        },
        hold: { active in
          if active { playback.beginCatchUp() } else { playback.endCatchUp() }
        }, toggleChatOnSwipe: chatGesturesEnabled ? toggleChat : nil
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      if playback.playbackRate > 1,
        playback.catchingUp || (playback.automaticallyCatchingUp && controls.visible) {
        Text(speedLabel).font(.headline.monospacedDigit()).padding(10)
          .background(.black.opacity(0.65), in: Capsule()).foregroundStyle(.white)
          .offset(y: playback.catchingUp ? 0 : 56)
          .accessibilityLabel("Playback speed: " + speedLabel).allowsHitTesting(false)
      }
      if playback.loading || playback.buffering {
        ProgressView().tint(.white).allowsHitTesting(false)
      }
      if playback.waitingForAds {
        Text("Blocking ads").font(.caption2)
          .padding(.horizontal, 8).padding(.vertical, 4)
          .background(.black.opacity(0.65), in: Capsule()).foregroundStyle(.white).allowsHitTesting(false)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .padding(.leading, 8).padding(.top, controls.visible ? 60 : 8)
      }
      if let message = blocked ?? playback.error {
        VStack(spacing: 12) {
          Image(systemName: "play.slash").font(.title)
          Text(message).font(.callout).multilineTextAlignment(.center).allowsHitTesting(false)
          if blocked == nil { Button("Retry") { playback.reload(resume: true) }.buttonStyle(.bordered) }
        }.padding().foregroundStyle(.white)
      }
      if controls.visible { playerControls.transition(.opacity) }
    }
    .animation(.easeOut(duration: 0.12), value: controls.visible)
    .background(.black)
  }

  var body: some View {
    videoContent
    .task(id: source.id + (blocked ?? "")) {
      configurePlayback()
      if blocked == nil { await playback.load(source) } else { playback.stop() }
    }
    .onChange(of: lowLatency) { _, _ in
      if blocked == nil, HLSLowLatency.supports(source.provider) { playback.reload() }
    }
    .onChange(of: automaticCatchUp) { _, _ in configurePlayback() }
    .onChange(of: targetBuffer) { _, _ in configurePlayback() }
    .onChange(of: highestQuality) { _, _ in configurePlayback() }
    .onChange(of: showBitrate) { _, _ in configurePlayback() }
    .onChange(of: statisticsVisible, initial: true) { _, visible in playback.setInformationVisible(visible) }
    .onReceive(NotificationCenter.default.publisher(for: .twitchAccountChanged)) { _ in
      if source.provider == .twitch { playback.reload() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        if controls.visible { controls.show() }
      } else {
        playback.endCatchUp()
        controls.cancel()
      }
    }
    .onDisappear {
      playback.setInformationVisible(false)
      playback.endCatchUp()
      controls.cancel()
      if scenePhase == .active, !playback.pipActive { playback.stop() }
    }
  }

  private func configurePlayback() {
    playback.configure(
      automatic: automaticCatchUp, target: targetBuffer, highest: highestQuality, showBitrate: showBitrate)
  }

  private var gesturesEnabled: Bool {
    !gesturesBlocked && !controls.settingsPresented && !controls.menuPresented && scenePhase == .active
  }

  private var statisticsVisible: Bool { controls.visible && scenePhase == .active }

  private var speedLabel: String {
    playback.playbackRate.formatted(.number.precision(.fractionLength(0...1))) + "×"
  }

  private var playerControls: some View {
    @Bindable var controls = controls
    return ZStack {
      Color.black.opacity(0.2).allowsHitTesting(false)
      HStack {
        StreamMenu(library: library, controls: controls, addStream: addStream)
          .frame(width: 44, height: 44)
        Spacer()
        if statisticsVisible { StreamStatistics(playback: playback, source: source, library: library) }
        Button {
          controls.settingsPresented = true
        } label: {
          Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
        }.accessibilityLabel("Stream quality")
          .popover(isPresented: $controls.settingsPresented) {
            PlaybackSettings(playback: playback)
              .presentationCompactAdaptation(.popover)
          }
      }.padding(8).frame(maxHeight: .infinity, alignment: .top)
      if blocked == nil, playback.error == nil {
        Button {
          playback.toggle()
          controls.show()
        } label: {
          Image(systemName: playback.playing || playback.buffering ? "pause.fill" : "play.fill")
            .font(.title).frame(width: 52, height: 52)
        }.accessibilityLabel(playback.playing || playback.buffering ? "Pause" : "Play")
          .opacity(playback.catchingUp ? 0 : 1).allowsHitTesting(!playback.catchingUp)
      }
    }.foregroundStyle(.white).tint(.white)
  }
}

// Keep changing statistics scoped to this small view, outside the video surface.
struct StreamStatistics: View {
  let playback: NativePlayback
  let source: StreamSource
  let library: StreamLibrary
  @AppStorage("showViewers") private var showViewers = false
  @AppStorage("showDGGViewers") private var showDGGViewers = false
  @AppStorage("showBitrate") private var showBitrate = false

  var body: some View {
    HStack {
      if showDGGViewers, let count = library.dggViewerCount(for: source) {
        Label("DGG " + count.formatted(), systemImage: "person.2")
          .accessibilityLabel("\(count) watching through Destiny.gg")
      }
      if showViewers, let count = library.viewerCount(for: source) {
        Label(count.formatted(), systemImage: "eye")
          .accessibilityLabel("\(count) overall stream viewers")
      }
      if showBitrate {
        Label(playback.bitrate.map { "≈ " + $0.label } ?? "— kbps", systemImage: "waveform.path")
          .accessibilityLabel("Estimated video bitrate: " + (playback.bitrate?.label ?? "Unavailable"))
          .accessibilityIdentifier("streamBitrate")
      }
    }
    .font(.caption.monospacedDigit())
    .lineLimit(1).minimumScaleFactor(0.8)
    .accessibilityElement(children: .contain)
  }
}

struct PlaybackSettings: View {
  let playback: NativePlayback
  @Environment(\.dismiss) private var dismiss

  private var menuHeight: CGFloat {
    let rows = max(1, playback.variants.count + playback.unavailableHeights.count) + (playback.supportsEdges ? 1 : 0)
    return min(364, 156 + CGFloat(rows) * 44)
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView {
        VStack(spacing: 0) {
          qualityRow("Automatic", id: nil)
          if !playback.discovering {
            ForEach(playback.unavailableHeights, id: \.self) { height in
              Text("\(String(height))p · Unavailable natively")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
          }
          ForEach(playback.variants) { variant in
            qualityRow(variant.label + (variant.externalMedia ? " · limit" : ""), id: variant.id)
          }
          if playback.discovering { ProgressView("Loading qualities…") }
          else if playback.variants.isEmpty { Text("No selectable qualities").foregroundStyle(.secondary) }
          if playback.switching { ProgressView("Applying resolution…") }
          if let message = playback.settingsError {
            Text(message).foregroundStyle(.secondary)
            Button("Retry qualities") { playback.retryChoices() }.frame(minHeight: 44)
          }
          if playback.supportsEdges {
            PlaybackServerSettings(playback: playback)
          }
          VStack(spacing: 4) { PlaybackQualityInfo(playback: playback) }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).padding(.vertical, 10)
        }
      }
      .scrollBounceBehavior(.basedOnSize)
      Button {
        dismiss()
        playback.reload()
      } label: {
        Label("Reload", systemImage: "arrow.clockwise")
          .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
          .contentShape(Rectangle())
      }
    }
    .padding(.horizontal, 16)
    .frame(width: 264)
    .frame(idealHeight: menuHeight)
    .buttonStyle(.plain)
    .foregroundStyle(.primary)
    .tint(.primary)
  }

  private func qualityRow(_ title: String, id: String?) -> some View {
    Button {
      playback.chooseQuality(id)
      dismiss()
    } label: {
      PlaybackSettingsRow(title: title, selected: playback.qualityID == id)
        .frame(minHeight: 44).contentShape(Rectangle())
    }.disabled(playback.switching || playback.loading)
  }
}

private struct PlaybackQualityInfo: View {
  let playback: NativePlayback
  var body: some View {
    // Buffer changes should only invalidate this status, not the quality list.
    if !playback.resolution.isEmpty { LabeledContent("Playing", value: playback.resolution) }
    LabeledContent("Buffered", value: playback.buffered.formatted(.number.precision(.fractionLength(1))) + " s")
      .onAppear { playback.setQualityInfoVisible(true) }
      .onDisappear { playback.setQualityInfoVisible(false) }
  }
}

private struct PlaybackServerSettings: View {
  let playback: NativePlayback
  var body: some View {
    Menu {
      Button { playback.chooseEdge(nil) } label: {
        PlaybackSettingsRow(title: "Provider default", selected: playback.edge == nil)
      }
      ForEach(AngelEdge.allCases) { edge in
        Button { playback.chooseEdge(edge) } label: {
          PlaybackSettingsRow(title: edge.name, selected: playback.edge == edge)
        }
      }
    } label: {
      Label("AngelThump server", systemImage: "network")
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }.disabled(playback.switching || playback.loading)
  }
}

private struct PlaybackSettingsRow: View {
  let title: String
  let selected: Bool
  var body: some View {
    HStack {
      Text(title)
      Spacer()
      if selected { Image(systemName: "checkmark") }
    }.foregroundStyle(.primary)
  }
}

private struct NativeVideoLayer: UIViewRepresentable {
  let playback: NativePlayback
  let sourceID: String
  let tapDelayMS: Int
  let gesturesEnabled: Bool
  let tap: (Int) -> Void
  let hold: (Bool) -> Void
  let toggleChatOnSwipe: (() -> Void)?
  func makeCoordinator() -> NativePlayback { playback }
  func makeUIView(context: Context) -> VideoSurface {
    let view = VideoSurface()
    view.isAccessibilityElement = true
    view.accessibilityLabel = "Video"
    view.accessibilityIdentifier = "video"
    view.accessibilityTraits = .button
    configure(view)
    return view
  }
  func updateUIView(_ view: VideoSurface, context: Context) {
    configure(view)
  }
  private func configure(_ view: VideoSurface) {
    let engine = playback.hls?.engine
    view.setRenderingView(engine?.view, sourceID: sourceID, videoSize: engine?.naturalSize ?? .zero)
    view.tap = tap
    view.hold = hold
    view.toggleChatOnSwipe = toggleChatOnSwipe
    view.configureGestures(delayMS: tapDelayMS, enabled: gesturesEnabled)
    view.configureAccessibility(resolution: playback.resolution, chatEnabled: toggleChatOnSwipe != nil)
  }
  static func dismantleUIView(_ view: VideoSurface, coordinator: NativePlayback) {
    view.cancelHold()
    view.cancelTap()
    view.hold = nil
    view.tap = nil
    view.toggleChatOnSwipe = nil
    guard !coordinator.pipActive, UIApplication.shared.applicationState == .active else { return }
    view.setRenderingView(nil)
  }
}

final class VideoSurface: UIView, UIGestureRecognizerDelegate {
  var tap: ((Int) -> Void)?
  var hold: ((Bool) -> Void)?
  var toggleChatOnSwipe: (() -> Void)?
  private var tapDelayMS = PlaybackTapTiming.defaultDelayMS
  private var gesturesEnabled = true
  private var singleTap: Task<Void, Never>?
  private var holding = false
  private var panPurpose: VideoPanPurpose?
  private let pinch = UIPinchGestureRecognizer()
  private var lastPinchPoint: CGPoint?
  private let picture = UIView()
  private weak var renderingView: UIView?
  private var sourceID: String?
  private var videoSize = CGSize.zero
  private var zoom = VideoZoom()
  private var resolution = ""
  private var chatEnabled: Bool?

  override init(frame: CGRect) {
    super.init(frame: frame)
    clipsToBounds = true
    isMultipleTouchEnabled = true
    // Never transform the KSPlayer view itself (also used for PiP), the
    // controls, or the gesture coordinate space.
    picture.frame = bounds
    picture.isUserInteractionEnabled = false
    addSubview(picture)

    let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
    press.minimumPressDuration = 0.35
    pinch.addTarget(self, action: #selector(pinched(_:)))
    let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
    pan.maximumNumberOfTouches = 1
    pan.delegate = self
    addGestureRecognizer(press)
    addGestureRecognizer(pinch)
    addGestureRecognizer(pan)

    let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
    let double = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
    double.numberOfTapsRequired = 2
    for tap in [single, double] {
      tap.delegate = self
      addGestureRecognizer(tap)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func setRenderingView(_ view: UIView?, sourceID: String? = nil, videoSize: CGSize = .zero) {
    // A stream switch can reuse the same decoder and rendering view.
    if self.sourceID != sourceID {
      cancelTap()
      panPurpose = nil
      lastPinchPoint = nil
    }
    if self.sourceID != sourceID || renderingView !== view {
      self.sourceID = sourceID
      zoom = VideoZoom()
      picture.transform = .identity
    }
    if self.videoSize != videoSize {
      self.videoSize = videoSize
      setNeedsLayout()
    }
    guard renderingView !== view else { return }
    if renderingView?.superview === picture { renderingView?.removeFromSuperview() }
    renderingView = view
    guard let view else { return }
    view.frame = picture.bounds
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.isUserInteractionEnabled = false
    picture.addSubview(view)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    picture.bounds = CGRect(origin: .zero, size: bounds.size)
    picture.center = CGPoint(x: bounds.midX, y: bounds.midY)
    updateZoom() // Re-clamp when rotating or opening the chat panel.
  }

  private func updateZoom(by factor: CGFloat = 1, around focus: CGPoint = .zero, translation: CGPoint = .zero) {
    guard renderingView != nil else { return }
    zoom.update(by: factor, around: focus, translation: translation, viewport: bounds.size, video: videoSize)
    picture.transform = CGAffineTransform(
      a: zoom.scale, b: 0, c: 0, d: zoom.scale, tx: zoom.offset.x, ty: zoom.offset.y)
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    if (gestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired == 1 {
      // Cancel the extra delay before a new contact turns into a swipe, pinch or hold.
      cancelTap()
    }
    return true
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
    shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
    guard let tap = gestureRecognizer as? UITapGestureRecognizer, tap.view === self,
      otherGestureRecognizer.view === self else { return false }
    if let otherTap = otherGestureRecognizer as? UITapGestureRecognizer {
      // Give a double tap priority even if the app adds no extra delay.
      return tap.numberOfTapsRequired == 1 && otherTap.numberOfTapsRequired == 2
    }
    return otherGestureRecognizer is UIPanGestureRecognizer
      || otherGestureRecognizer is UIPinchGestureRecognizer
      || otherGestureRecognizer is UILongPressGestureRecognizer
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
    // Let a pinch take over even if one finger has already started a swipe.
    gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer === pinch
  }

  @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
    guard gesturesEnabled, recognizer.state == .began || recognizer.state == .changed else {
      lastPinchPoint = nil
      return
    }
    if recognizer.state == .began { cancelTap() }
    panPurpose = nil
    guard recognizer.numberOfTouches >= 2 else {
      lastPinchPoint = nil
      recognizer.scale = 1
      return
    }
    let point = recognizer.location(in: self)
    // Keep adjusting the framed area by moving both fingers during a pinch,
    // where a one-finger landscape gesture is instead reserved for chat.
    let anchor = lastPinchPoint ?? point
    updateZoom(by: recognizer.scale,
      around: CGPoint(x: anchor.x - bounds.midX, y: anchor.y - bounds.midY),
      translation: CGPoint(x: point.x - anchor.x, y: point.y - anchor.y))
    lastPinchPoint = point
    recognizer.scale = 1
  }

  @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
    let state = recognizer.state
    if state == .began {
      cancelTap()
      panPurpose = gesturesEnabled
        ? VideoPanPurpose.started(chatSwipeEnabled: toggleChatOnSwipe != nil, zoomScale: zoom.scale) : nil
    }
    if pinch.numberOfTouches > 1 || pinch.state == .began || pinch.state == .changed {
      panPurpose = nil
      return
    }
    defer {
      if state == .ended || state == .cancelled || state == .failed { panPurpose = nil }
    }
    guard gesturesEnabled, state == .began || state == .changed || state == .ended else { return }
    switch panPurpose {
    case .movePicture:
      updateZoom(translation: recognizer.translation(in: self))
      recognizer.setTranslation(.zero, in: self)
    case .toggleChat:
      // UIKit has already recognized a one-finger pan. No direction,
      // location, velocity or extra distance threshold is imposed.
      if state == .ended { toggleChatOnSwipe?() }
    case nil:
      break
    }
  }

  @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
    guard gesturesEnabled, window != nil, !holding, recognizer.state == .recognized else { return }
    cancelTap()
    if recognizer.numberOfTapsRequired == 2 {
      tap?(2)
      return
    }
    guard let delay = PlaybackTapTiming.extraDelay(tapDelayMS) else {
      tap?(1)
      return
    }
    singleTap = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled, let self else { return }
      singleTap = nil
      guard gesturesEnabled, window != nil, !holding else { return }
      tap?(1)
    }
  }

  func configureGestures(delayMS: Int, enabled: Bool) {
    let delay = PlaybackTapTiming.normalized(delayMS)
    if tapDelayMS != delay || gesturesEnabled != enabled {
      cancelTap()
      panPurpose = nil
      lastPinchPoint = nil
    }
    tapDelayMS = delay
    gesturesEnabled = enabled
  }

  func cancelTap() {
    singleTap?.cancel()
    singleTap = nil
  }

  @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
    switch recognizer.state {
    case .began:
      guard gesturesEnabled else { return }
      cancelTap()
      holding = true
      hold?(true)
    case .ended, .cancelled, .failed:
      cancelHold()
    default: break
    }
  }

  func cancelHold() {
    guard holding else { return }
    holding = false
    hold?(false)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      cancelHold()
      cancelTap()
      panPurpose = nil
      lastPinchPoint = nil
    }
  }

  func configureAccessibility(resolution: String, chatEnabled: Bool) {
    self.resolution = resolution
    guard self.chatEnabled != chatEnabled else { return }
    self.chatEnabled = chatEnabled
    cancelTap()
    panPurpose = nil
    accessibilityHint = "Show or hide playback controls. Hold to catch up at 2 times speed."
    var actions = [UIAccessibilityCustomAction]()
    if chatEnabled {
      actions.append(UIAccessibilityCustomAction(name: "Toggle chat") { [weak self] _ in
        guard let self, gesturesEnabled, let tap else { return false }
        cancelTap()
        tap(2)
        return true
      })
    }
    for (name, factor) in [("Zoom in", CGFloat(2)), ("Zoom out", CGFloat(0.5))] {
      actions.append(UIAccessibilityCustomAction(name: name) { [weak self] _ in
        guard let self, gesturesEnabled else { return false }
        cancelTap()
        let previous = zoom.scale
        updateZoom(by: factor)
        return previous != zoom.scale
      })
    }
    accessibilityCustomActions = actions
  }

  override var accessibilityValue: String? {
    get {
      let size = resolution.isEmpty ? nil : resolution
      guard zoom.scale > 1 else { return size }
      return [size, "\(Int((zoom.scale * 100).rounded()))% zoom"].compactMap { $0 }.joined(separator: ", ")
    }
    set { super.accessibilityValue = newValue }
  }

  override func accessibilityActivate() -> Bool {
    guard gesturesEnabled, let tap else { return false }
    cancelTap()
    tap(1)
    return true
  }
}
