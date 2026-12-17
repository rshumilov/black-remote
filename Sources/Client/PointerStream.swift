import AppKit

/// The Mac draws its own hardware pointer. Only the absolute position for
/// Black crosses the link. Keep at most one unsent motion sample, never a
/// sequence to replay after a pause. All access is on the main event queue.
final class PointerStream {
  private struct Point {
    let stroke: Stroke
    let epoch: UInt64
    let time: Double
    func sameGesture(_ other: Point) -> Bool {
      epoch == other.epoch && stroke.action == other.stroke.action
        && stroke.button == other.stroke.button && stroke.flags == other.stroke.flags
    }
  }
  private var savedCoalescing: Bool?
  private var activatedAt = Double.infinity
  private var sampledAt = -Double.infinity
  private var last: Point?
  private var latest: Point?
  private var sentAt = -Double.infinity
  private var wake: DispatchWorkItem?
  private weak var recipient: Viewer?
  private var generation: UInt64 = 0
  var eligible: (() -> Bool)?

  func setLive(_ live: Bool) {
    if live {
      if savedCoalescing == nil {
        activatedAt = now()
        savedCoalescing = NSEvent.isMouseCoalescingEnabled
        NSEvent.isMouseCoalescingEnabled = false
      }
    } else {
      activatedAt = .infinity
      reset()
      if let savedCoalescing {
        NSEvent.isMouseCoalescingEnabled = savedCoalescing
        self.savedCoalescing = nil
      }
    }
  }

  func reset() {
    disarm()
    latest = nil
    last = nil
    recipient = nil
    sampledAt = -.infinity
    sentAt = -Double.infinity
  }
  private func disarm() {
    generation &+= 1
    wake?.cancel()
    wake = nil
  }
  private func schedule(_ delay: Double) {
    guard wake == nil else { return }
    let token = generation
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.generation == token else { return }
      self.wake = nil
      self.deliver(barrier: false)
    }
    wake = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.00025, delay), execute: work)
  }

  // When AppKit has a run of old hover events, sample the actual location
  // in this key window once. Never resample a drag, click or modifier.
  func location(_ event: NSEvent, in window: NSWindow, hovering: Bool) -> (NSPoint, Double)? {
    let time = event.timestamp
    guard time >= activatedAt, time > sampledAt else { return nil }
    let t = now()
    if hovering, event.type == .mouseMoved, t-time > 0.012,
       NSEvent.pressedMouseButtons == 0, eligible?() == true {
      let point = window.mouseLocationOutsideOfEventStream
      sampledAt = t
      return (point, t)
    }
    return (event.locationInWindow, time)
  }

  func offer(_ stroke: Stroke, time: Double, to viewer: Viewer) {
    guard viewer.phase == .live, viewer.hasFrame, viewer.visible,
          stroke.action == .move || stroke.action == .drag else { return }
    let t = now()
    guard time >= activatedAt, time > 0, t-time < 0.060 else { return }
    if recipient !== viewer || (last != nil && last?.epoch != viewer.epoch) { reset() }
    let next = Point(stroke: stroke, epoch: viewer.epoch, time: time)
    if let latest, !latest.sameGesture(next) { barrier() }
    if let prior = latest ?? last, prior.time > time { return }
    recipient = viewer
    latest = next
    // A button, modifier or fresh gesture is a boundary. Its first movement
    // never waits for a display refresh, a previous point, or a video ACK.
    if last?.sameGesture(next) != true {
      disarm()
      deliver(barrier: true)
      return
    }
    let remaining = sentAt + viewer.motionInterval - t
    if remaining <= 0 {
      disarm()
      deliver(barrier: false)
    } else {
      schedule(remaining)
    }
  }

  // The release position can be newer than the last drag. Some receivers
  // commit a drag at their last dragged event, ignoring the mouse-up point.
  // Only close an actual drag, never turn a plain click into a drag.
  func finish(_ up: Stroke, time: Double, to viewer: Viewer) {
    if let prior = latest ?? last, recipient === viewer, prior.epoch == viewer.epoch,
       prior.stroke.action == .drag, prior.stroke.button == up.button,
       prior.stroke.flags == up.flags, time >= prior.time, now()-time < 0.060 {
      var end = prior.stroke
      end.x = up.x
      end.y = up.y
      latest = Point(stroke: end, epoch: prior.epoch, time: time)
    }
    barrier()
  }

  /// Deliver the final drag before up. Do not coalesce across keys, scrolls,
  /// button state changes, or changes of ownership.
  func barrier() {
    sampledAt = -.infinity
    disarm()
    deliver(barrier: true)
    last = nil
    sentAt = -Double.infinity
  }
  private func deliver(barrier: Bool) {
    guard let point = latest else { return }
    let t = now()
    guard let viewer = recipient, viewer.epoch == point.epoch,
          viewer.hasFrame, viewer.phase == .live, viewer.visible,
          t-point.time < 0.060, eligible?() == true else { reset(); return }
    if !barrier && viewer.motionBackedUp {
      schedule(0.002)
      return
    }
    latest = nil
    if let last, last.sameGesture(point), last.stroke.x == point.stroke.x,
       last.stroke.y == point.stroke.y { return }
    if viewer.input(point.stroke, motionAge: max(0, t-point.time)) != nil {
      sentAt = t
      last = point
    }
  }
}
