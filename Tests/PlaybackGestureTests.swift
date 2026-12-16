import Foundation

enum PlaybackGestureTests {
  @MainActor static func run() {
    tapTiming()
    chatSwipe()
    let controls = PlaybackControls()
    defer { controls.cancel() }
    var chatToggles = 0
    controls.tap(count: 2, doubleTapEnabled: false) { chatToggles += 1 }
    precondition(!controls.visible && chatToggles == 0, "A portrait double tap is inert")
    controls.tap(count: 2) { chatToggles += 1 }
    precondition(!controls.visible && chatToggles == 1, "A landscape double tap only toggles chat")
    controls.tap(count: 1) { chatToggles += 1 }
    precondition(controls.visible && chatToggles == 1)
    controls.tap(count: 2) { chatToggles += 1 }
    precondition(controls.visible && chatToggles == 2, "A double tap must not hide visible controls either")
    controls.tap(count: 1, doubleTapEnabled: false) { chatToggles += 1 }
    precondition(!controls.visible && chatToggles == 2)

    let viewport = CGSize(width: 320, height: 180)
    var zoom = VideoZoom()
    zoom.update(translation: CGPoint(x: -70, y: 80), viewport: viewport, video: viewport)
    precondition(zoom.scale == 1 && zoom.offset == .zero, "Swipes at normal size are inert")
    zoom.update(by: 2, around: CGPoint(x: 60, y: -25), viewport: viewport, video: viewport)
    precondition(zoom.scale == 2 && zoom.offset == CGPoint(x: -60, y: 25), "Zoom follows the pinch focus")
    zoom.update(by: 20, viewport: viewport, video: viewport)
    zoom.update(translation: CGPoint(x: 900, y: -900), viewport: viewport, video: viewport)
    precondition(zoom.scale == 4 && zoom.offset == CGPoint(x: 480, y: -270), "Clip panning to the picture")
    zoom.update(by: .nan, viewport: viewport, video: viewport)
    precondition(zoom.scale == 4 && zoom.offset == CGPoint(x: 480, y: -270))
    zoom.update(viewport: CGSize(width: 90, height: 160), video: viewport)
    precondition(zoom.offset == CGPoint(x: 135, y: -21.25), "Re-clamp to fitted video after a resize")
    zoom.update(by: 0.1, viewport: viewport, video: viewport)
    precondition(zoom.scale == 1 && zoom.offset == .zero, "Pinching back to fit must recenter the picture")
    print("Passed playback control, chat gesture and zoom regressions")
  }

  private static func tapTiming() {
    precondition(PlaybackTapTiming.normalized(.min) == 0 && PlaybackTapTiming.normalized(.max) == 1_000)
    precondition(PlaybackTapTiming.seconds(0) == 0 && PlaybackTapTiming.seconds(1_000) == 1)
    precondition(PlaybackTapTiming.normalized(319) == 325)
    precondition(PlaybackTapTiming.seconds(PlaybackTapTiming.defaultDelayMS) == 0.3)

    let point = CGPoint(x: 80, y: 120)
    var taps = PlaybackTapSequence()
    for time in [0.1, 0.2] {
      taps.contactBegan(at: time - 0.04, point: point)
      precondition(taps.recognized(at: time, point: point, delayMS: 0) == .immediateSingle,
        "0 ms never waits or groups physical taps")
      precondition(!taps.confirmSingle(), "Immediate taps leave no timer to fire later")
    }
    taps.contactBegan(at: 0.9, point: point)
    precondition(taps.recognized(at: 1.0, point: point, delayMS: 250) == .wait(milliseconds: 250))
    precondition(taps.confirmSingle(), "An isolated tap is actionable when its scheduled delay expires")
    precondition(!taps.confirmSingle(), "A single tap cannot fire twice")

    // A second touch 950 ms later is inside the longer setting but outside
    // the shorter one. The short delay would already have produced a single.
    for delay in [250, 1_000] {
      taps.contactBegan(at: 1.9, point: point)
      precondition(taps.recognized(at: 2.0, point: point, delayMS: delay) == .wait(milliseconds: delay))
      if delay == 250 { precondition(taps.confirmSingle()) }
      taps.contactBegan(at: 2.95, point: point)
      precondition(!taps.confirmSingle(), "The first timer must not fire once a second finger goes down")
      let decision = taps.recognized(at: 3.10, point: point, delayMS: delay)
      precondition(decision == (delay == 1_000 ? .doubleTap : .wait(milliseconds: delay)),
        "Classify by when the second tap starts, even if it ends beyond the window")
      if delay == 250 { precondition(taps.confirmSingle()) }
      else { precondition(!taps.confirmSingle(), "A double tap must not leak a single") }
    }

    precondition(taps.recognized(at: 4.0, point: point, delayMS: 300) == .wait(milliseconds: 300))
    taps.contactBegan(at: 4.2, point: point)
    precondition(!taps.confirmSingle(), "A swipe, hold or pinch after a tap cancels the pending single")
    taps = PlaybackTapSequence()
    precondition(!taps.confirmSingle(), "An interrupted gesture cannot leave a pending tap")
    precondition(taps.recognized(at: 6.0, point: point, delayMS: 300) == .wait(milliseconds: 300))
    let far = CGPoint(x: 200, y: 100)
    taps.contactBegan(at: 6.15, point: far)
    precondition(taps.recognized(at: 6.2, point: far, delayMS: 300) == .wait(milliseconds: 300),
      "Touches far apart do not toggle chat")
  }

  private static func chatSwipe() {
    // At recognition time only player mode and zoom matter. Neither starting
    // coordinates, direction nor chat visibility are inputs to this policy.
    for scale: CGFloat in [1, 2, 4] {
      precondition(VideoPanPurpose.started(chatSwipeEnabled: true, zoomScale: scale) == .toggleChat,
        "A landscape video swipe always toggles chat, even if zoomed")
    }
    precondition(VideoPanPurpose.started(chatSwipeEnabled: false, zoomScale: 1) == nil)
    precondition(VideoPanPurpose.started(chatSwipeEnabled: false, zoomScale: 2) == .movePicture,
      "Portrait retains one-finger picture panning")
  }
}
