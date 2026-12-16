import Foundation
import Observation

@MainActor @Observable final class PlaybackControls {
  private(set) var visible = false
  var settingsPresented = false {
    didSet { if settingsPresented { show() } else { arm() } }
  }
  var menuPresented = false {
    didSet { if menuPresented { show() } else { arm() } }
  }
  private var timer: Task<Void, Never>?
  private let timeout: Duration = .seconds(3)

  func tap(count: Int, doubleTapEnabled: Bool = true, toggleChat: () -> Void) {
    // The player surface has already disambiguated the gesture. A double tap must never
    // show, hide or extend the lifetime of the playback controls.
    if count == 2, doubleTapEnabled { toggleChat() }
    guard count == 1 else { return }
    visible.toggle()
    arm()
  }

  func show() {
    visible = true
    arm()
  }

  func cancel() {
    timer?.cancel()
    timer = nil
  }

  private func arm() {
    cancel()
    guard visible, !settingsPresented, !menuPresented else { return }
    let timeout = timeout
    timer = Task { [weak self] in
      do { try await Task.sleep(for: timeout) } catch { return }
      guard !Task.isCancelled else { return }
      self?.visible = false
      self?.timer = nil
    }
  }
}

enum PlaybackTapTiming {
  static let preferenceKey = "playerTapDelayMS"
  static let range = 0...1_000
  static let defaultDelayMS = 0
  static let stepMS = 25

  static func normalized(_ milliseconds: Int) -> Int {
    let clamped = min(range.upperBound, max(range.lowerBound, milliseconds))
    let steps = (clamped - range.lowerBound + stepMS / 2) / stepMS
    return range.lowerBound + steps * stepMS
  }

  static func extraDelay(_ milliseconds: Int) -> Duration? {
    let delay = normalized(milliseconds)
    return delay > 0 ? .milliseconds(delay) : nil
  }
}

enum VideoPanPurpose {
  case toggleChat, movePicture

  static func started(chatSwipeEnabled: Bool, zoomScale: CGFloat) -> Self? {
    if chatSwipeEnabled { return .toggleChat }
    return zoomScale > 1 ? .movePicture : nil
  }
}

// The offset and pinch focus are in points relative to the centre of the video
// surface. Only the fitted picture can be panned, never the black letterbox.
struct VideoZoom {
  private(set) var scale: CGFloat = 1
  private(set) var offset = CGPoint.zero

  mutating func update(
    by factor: CGFloat = 1, around focus: CGPoint = .zero, translation: CGPoint = .zero,
    viewport: CGSize, video: CGSize
  ) {
    guard factor.isFinite, factor > 0, viewport.width > 0, viewport.height > 0,
      focus.x.isFinite, focus.y.isFinite, translation.x.isFinite, translation.y.isFinite
    else { return }
    let next = min(4, max(1, scale * factor))
    let ratio = next / scale
    scale = next
    guard next > 1 else { offset = .zero; return }

    var fitted = viewport
    if video.width > 0, video.height > 0, video.width.isFinite, video.height.isFinite {
      let fit = min(viewport.width / video.width, viewport.height / video.height)
      fitted = CGSize(width: video.width * fit, height: video.height * fit)
    }
    func clamp(_ value: CGFloat, _ overflow: CGFloat) -> CGFloat {
      let limit = max(0, overflow / 2)
      return min(limit, max(-limit, value))
    }
    // Keep the content under the fingers stationary as the scale changes.
    let x = focus.x + (offset.x - focus.x) * ratio + translation.x
    let y = focus.y + (offset.y - focus.y) * ratio + translation.y
    offset = CGPoint(
      x: clamp(x, fitted.width * next - viewport.width),
      y: clamp(y, fitted.height * next - viewport.height))
  }
}
