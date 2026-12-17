import AppKit

// Verify the complete control round-trip and the AppKit event the receiving
// application will see. These checks do not post any events to the session.
@main enum TrackpadTests {
  static func main() throws {
    let cursor = CGPoint(x: 277.5, y: 362.25)
    let source = CGEventSource(stateID: .privateState)
    var replay = TrackpadReplay()
    var tick = 1.0
    func deliver(_ sample: Stroke) throws -> NSEvent? {
      let message = Control(.input, epoch: 3, id: 47, stamp: tick, stroke: sample)
      precondition(CompactMotion.encode(message) == nil)
      let data = try JSONEncoder().encode(message)
      let copy = try JSONDecoder().decode(Control.self, from:data).stroke!
      precondition(copy.valid && copy.pinch == sample.pinch)
      defer { tick += 0.012 }
      guard let packet = replay.make(copy, at:cursor, source:source, time:tick) else { return nil }
      precondition(packet.event.location == cursor)
      return NSEvent(cgEvent:packet.event)
    }
    func sample(_ phase: UInt8, _ momentum: UInt8 = 0, _ x: Double = 0, _ y: Double = 0,
                pinch: Double? = nil) -> Stroke {
      Stroke(action:.scroll, x:0.4, y:0.6, dx:x, dy:y, trackPhase:phase, trackMomentum:momentum, pinch:pinch)
    }
    for (phase, amount) in [(UInt8(1),0.0),(4,0.035),(4,-0.02),(8,0.0),(1,0.0),(16,0.0)] {
      let event = try deliver(sample(phase,pinch:amount))!
      precondition(event.type == .magnify && event.phase.rawValue == phase)
      precondition(abs(event.magnification - amount) < 0.000001)
      precondition(event.modifierFlags.intersection([.command,.control]).isEmpty)
    }
    let may = try deliver(sample(32))!
    precondition(may.phase == .mayBegin)
    let first = try deliver(sample(1))!
    precondition(first.hasPreciseScrollingDeltas && first.phase == .began)
    var dx = 0.0, dy = 0.0
    for _ in 0..<40 {
      if let pan = try deliver(sample(4,0,0.25,-0.125)) {
        precondition(pan.type == .scrollWheel && pan.phase == .changed)
        dx += pan.scrollingDeltaX
        dy += pan.scrollingDeltaY
      }
    }
    precondition(dx == 10 && dy == -5)
    let end = try deliver(sample(8))!
    precondition(end.phase == .ended && end.scrollingDeltaX == 0 && end.scrollingDeltaY == 0)
    for (step,x,y) in [(UInt8(1),4.0,-2.0),(4,2.0,-1.0),(8,0.0,0.0)] {
      let coast = try deliver(sample(0,step,x,y))!
      precondition(coast.phase.isEmpty && coast.momentumPhase.rawValue == step)
      precondition(coast.scrollingDeltaX == x && coast.scrollingDeltaY == y)
    }
    _ = try deliver(sample(1))
    _ = try deliver(sample(4,0,0.5,-0.5))
    let cancel = try deliver(sample(16))!
    precondition(cancel.phase == .cancelled && cancel.scrollingDeltaX == 0 && cancel.scrollingDeltaY == 0)
    replay.reset()
    for lost in [sample(4,0,1,1),sample(0,1,1,1),sample(4,pinch:0.12)] {
      let sent = try deliver(lost)
      precondition(sent == nil)
    }
    let mouse = try deliver(Stroke(action:.scroll,dx:12,dy:-24))!
    precondition(mouse.phase.isEmpty && mouse.momentumPhase.isEmpty)
    precondition(mouse.scrollingDeltaX == 12 && mouse.scrollingDeltaY == -24)
    precondition(!sample(3).valid && !sample(1,1,pinch:0.1).valid)
    precondition(!sample(1,pinch:.nan).valid && !sample(1,pinch:.infinity).valid)
    precondition(!sample(4,0,0,2,pinch:0.1).valid && !Stroke(action:.move,trackPhase:1,trackMomentum:0).valid)
    print("PASS pinch position and scale, precision on both axes, momentum, boundaries, release, wheel and validation")
  }
}
