import CoreGraphics
import Foundation
import Network

final class SimulatedScreens: Topology {
  var screens = [
    Monitor(id: 1, master: 0, mode: 54, x: 0, y: 0, w: 1512, h: 982, pixels: 3024, main: true),
    Monitor(
      id: 2, master: 0, mode: 6, x: -1920, y: -268, w: 1920, h: 1080, pixels: 3840, main: false),
  ]
  var failAfterCommit = false, failOnce = false, retries = 0
  func snapshot() -> [Monitor] { screens }
  func mirror(_ s: [Monitor], target: Desktop) throws {
    screens = [
      Monitor(id: 1, master: 0, mode: 48, x: 0, y: 0, w: 1512, h: 945, pixels: 3024, main: true),
      Monitor(id: 2, master: 1, mode: 48, x: 0, y: 0, w: 1512, h: 945, pixels: 3024, main: false),
    ]
    if failAfterCommit { throw DisplayFault.commit }
  }
  func restore(_ old: [Monitor]) throws {
    retries += 1
    if failOnce {
      failOnce = false
      throw DisplayFault.restore
    }
    screens = old
  }
}

@main enum Tests {
  static var count = 0
  static func check(_ result: Bool, _ label: String) {
    if !result {
      print("FAIL", label)
      exit(1)
    }
    count += 1
    print("PASS", label)
  }
  static func main() throws {
    testMedia()
    testRegions()
    testPlayout()
    var previous = CGPoint(x: 440.10, y: 310.40)
    let origin = previous
    var x: Int64 = 0, y: Int64 = 0
    for n in 1...2401 {
      let p = n == 2401 ? origin :
        CGPoint(x: origin.x + Double(n % 701) * 0.67, y: origin.y - Double(n % 401) * 0.49)
      let d = PixelMotion.delta(from: previous, to: p)
      x += d.x; y += d.y; previous = p
    }
    check(x == 0 && y == 0, "subpixel drags return to their starting position")
    var inputs = CaptureActions()
    for n in 1...300 { inputs.mark(UInt64(n), at: Double(n) / 120) }
    check(inputs.through(2.4835) == 298 && inputs.through(3) == 300 &&
          inputs.through(0) == 0, "an in-flight capture keeps the last prior action only")
    var slots = RefreshSlot()
    check(slots.remaining(0) == 0, "cold frame has no presentation delay")
    slots.submitted(5)
    check(slots.remaining(5.002) > 0.012 && slots.remaining(5.017) == 0,
          "collapse only within-refresh bursts and leave the next tick free")
    slots.pulse(10,interval:1/59.983)
    slots.submitted(10.003)
    check(slots.remaining(10.007)>0.007 && slots.remaining(10.0154)<0.0001
          && slots.remaining(12.5)==0,"presentation uses a recent display phase and forgets stale timing")
    let inbox = CaptureSlot<NSObject, Int>()
    let original = NSObject(), replacement = NSObject()
    inbox.bind(original)
    check(inbox.offer(1, from: original) && !inbox.offer(2, from: original)
      && inbox.take() == 2 && inbox.take() == nil, "capture retains the newest update once")
    check(inbox.offer(3, from: original), "capture can rearm after a drain")
    inbox.bind(replacement)
    check(!inbox.offer(4, from: replacement) && !inbox.offer(5, from: original)
      && inbox.take() == 4, "a retired capture cannot replace a fresh frame")
    _ = inbox.offer(6, from: replacement)
    inbox.bind(nil)
    check(inbox.take() == nil && !inbox.offer(7, from: replacement),
      "pausing purges pending capture callbacks")
    var clock = SourceCadence()
    var cadenceStable = true, onlyFresh = true
    for n in 0...240 {
      let t = 100 + Double(n)/60 + (n.isMultiple(of: 2) ? 0.0008 : -0.0008)
      clock.observe(t)
      // Three intervals can have a 0.53 ms phase bias in this alternating
      // pattern. Once settled, the full-delta average stays within tolerance.
      if n >= 4 && !clock.canSend(at: t + 0.0002) { cadenceStable = false }
      clock.submitted(at: t + 0.0002)
      if clock.canSend(at: t + 0.0115) { onlyFresh = false }
    }
    check(cadenceStable && onlyFresh && !clock.canSend(at: 105), "60 Hz pacing follows fresh samples without replay")
    var noFalseLock = true
    for hz in [24.0, 30, 50, 55, 75, 90, 120, 144] {
      var other = SourceCadence()
      for i in 0...60 {
        let t = 106 + Double(i)/hz
        other.observe(t)
        if other.canSend(at: t) { noFalseLock = false }
      }
    }
    check(noFalseLock, "only a native 60 Hz cadence bypasses the second clock")
    clock.observe(108)
    check(!clock.canSend(at: 108), "a stalled source loses cadence immediately")
    check(!PresentationCadence.usesDeadlines(refreshHz: 60)
      && !PresentationCadence.usesDeadlines(refreshHz: 0)
      && PresentationCadence.usesDeadlines(refreshHz: 120),
      "reserve a presentation slot only on fast displays")
    var grid = PresentationCadence()
    check(grid.time(epoch: 1, frame: 1, now: 1) == nil &&
          grid.time(epoch: 1, frame: 2, now: 1.018) == nil, "present initial frames immediately")
    let a0 = grid.time(epoch: 1, frame: 3, now: 1.035)
    let a1 = grid.time(epoch: 1, frame: 4, now: 1.048)
    check(abs((a1 ?? 0)-(a0 ?? 0)-1.0/60)<0.000001, "steady video has uniform presentation deadlines")
    check(grid.time(epoch: 1, frame: 4, now: 1.064) == nil &&
          grid.time(epoch: 1, frame: 8, now: 1.08) == nil &&
          grid.time(epoch: 1, frame: 9, now: 1.25) == nil &&
          grid.time(epoch: 2, frame: 10, now: 1.267) == nil,
          "never delay a repeated still, missing sequence, network recovery or new owner")
    let desktop = Desktop(w: 2816, h: 1762, scale: 2)
    var o = Ownership()
    o.link(true)
    let generation = o.epoch
    check(o.phase == .live && o.epoch == generation, "a new authenticated session begins live")
    var m = Control(.input, epoch: o.epoch, id: 1, stamp: 1, stroke: Stroke(action: .down))
    check(!o.accept(m, at: 1.1, frameReady: false), "no input before first frame")
    check(o.accept(m, at: 1.1, frameReady: true), "fresh input")
    check(!o.accept(m, at: 1.1, frameReady: true), "duplicate rejected")
    o.physical(2)
    let p = o.epoch
    check(o.phase == .local && p != generation, "display safety pause invalidates the session")
    check(
      !o.wake(.down, epoch: p, at: 2.2, active: true), "safety pause requires a fresh gesture"
    )
    o.physical(2.5)
    check(!o.wake(.keyDown, epoch: p, at: 3, active: true), "quiet period extends")
    check(!o.wake(.move, epoch: p, at: 4, active: true), "incidental move ignored")
    check(!o.wake(.down, epoch: p, at: 4, active: false), "inactive client ignored")
    o.link(false)
    check(o.phase == .offline && o.local, "offline while paused")
    o.link(true)
    check(o.phase == .local, "link up preserves local ownership")
    check(!o.wake(.down, epoch: p, at: 4, active: true), "old wake rejected")
    check(
      o.wake(.scroll, epoch: o.epoch, at: 4, active: true) && o.phase == .live,
      "automatic takeover on intentional interaction")
    check(!o.accept(m, at: 4, frameReady: true), "old epoch blocked")
    m.epoch = o.epoch
    check(!o.accept(m, at: 4, frameReady: true), "late packet blocked")
    o.link(false)
    o.link(true)
    check(o.phase == .live && o.epoch != m.epoch, "live link recovery with new generation")
    o.link(false)
    o.physical(6)
    o.link(true)
    check(o.phase == .local, "a safety pause while offline survives reconnect")
    o.lock(true)
    check(!o.wake(.keyDown, epoch: o.epoch, at: 8, active: true), "locked")
    o.lock(false)
    check(o.phase == .local, "unlock does not grant control")
    var held = Held()
    held.update(Stroke(action: .keyDown, key: 1))
    held.update(Stroke(action: .flags, key: 55, flags: modifierMask(55)))
    held.update(Stroke(action: .down, button: 1))
    let ups = held.release()
    check(
      ups.count == 3 && ups.contains(where: { $0.action == .flags && $0.key == 55 && $0.modifierDown == false })
        && held.release().isEmpty, "release modifiers keys buttons once")
    var backlog=ControlBacklog()
    for n in 1...1024 {
      let action:Action = n % 2 == 0 ? .keyUp : .keyDown
      precondition(backlog.append(Control(.input,epoch:12,id:UInt64(n),
        stroke:Stroke(action:action,key:0)),at:1.0))
    }
    var ids = [UInt64]()
    while backlog.count>0 {ids += backlog.take(64,at:1.1).map { $0.id }}
    check(ids == Array(1...1024).map(UInt64.init), "queued key pairs retain order and multiplicity")
    for (n,kind) in [Action.move,.move,.down,.drag,.drag,.up,.move,.move].enumerated() {
      precondition(backlog.append(Control(.input,epoch:12,id:UInt64(n),stroke:Stroke(action:kind)),at:2))
    }
    check(backlog.take(64,at:2.1).map{$0.id} == [1,2,4,5,7],
      "only adjacent motion coalesces, drag and release survive")
    for (i,flags) in [UInt64(0),1,2,2].enumerated() {
      precondition(backlog.append(Control(.input,epoch:12,id:UInt64(i+1),
        stroke:Stroke(action:.move,flags:flags)),at:2.2))
    }
    check(backlog.take(64,at:2.3).map{$0.id} == [1,2,4], "motion stops at modifier changes")
    check(!Action.move.deliberate && !Action.drag.deliberate, "motion never wakes a local session")
    for action in [Action.flags,.keyDown,.keyUp,.down,.up] {
      precondition(backlog.append(Control(.input,epoch:12,stroke:Stroke(action:action)),at:3))
    }
    let expired=backlog.take(64,at:4.2)
    check(expired.count == 1 && expired[0].stroke?.action == .release && expired[0].epoch == 12,
      "expired chords release together instead of delayed replay")
    for kind in [Control.Kind.input,.ack,.input,.wake,.ping,.input] {
      precondition(backlog.append(Control(kind,epoch:13,stroke:Stroke(action:.down)),at:5))
    }
    precondition(backlog.append(Control(.input,epoch:13,stroke:Stroke(action:.release)),at:5))
    let flushed=backlog.take(64,at:5.05)
    check(flushed.map{$0.kind} == [.ack,.ping,.input] && flushed.last?.stroke?.action == .release,
      "explicit release discards queued clicks and wake, retaining flow control")
    for _ in 0..<ControlBacklog.maximum {
      precondition(backlog.append(Control(.input,epoch:14,stroke:Stroke(action:.keyDown)),at:6))
    }
    check(!backlog.append(Control(.ping),at:6) && backlog.count==ControlBacklog.maximum,
      "transport memory remains bounded")
    check(backlog.append(Control(.input,epoch:14,stroke:Stroke(action:.release)),at:6)
      && backlog.count==1, "release preempts even a full input queue")
    held.update(Stroke(action:.flags,key:56,flags:modifierMask(56),modifierDown:true))
    held.update(Stroke(action:.flags,key:60,flags:modifierMask(60),modifierDown:true))
    held.update(Stroke(action:.flags,key:56,flags:modifierMask(56),modifierDown:false))
    check(held.keys==[60] && held.release().map{$0.action} == [.flags],
      "left and right Shift release independently")
    let mock = SimulatedScreens()
    let baseline = mock.snapshot()
    var lease: DisplayLease? = DisplayLease(mock)
    try lease!.acquire(desktop)
    check(mock.screens[1].master == 1, "single mirrored workspace")
    mock.failOnce = true
    check(
      lease!.release() && mock.retries == 2 && mock.snapshot() == baseline,
      "restore both displays, mode, scale, primary and negative origin on retry")
    mock.failAfterCommit = true
    do {
      try lease!.acquire(desktop)
      check(false, "expected failed commit")
    } catch { check(mock.snapshot() == baseline, "rollback after partial change") }
    mock.failAfterCommit = false
    try lease!.acquire(desktop)
    lease = nil
    check(mock.snapshot() == baseline, "release on teardown")
    let real = Layout.read()
    print("PHYSICAL READ ONLY", real)
    if let main = real.first(where: { $0.main }), let m = Layout.best(main.id, desktop) {
      print("BEST MODE", m.width, m.height, m.pixelWidth, m.pixelHeight)
    }
    let target = CGRect(x: 0, y: 0, width: desktop.w, height: desktop.h)
    check(Desktop.fit(target.size, inside: target) == target, "full drawable pixel coverage")
    let rect = Desktop.fit(CGSize(width: 1920, height: 1080), inside: target)
    check(
      rect.width == target.width && rect.height < target.height && rect.midY == target.midY,
      "other aspect never clips")
    var staticText = Adaptive()
    staticText.measure(
      bytes: 42000, interval: 0.5, latency: 0.001, variation: 0.001, loss: 0, queue: 0,
      blocked: 0.32, moving: true)
    check(
      staticText.bps >= 12_000_000 && staticText.fps == 60,
      "sparse first sample cannot collapse bandwidth")
    var delayed = Adaptive(pixels: desktop.w * desktop.h)
    let retinaTarget = delayed.bps
    for round in 0..<360 {
      for i in 0..<30 {
        let dt = i < 9 ? 0.150 : i < 16 ? 0.070 : 0.003
        delayed.acknowledged(after: dt)
        precondition((3...12).contains(delayed.window))
      }
      delayed.measure(
        bytes: round % 6 == 0 ? 3200 : 280000, interval: 0.5,
        latency: round % 4 == 0 ? 0.074 : 0.004, variation: 0.035,
        loss: round % 6 == 0 ? 0.18 : 0, queue: 0.018, blocked: 0, moving: true, waiting: 0.32)
    }
    check(delayed.scale == 1 && delayed.bps == retinaTarget && delayed.fps == 60,
      "180 seconds of ACK compression and occasional sparse retransmits preserve Retina")
    var lag = Adaptive(pixels: desktop.w * desktop.h)
    for _ in 0..<150 {
      lag.acknowledged(after: 0.085)
      lag.measure(bytes: 400000, interval: 0.5, latency: 0.001, variation: 0.001,
        loss: 0, queue: lag.excess(oldest: 0.09, latency: 0.001),
        blocked: 0, moving: true, waiting: 0.65)
    }
    check(lag.window >= 7 && lag.bps == retinaTarget && lag.fps == 60 && lag.level == 0,
      "85 ms decoder receipts are not network congestion")
    var a = Adaptive()
    for _ in 0..<8 {
      a.measure(
        bytes: 35000, interval: 0.5, latency: 0.18, variation: 0.06, loss: 0.03, queue: 0.17,
        blocked: 0.32, moving: true)
    }
    check(
      a.scale < 1 && a.bps < 4_000_000 && a.fps >= 30, "congestion reduces video, preserves motion")
    for _ in 0..<42 {
      a.measure(
        bytes: 2_000_000, interval: 0.5, latency: 0.02, variation: 0.002, loss: 0, queue: 0,
        blocked: 0, moving: false)
    }
    check(
      a.level == 0 && a.fps == 60 && desktop.points == CGSize(width: 1408, height: 881),
      "quality recovery does not resize desktop")
    check(
      !Route.production.accepts(.hostPort(host: "127.0.0.1", port: 2341))
        && Route.production.accepts(.hostPort(host: "192.0.2.20", port: 1234)),
      "only approved Tailscale address")
    check(
      Picture(Data(repeating: 0, count: 55)) == nil && Picture(Data()) == nil,
      "malformed video rejected")
    check(
      !Desktop(w: Int.max, h: 1, scale: 0).valid && !Stroke(action: .down, x: 1.1).valid,
      "bounds validated")
    for s in ["Київ ґїє", "Ёж Щука", "Quick"] {
      let raw = try JSONEncoder().encode(Stroke(action: .keyDown, key: 1, text: s))
      let result = try JSONDecoder().decode(Stroke.self, from: raw)
      check(result.text == s && result.valid, "Unicode round trip")
    }
    print("TOTAL", count)
  }
}
