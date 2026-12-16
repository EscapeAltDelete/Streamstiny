import Foundation

enum PlaybackGestureTests {
  @MainActor static func run() {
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
}
