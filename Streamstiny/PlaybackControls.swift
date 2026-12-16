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
  static let range = 250...500
  static let defaultDelayMS = 300
  static let stepMS = 25

  static func normalized(_ milliseconds: Int) -> Int {
    let clamped = min(range.upperBound, max(range.lowerBound, milliseconds))
    let steps = (clamped - range.lowerBound + stepMS / 2) / stepMS
    return range.lowerBound + steps * stepMS
  }

  static func seconds(_ milliseconds: Int) -> TimeInterval {
    TimeInterval(normalized(milliseconds)) / 1_000
  }
}

// UIKit validates each tap; this pairs consecutive validated taps without
// relying on UITapGestureRecognizer's fixed, system double-tap window.
struct PlaybackTapSequence {
  enum Decision: Equatable { case wait(milliseconds: Int), doubleTap }

  private struct PendingTap {
    let point: CGPoint
    let time: TimeInterval
    let deadline: TimeInterval
  }

  private var pending: PendingTap?
  private var possibleDoubleTap = false

  mutating func contactBegan(at time: TimeInterval, point: CGPoint) {
    possibleDoubleTap = false
    if let pending, time >= pending.time, time <= pending.deadline {
      let dx = point.x - pending.point.x, dy = point.y - pending.point.y
      possibleDoubleTap = dx * dx + dy * dy <= 44 * 44
    }
    // A second touch supersedes the first, even if it then turns into a
    // swipe, hold or pinch. Never reveal controls under a finger in flight.
    pending = nil
  }

  mutating func recognized(at time: TimeInterval, point: CGPoint, delayMS: Int) -> Decision {
    if possibleDoubleTap {
      possibleDoubleTap = false
      return .doubleTap
    }
    let delay = PlaybackTapTiming.normalized(delayMS)
    pending = PendingTap(point: point, time: time, deadline: time + PlaybackTapTiming.seconds(delay))
    return .wait(milliseconds: delay)
  }

  mutating func confirmSingle() -> Bool {
    guard pending != nil else { return false }
    pending = nil
    return true
  }
}

enum ChatOpeningSwipe {
  case leftward, rightward

  static func direction(landscape: Bool, chatVisible: Bool, chatOnLeft: Bool) -> Self? {
    guard landscape, !chatVisible else { return nil }
    return chatOnLeft ? .rightward : .leftward
  }

  func opensChat(translation: CGPoint, zoomScale: CGFloat) -> Bool {
    guard zoomScale == 1 else { return false }
    let inward = self == .leftward ? -translation.x : translation.x
    return inward >= 44 && inward > abs(translation.y) * 1.5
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
