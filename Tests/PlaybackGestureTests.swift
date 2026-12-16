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
    precondition(PlaybackTapTiming.normalized(.min) == 250 && PlaybackTapTiming.normalized(.max) == 500)
    precondition(PlaybackTapTiming.normalized(319) == 325)
    precondition(PlaybackTapTiming.seconds(PlaybackTapTiming.defaultDelayMS) == 0.3)

    let point = CGPoint(x: 80, y: 120)
    var taps = PlaybackTapSequence()
    taps.contactBegan(at: 0.9, point: point)
    precondition(taps.recognized(at: 1.0, point: point, delayMS: 250) == .wait(milliseconds: 250))
    precondition(taps.confirmSingle(), "An isolated tap is actionable when its scheduled delay expires")
    precondition(!taps.confirmSingle(), "A single tap cannot fire twice")

    // A second touch 350 ms later is inside the longer setting but outside
    // the shorter one. The short delay would already have produced a single.
    for delay in [250, 500] {
      taps.contactBegan(at: 1.9, point: point)
      precondition(taps.recognized(at: 2.0, point: point, delayMS: delay) == .wait(milliseconds: delay))
      if delay == 250 { precondition(taps.confirmSingle()) }
      taps.contactBegan(at: 2.35, point: point)
      precondition(!taps.confirmSingle(), "The first timer must not fire once a second finger goes down")
      let decision = taps.recognized(at: 2.52, point: point, delayMS: delay)
      precondition(decision == (delay == 500 ? .doubleTap : .wait(milliseconds: delay)),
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
    let rightChat = ChatOpeningSwipe.direction(landscape: true, chatVisible: false, chatOnLeft: false)
    let leftChat = ChatOpeningSwipe.direction(landscape: true, chatVisible: false, chatOnLeft: true)
    precondition(rightChat == .leftward && leftChat == .rightward)
    precondition(ChatOpeningSwipe.direction(landscape: false, chatVisible: false, chatOnLeft: false) == nil)
    precondition(ChatOpeningSwipe.direction(landscape: true, chatVisible: true, chatOnLeft: true) == nil)
    precondition(rightChat?.opensChat(translation: CGPoint(x: -70, y: 12), zoomScale: 1) == true)
    precondition(leftChat?.opensChat(translation: CGPoint(x: 70, y: -12), zoomScale: 1) == true)
    precondition(rightChat?.opensChat(translation: CGPoint(x: 70, y: 12), zoomScale: 1) == false)
    precondition(rightChat?.opensChat(translation: CGPoint(x: -12, y: 80), zoomScale: 1) == false)
    precondition(rightChat?.opensChat(translation: CGPoint(x: -70, y: 65), zoomScale: 1) == false)
    precondition(rightChat?.opensChat(translation: CGPoint(x: -20, y: 0), zoomScale: 1) == false)
    precondition(rightChat?.opensChat(translation: CGPoint(x: -70, y: 12), zoomScale: 2) == false,
      "A swipe pans the zoomed picture instead of opening chat")
  }
}
