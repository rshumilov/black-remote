import CoreGraphics
import Foundation

@inline(__always) func now() -> Double { ProcessInfo.processInfo.systemUptime }
// Scoped to authenticated foreground streaming. End on every authority or
// visibility change, including network loss. Never prevent idle system sleep.
final class StreamActivity {
  private var token: NSObjectProtocol?
  func set(_ live: Bool) {
    if live && token == nil {
      token = ProcessInfo.processInfo.beginActivity(
        options: [.latencyCritical, .userInitiatedAllowingIdleSystemSleep],
        reason: "Streaming a live remote desktop")
    } else if !live, let token {
      ProcessInfo.processInfo.endActivity(token)
      self.token = nil
    }
  }
  deinit { set(false) }
}

struct Desktop: Codable, Equatable {
  var w: Int, h: Int, scale: Double
  var valid: Bool {
    (320...8192).contains(w) && (240...8192).contains(h) && (1...4).contains(scale)
  }
  var points: CGSize { CGSize(width: Double(w) / scale, height: Double(h) / scale) }
  func qualitySize(_ factor: Double) -> (Int, Int) {
    let f = min(factor, 4096.0 / Double(max(w, h)))
    return (max(2, Int(Double(w) * f / 2) * 2), max(2, Int(Double(h) * f / 2) * 2))
  }
  static func fit(_ image: CGSize, inside box: CGRect) -> CGRect {
    guard image.width > 0, image.height > 0, box.width > 0, box.height > 0 else { return .zero }
    let f = min(box.width / image.width, box.height / image.height)
    let w = (image.width * f).rounded()
    let h = (image.height * f).rounded()
    return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
  }
}
enum Phase: String, Codable { case local, locked, live, offline, starting, denied, background }

enum PixelMotion {
  // Round endpoints, not the size of each step. Across any coalescing
  // pattern the sum of the steps is then the displacement of the endpoints.
  static func delta(from a: CGPoint, to b: CGPoint) -> (x: Int64, y: Int64) {
    (Int64(b.x.rounded() - a.x.rounded()), Int64(b.y.rounded() - a.y.rounded()))
  }
}

struct CaptureActions {
  private var history = [(id: UInt64, at: Double)]()
  mutating func mark(_ id: UInt64, at t: Double) {
    if history.count == 64 { history.removeFirst(16) }
    history.append((id, t))
  }
  func through(_ t: Double) -> UInt64 {
    history.last(where: { $0.at <= t })?.id ?? 0
  }
}

// At 60 Hz, synchronize submissions to the display's measured phase.
// Never keep an idle window ticking or spend two slots inside one scan.
struct RefreshSlot {
  private var last = -Double.infinity
  private var due = -Double.infinity
  private(set) var vblank = -Double.infinity
  private var period = 1.0/60
  mutating func pulse(_ target:Double, interval:Double) {
    guard target.isFinite, target>0, target>vblank else {return}
    if (0.0159...0.0174).contains(interval) { period=interval }
    vblank=target
  }
  private func phase(_ t: Double) -> Double {
    let d = t - vblank
    return d - period * floor(d / period)
  }
  mutating func submitted(_ t: Double) {
    if vblank.isFinite, abs(t-vblank) < 2 {
      let a = phase(t)
      due = t - a + (a <= 0.0054 ? period : 2*period) - 0.0018
    } else {
      due = t + period
    }
    last = t
  }
  func remaining(_ t: Double) -> Double {
    var when = max(t, due, last + 0.009)
    if vblank.isFinite, abs(when-vblank) < 2 {
      let a = phase(when)
      if a > 0.0054 && a < period - 0.0018 {when += period - 0.0018 - a}
    }
    return max(0, when - t)
  }
}

enum Action: String, Codable {
  case move, drag, down, up, scroll, keyDown, keyUp, flags, release
  var deliberate: Bool { self == .down || self == .keyDown || self == .scroll }
}
struct Stroke: Codable {
  var action: Action
  var x = 0.0, y = 0.0, dx = 0.0, dy = 0.0
  var key: UInt16 = 0, flags: UInt64 = 0, button = 0, clicks = 1
  var text: String? = nil
  var repeated: Bool? = nil, modifierDown: Bool? = nil
  // AppKit phase bits, not CoreGraphics momentum values. Nil keeps
  // the legacy wheel path. Zero pinch still carries gesture boundaries.
  var trackPhase: UInt8? = nil, trackMomentum: UInt8? = nil
  var pinch: Double? = nil
  private var validTrackpad: Bool {
    guard let phase = trackPhase else { return trackMomentum == nil && pinch == nil }
    guard action == .scroll, let momentum = trackMomentum,
          phase <= 32, phase.nonzeroBitCount <= 1,
          momentum <= 32, momentum.nonzeroBitCount <= 1 else { return false }
    guard let pinch else { return true }
    return momentum == 0 && dx == 0 && dy == 0 && pinch.isFinite && abs(pinch) <= 8
  }
  var valid: Bool {
    validTrackpad && (0...1).contains(x) && (0...1).contains(y) && abs(dx) < 50000 && abs(dy) < 50000
      && (0...2).contains(button) && (0...10).contains(clicks) && key < 128
      && (text?.utf16.count ?? 0) <= 16
      && (repeated != true || action == .keyDown)
      && (action != .flags || modifierMask(key) != 0)
  }
}
// A visible surface above a document, clipped to the captured screen.
// No owner, title or system window number crosses the connection.
struct DragCover: Codable, Equatable {
  let x, y, width, height: Double
  var valid: Bool {
    x.isFinite && y.isFinite && width.isFinite && height.isFinite &&
      x >= 0 && y >= 0 && width > 0 && height > 0 &&
      x+width <= 1.000001 && y+height <= 1.000001
  }
  func rect(_ size: CGSize) -> CGRect {
    CGRect(x:x*size.width, y:y*size.height, width:width*size.width, height:height*size.height)
  }
}
// The host confirms the original bounds only after WindowServer observes
// the pressed window moving with the pointer.
struct DragBounds: Codable, Equatable {
  let x, y, width, height: Double
  var covers: [DragCover]? = nil
  var valid: Bool {
    if let covers, covers.count > 4 || !covers.allSatisfy({ $0.valid }) { return false }
    guard x.isFinite, y.isFinite, (0.09...1.15).contains(width),
          (0.09...1.15).contains(height), (-1...1).contains(x),
          (-0.08...1).contains(y) else { return false }
    // Keep the FULL geometry of a document crossing an edge. A clipped
    // rectangle would change size on every frame, as if it were resized.
    return Self.visible(CGRect(x:x,y:y,width:width,height:height),
                        in:CGRect(x:0,y:0,width:1,height:1))
  }
  static func visible(_ box:CGRect, in screen:CGRect) -> Bool {
    let visible = screen.intersection(box)
    return !visible.isEmpty && visible.width >= box.width * 0.40
      && visible.height >= box.height * 0.30
      && visible.width * visible.height >= box.width * box.height * 0.23
  }
  func rect(_ size: CGSize) -> CGRect {
    CGRect(x: x*size.width, y: y*size.height, width: width*size.width, height: height*size.height)
  }
}
struct Control: Codable {
  enum Kind: String, Codable {
    case hello, join, video, state, wake, input, ack, ping, pong, geometry, keyframe, applied,
      visibility, leave, repair, mediaCheck, sound
  }
  var kind: Kind
  var visible: Bool? = nil, layout: String? = nil
  var epoch: UInt64 = 0, id: UInt64 = 0, stamp: Double = 0, ticket: String? = nil
  var phase: Phase? = nil, screen: Desktop? = nil, stroke: Stroke? = nil
  // One protocol for both channels. Check before granting a display or input.
  static let wireRevision: UInt8 = 5
  var currentRevision: Bool { version == Self.wireRevision }
  var version: UInt8? = nil, depth: UInt8? = nil, echo: Double? = nil, applied: Bool? = nil
  // These fields travel only on authenticated TLS. The ephemeral port is
  // paired with the configured peer IP, never with an address from a packet.
  var mediaPort: UInt16?, mediaSalt: Data?
  // Optional and negotiated. Only the authenticated control link may
  // request the viewer microphone. A datagram can carry samples only.
  var soundRevision: UInt8?
  var soundSession: UInt64?
  var voiceRequested: Bool?
  var voiceUDP: Bool?
  var soundPayload: Data?
  // A client advertises this only on its authenticated video binding.
  var openingDatagram: Bool?
  var decodedBase: UInt64?, fragments: [UInt16]?
  // An absent or unknown capability leaves both peers on standard video.
  var regionRevision: UInt8?
  // Acknowledges only a decoded crop primer for this display epoch.
  var primedArea: UInt64?
  // Parameter sets only, never a prior screen, frame or input state.
  var warmHEVC: [Data]?
  // Negotiated at hello. A candidate can prepare resources for this exact
  // press in this epoch. Only movingWindow confirms actual movement.
  var wantsWindowCandidate: Bool?
  var candidateWindow: DragBounds?
  var movingWindow: DragBounds?
  var stopMovingWindow: Bool?
  // Optional query on the authenticated control stream. A reply describes
  // an existing window grip only. It cannot start or restore a button press.
  var checkingPress: UInt64?
  var stillHeld: Bool?
  // A receipt for an already confirmed title drag. Optional to keep the
  // original release behavior with clients or hosts that lack the feature.
  var landingWindow: Bool?
  var landedAt: Double?
  init(
    _ kind: Kind, epoch: UInt64 = 0, id: UInt64 = 0, stamp: Double = 0, ticket: String? = nil,
    phase: Phase? = nil, screen: Desktop? = nil, stroke: Stroke? = nil, visible: Bool? = nil, layout: String? = nil,
    version: UInt8? = nil, depth: UInt8? = nil, echo: Double? = nil, applied: Bool? = nil
  ) {
    self.kind = kind
    self.version = version
    self.depth = depth
    self.echo = echo
    self.applied = applied
    self.visible = visible
    self.layout = layout
    self.epoch = epoch
    self.id = id
    self.stamp = stamp
    self.ticket = ticket
    self.phase = phase
    self.screen = screen
    self.stroke = stroke
  }
}

// Pause ownership is independent of the lifetime of either socket.
struct Ownership {
  private(set) var connected = false, local = false, locked = false, visible = true
  private(set) var epoch: UInt64 = 0, holdUntil: Double = 0, lastID: UInt64 = 0
  var phase: Phase {
    if locked { return .locked }
    if !connected { return .offline }
    if local { return .local }
    return visible ? .live : .background
  }
  mutating func visibility(_ value: Bool) {
    guard value != visible else { return }
    let previous = phase
    visible = value
    if phase != previous { invalidate() }
  }
  mutating func invalidate() {
    epoch &+= 1
    lastID = 0
  }
  mutating func link(_ up: Bool) {
    connected = up
    invalidate()
  }
  mutating func lock(_ value: Bool) {
    if locked == value { return }
    locked = value
    local = true
    invalidate()
  }
  mutating func physical(_ t: Double, own: Bool = false) {
    guard !own else { return }
    holdUntil = t + 0.85
    if !local {
      local = true
      invalidate()
    }
  }
  mutating func wake(_ action: Action, epoch e: UInt64, at t: Double, active: Bool) -> Bool {
    guard phase == .local, e == epoch, visible, active, action.deliberate, t >= holdUntil else {
      return false
    }
    local = false
    invalidate()
    return true
  }
  mutating func accept(_ m: Control, at t: Double, frameReady: Bool) -> Bool {
    guard phase == .live, m.epoch == epoch, m.id > lastID, frameReady, m.stroke?.valid == true,
      t >= m.stamp, t - m.stamp < 0.65, t >= holdUntil
    else { return false }
    lastID = m.id
    return true
  }
}
struct Held {
  var keys = Set<UInt16>(), buttons = Set<Int>()
  mutating func update(_ s: Stroke) {
    switch s.action {
    case .keyDown: keys.insert(s.key)
    case .keyUp: keys.remove(s.key)
    case .flags:
      if s.modifierDown ?? (s.flags & modifierMask(s.key) != 0) {
        keys.insert(s.key)
      } else { keys.remove(s.key) }
    case .down: buttons.insert(s.button)
    case .up: buttons.remove(s.button)
    default: break
    }
  }
  mutating func release() -> [Stroke] {
    defer {
      keys.removeAll()
      buttons.removeAll()
    }
    var result = buttons.sorted().map { Stroke(action: .up, button: $0) }
    for code in keys.sorted() where modifierMask(code) == 0 {
      result.append(Stroke(action: .keyUp, key: code))
    }
    for code in keys.sorted() where modifierMask(code) != 0 {
      result.append(Stroke(action: .flags, key: code, modifierDown: false))
    }
    return result
  }
}
func modifierMask(_ key: UInt16) -> UInt64 {
  switch key {
  case 54, 55: return CGEventFlags.maskCommand.rawValue
  case 56, 60: return CGEventFlags.maskShift.rawValue
  case 58, 61: return CGEventFlags.maskAlternate.rawValue
  case 59, 62: return CGEventFlags.maskControl.rawValue
  case 63: return CGEventFlags.maskSecondaryFn.rawValue
  default: return 0
  }
}
struct Adaptive {
  // The target describes the encoded image. Nothing here changes a display mode.
  private(set) var bps: Int
  private(set) var fps = 60, level = 0, clean = 0, pressure = 0
  private(set) var rtt = 0.035, jitter = 0.0, throughput = 0.0
  private(set) var ackBudget = 0.035, reason = "initial"
  private let reference: Int
  init(pixels: Int = 0) {
    // A starting probe, not a network limit. High-DPI glyphs need more bits than 1080p.
    reference = max(18_000_000, min(72_000_000, pixels * 8))
    bps = reference
  }
  var scale: Double { [1, 0.875, 0.75, 0.6875, 0.5, 0.5][level] }
  private(set) var capacity = 0.0
  // Each difference belongs to one clock. The receiver clock is used only
  // to measure the spacing of consecutive complete packets at that receiver.
  private var previousRX = 0.0
  private var previousTX = 0.0
  private var stressedSamples = [Double]()
  private var cooldown = 0.0
  mutating func spacing(_ rx:Double, sent:Double, bytes:Int) {
    guard rx>0,rx.isFinite,sent>previousTX else {return}
    defer {previousRX=rx;previousTX=sent}
    guard constrained,baselineRTT>0.045,previousRX>0,rx>previousRX,sent>cooldown else {return}
    let interval=rx-previousRX,source=sent-previousTX
    let sample=Double(bytes)*8/interval
    let falling = interval>0.038 && interval<0.36 && interval>source*1.33+0.004
    if !falling || sample>capacity*0.70 || bytes<2000 || sample<200_000 {
      stressedSamples.removeAll(keepingCapacity:true)
      return
    }
    stressedSamples.append(sample)
    if stressedSamples.count>=2 {
      capacity=max(300_000,stressedSamples.max()!*1.05)
      fastFall=true
      bps=min(bps,Int(capacity*0.70))
      pathSamples.removeAll(keepingCapacity:true)
      stressedSamples.removeAll(keepingCapacity:true)
      cooldown=sent+0.48
      reason="arrivalSpacing"
    }
  }

  private var ageAtLevel=0, fastFall=false
  private var pathSamples = [Double]()
  private var pictureReceipts=0, weakCadence=0, wasLimited=false
  mutating func movingReceipt() { pictureReceipts+=1 }
  private var initialized = false
  private var stressed = 0, calm = 0
  private var pendingLevel = 0, confirmations = 0
  private var baselineRTT = 0.0
  private(set) var backlog = 0.0
  var constrained: Bool { initialized && capacity < max(12_000_000,Double(reference)*0.52) }
  var flightBudget: Int {
    guard initialized else {return Int.max}
    // The control path has priority. Allow one short burst, not seconds of
    // stale frames in the TCP send buffer, even on a very long path.
    let horizon = min(0.31,max(0.018,rtt)+(constrained ? 0.026 : 0.034))
    return max(4000,Int(capacity/8*horizon))
  }
  func transmitPeriod(_ bytes:Int) -> Double {
    guard initialized else {return 0}
    let seconds = Double(bytes)*8/max(capacity * 0.94,250_000)
    return min(0.8,seconds)
  }
  mutating func bootstrap(rtt initial: Double, remembered: Double = 0) {
    baselineRTT = max(0.001,min(initial,0.5))
    rtt = baselineRTT
    ackBudget = min(0.16,rtt)
    if remembered>0 {
      capacity=remembered
      tune(immediate:true)
    }
    // Start with a smaller, useful IDR on a long, unmeasured path. A fast
    // path gets native resolution as soon as its actual delivery is known.
    if initial >= 0.055 && (remembered==0 || remembered>10_000_000) {
      level = initial>=0.12 ? 5 : 3
      bps = min(reference,initial>=0.12 ? 1_350_000 : 2_900_000)
      fps = initial>=0.12 ? 24 : 30
      reason="initialProbe"
    }
  }
  mutating func delivery(bytes:Int, elapsed:Double, first:Bool) {
    let delay = elapsed - baselineRTT
    if first {
      guard elapsed>0 else {return}
      let sample = Double(bytes)*8 / max(0.001,delay)
      let initial = bytes<3000 ? (capacity>0 ? capacity : Double(reference)*2) : sample
      capacity = min(2e9,max(280_000,initial))
      initialized = true
      tune(immediate:true)
      reason = "firstDelivery"
    } else if bytes >= (constrained ? 1200 : 4500),elapsed>0 {
      let sample = min(2e9,Double(bytes)*8/max(0.0015,delay))
      if constrained && baselineRTT>0.045 && calm<3 && sample>capacity*1.20 &&
          Double(bytes)*8/capacity<max(0.007,min(0.022,jitter*1.3)) { return }
      if pathSamples.count < 96 {pathSamples.append(sample)}
    }
  }
  private mutating func tune(immediate:Bool) {
    let factor = max(0.7,Double(reference)/39_700_000)
    let mb = capacity / (1e6*factor)
    let targetLevel: Int
    let hz:Int
    switch mb {
    case ..<1.45: targetLevel=5; hz=30
    case ..<2.25: targetLevel=4; hz=42
    case ..<4.5: targetLevel=3; hz=60
    case ..<6.8: targetLevel=2; hz=60
    case ..<10: targetLevel=1; hz=60
    default: targetLevel=0; hz=60
    }
    if pendingLevel != targetLevel { pendingLevel=targetLevel;confirmations=0 }
    confirmations+=1
    let restored = wasLimited && mb>20 && baselineRTT<0.04 && targetLevel==0 && stressed==0
    if restored {
      level=0
      bps=max(bps,min(reference,Int(capacity*0.54)))
      wasLimited=false
    } else if !constrained || baselineRTT<0.045 {
      if immediate || confirmations >= (targetLevel>level ? 2 : 3)
        || targetLevel>level+1 || (targetLevel==0 && mb>32) {
        level=targetLevel
      }
    } else {
      wasLimited=true
      ageAtLevel+=1
      // Change the bit budget first. Each resize also costs a fresh IDR.
      let low = [8.2,5.6,3.75,1.80,1.22,0.0][level]
      let up = [13.8,7.15,4.8,2.5,1.9,0.0][targetLevel]
      let majorDrop = targetLevel>level+1 && (fastFall || stressed>0 || confirmations>1)
      let down = targetLevel>level && mb<low && confirmations>=2 && ageAtLevel>=3
      let recover = targetLevel<level && mb>up && stressed==0 &&
          confirmations >= (targetLevel==0 ? 4 : 3) && ageAtLevel>=3 &&
          (mb<1.8 || mb<max(3.5,Double(bps)*4e-6) || targetLevel==1)
      // A desktop often keeps sharp static text at the old resolution.
      // Try tighter inter frames before spending a new intra frame.
      let hold = targetLevel>level && level>=2 && weakCadence<1 && !fastFall
      let intermediate = hold || (targetLevel==4 && level<=3 && mb<1.75 && confirmations<3)
      if targetLevel != level && (immediate || (!intermediate && (majorDrop || down || recover))) {
        level=targetLevel
        ageAtLevel=0;weakCadence=0
      }
    }
    fastFall=false
    fps=hz
    // Higher cadence needs room for packet headers, parity and retransmits.
    let utilization = constrained ? (hz >= 42 ? 0.68 : 0.72) : 0.70
    let target = max(220_000,Int(capacity*utilization))
    if immediate {bps=min(reference,target)}
    else if constrained && baselineRTT>0.045 && calm>=2 && target>bps*3/2 {
      bps=min(target,max(bps+360_000,bps*7/4))
    } else if constrained {bps=min(target,max(bps+180_000,bps*5/4))}
    else {bps=min(bps,target)}
  }
  private mutating func updatePath(observed:Double, latency:Double, queue:Double, waiting:Double,
                                   blocked:Double, loss:Double) -> Bool {
    defer {pathSamples.removeAll(keepingCapacity:true)}
    baselineRTT=max(0.001,min(latency,0.5))
    backlog = queue
    let congested = queue>0.06 || blocked>0.25 || (waiting>0.3 && queue>0.025)
    if congested {stressed+=1;calm=0} else {calm+=1;stressed=0}
    let previous=capacity
    if !pathSamples.isEmpty {
      pathSamples.sort()
      var delivery=pathSamples[Int(Double(pathSamples.count-1)*0.72)]
      if constrained && baselineRTT>0.045 && pathSamples.count<4 &&
         (calm<3 || observed<capacity*0.4) {delivery=min(delivery,capacity*1.15)}
      if constrained && baselineRTT>0.045 && !congested && pathSamples.count>=6 && delivery>capacity*1.7 {
        // Require a group of supporting receipts rather than a single compressed ACK.
        delivery = min(delivery, max(capacity*1.16, pathSamples[pathSamples.count/2]*1.35))
      }
      if congested { delivery=max(delivery,observed) }
      if delivery > capacity {
        let weight = delivery > capacity*2.5 && !congested ? 0.80 : 0.23
        capacity += (min(delivery,capacity*5) - capacity)*weight
      } else if (stressed>1 || queue>0.18 || pathSamples.count>4) {
        let weight = queue>0.14 ? 0.85 : (stressed>1 ? 0.55 : 0.15)
        capacity += (max(delivery,observed)-capacity)*weight
      }
    }
    if queue>0.18 || stressed>=2 {
      let saturated=max(280_000,observed*1.04)
      capacity=min(capacity,max(previous*0.42,saturated))
    }
    capacity=min(2e9,max(280_000,capacity))
    let weak = constrained
    tune(immediate:false)
    if weak {
      reason=congested ? "drain" : capacity>previous*1.12 ? "recovery" : "paced"
      clean=calm
      pressure=stressed
    }
    return weak
  }
  var window: Int {
    let horizon = min(0.16, max(rtt, ackBudget))
    return max(3, min(12, Int(ceil(horizon * Double(fps))) + 2))
  }
  mutating func acknowledged(after elapsed: Double) {
    // A decode receipt includes delivery, decoding and the reverse control path.
    // Allow a bounded bandwidth-delay product. A compressed group of receipts
    // must not instantly shrink the window back to the local transport RTT.
    let sample = min(0.16, max(0, elapsed))
    ackBudget = sample >= ackBudget ? sample : 0.966 * ackBudget + 0.034 * sample
  }
  func excess(oldest: Double, latency: Double) -> Double {
    max(0, oldest - max(latency, ackBudget))
  }
  mutating func measure(
    bytes: Int, interval: Double, latency: Double, variation: Double, loss: Double, queue: Double,
    blocked: Double, moving: Bool, waiting: Double = 0
  ) {
    let observed = Double(bytes) * 8 / max(0.01, interval)
    let deliveredFPS=Double(pictureReceipts)/max(interval,0.01)
    if constrained && latency>0.045 && moving && (deliveredFPS<Double(fps)*0.66 || queue>0.11) {
      weakCadence+=1
    } else {weakCadence=max(0,weakCadence-1)}
    pictureReceipts=0
    throughput = throughput == 0 ? observed : 0.65 * throughput + 0.35 * observed
    let previous = rtt
    jitter = max(variation, abs(latency - previous) * 0.25 + jitter * 0.75)
    rtt = 0.8 * previous + 0.2 * latency
    if initialized && updatePath(observed:observed,latency:latency,queue:queue,waiting:waiting,
                                  blocked:blocked,loss:loss) { return }
    let stalled = queue > max(0.16, min(0.32, 2 * jitter)) && (waiting > 0.15 || bytes == 0)
    let debt = queue > max(0.055, min(0.12, 1.6 * jitter))
    let saturated = blocked > 0.2 || (debt && waiting > 0.20)
    // A retransmitted packet on an otherwise idle channel is a poor estimate
    // of capacity. Look for a sustained queue or actual contention as well.
    let lost = bytes > 24_000 && loss > 0.015 && (debt || blocked > 0.08 || waiting > 0.2)
    if saturated || lost || stalled {
      clean = 0
      pressure += 1
      reason = stalled ? "stall" : lost ? "loss" : blocked > 0.2 ? "send" : "backlog"
      guard pressure >= 2 || stalled || (lost && saturated) else { return }
      // A full sender buffer with continuous delivery gives a capacity
      // estimate. Avoid repeatedly cutting below a working payload rate.
      let measured = max(bps / 3, Int(throughput * 0.88))
      let limit = bytes > 24_000 && (debt || lost || blocked > 0.35) ? measured : bps
      let delivered = min(throughput, observed)
      let floor = !stalled && bytes > 24_000 ? min(bps, Int(delivered * 0.72)) : 0
      bps = max(650_000, floor, min(Int(Double(bps) * (stalled ? 0.52 : 0.74)), limit))
      if bps < 11_000_000 { fps = max(moving ? 30 : 18, fps - 10) }
      if pressure >= 4 && bps < 5_000_000 && fps <= 30 && pressure.isMultiple(of: 2) {
        level = min(4, level + 1)
      }
    } else {
      pressure = 0
      clean += 1
      reason = "steady"
      // A quiet desktop need not fill the link. Recover even if only a few
      // kilobytes of text are changing. Probe further when the image demands it.
      if clean >= 2 {
        let potential = min(Int(Int32.max / 2),max(reference,Int(throughput*1.35)))
        let ceiling = initialized ? min(potential,Int(capacity*0.68)) : potential
        if bps < ceiling {
          bps = min(ceiling, bps + max(750_000, bps / (bps < reference ? 5 : 12)))
          reason = bps < reference ? "recover" : "probe"
        }
        if !wasLimited && level > 0 && bps > 4_000_000 && clean.isMultiple(of: 2) { level -= 1 }
        if bps > 7_000_000 { fps = min(60, fps + 10) }
      }
    }
  }
}

// Detect a genuine 60 Hz capture cadence from monotonic host times. Reject
// faster sources, repeats and delayed catch-up. Never changes the display.
struct SourceCadence {
  private var previous = 0.0
  private var since = 0.0
  private var periods = 0
  private var lastSubmission = 0.0
  private var lastSentSample = 0.0
  mutating func observe(_ stamp: Double) {
    let delta = stamp - previous
    defer { previous = stamp }
    guard previous > 0, (0.012...0.022).contains(delta) else {
      periods = 0
      since = stamp
      return
    }
    if periods == 0 { since = previous }
    periods += 1
    if periods > 12 {
      since = previous - (previous-since)*10/Double(periods-1)
      periods = 11
    }
  }
  func canSend(at t: Double) -> Bool {
    guard periods >= 2, previous > lastSentSample, t >= previous,
          t-previous < 0.012, t-lastSubmission > 0.011 else { return false }
    let period = (previous-since)/Double(periods)
    return (0.0162...0.0172).contains(period)
  }
  mutating func submitted(at t: Double) {
    lastSubmission = t
    lastSentSample = previous
  }
}

// Choose a presentation time only when consecutive frames really arrive at
// 60 Hz. Use the client's monotonic display clock exclusively. This never
// queues a CPU task or holds a decoded picture across a gap or a new epoch.
struct PresentationCadence {
  // Only reserve a separate compositor slot when there are at least two
  // refresh opportunities per source frame (including 119.88 Hz displays).
  static func usesDeadlines(refreshHz: Int) -> Bool { refreshHz >= 119 }
  private var epoch: UInt64 = 0, frame: UInt64 = 0
  private var previous = 0.0, next = 0.0
  private var run = 0
  mutating func time(epoch e: UInt64, frame id: UInt64, now t: Double) -> Double? {
    let step = 1.0 / 60
    let interval = t - previous
    let consecutive = epoch == e && id == frame &+ 1 && (0.006...0.028).contains(interval)
    epoch = e
    frame = id
    previous = t
    guard consecutive, abs(next - t) < 0.009 else {
      run = 0
      next = t + step
      return nil
    }
    let target = next
    next += step
    run = min(2, run + 1)
    // Leave enough room for the fragment pass, while keeping a fixed phase
    // instead of mirroring variations in network and decoder completion.
    return run >= 2 ? target + 0.014 : nil
  }
}

// Only real decoded pictures are eligible. On an even link there is no
// extra queue. Keep the previous motion running until the first response
// is available. A pointer drag must never wait for a scheduled tick.
struct MotionPlayout<Pixel> {
  struct Sample {
    let pixel: Pixel, epoch: UInt64, id: UInt64, ready: Double
    var afterInput:UInt64=0
    var captured:Double=0
  }
  private let period = 1.0/60
  private var spare = [Sample]()
  private var due = 0.0, previous = 0.0, gap = -1.0, smoothUntil = 0.0
  private var pending: UInt64 = 0, expiry = 0.0
  private var lastEvent = -Double.infinity, interactiveUntil = -Double.infinity
  private var lastBurst = -Double.infinity, repeatingUntil = -Double.infinity
  private var forecast = GapForecast()
  private var lastPresentation = -Double.infinity
  private var extended = false
  private var extraTick = false
  private var steadyFrames = 0
  private var lastLong = -Double.infinity
  private var runLength = 0, fastSamples = 0

  // Some links deliver several frames together at short intervals.
  // Keep the tail of a burst briefly, only after repeated evidence.
  // A new interaction or a return to normal cadence wins immediately.
  private func shortBurst(_ t:Double) -> Bool {
    runLength >= 3 && fastSamples >= 4 && t-lastLong <= 0.112 &&
      t-lastEvent > 0.24 && pending == 0 && steadyFrames < 4 && t < smoothUntil
  }
  private(set) var last: UInt64 = 0
  private var generation: UInt64 = 0
  var deadline: Double? { spare.isEmpty ? nil : due }
  var depth: Int { spare.count }

  mutating func input(_ id: UInt64, at t: Double, tracking: Bool = false) -> Sample? {
    lastLong = -Double.infinity
    runLength = 0; fastSamples = 0
    if tracking || t - lastEvent < 0.060 { interactiveUntil = t + 0.080 }
    lastEvent = t
    pending = id
    expiry = t+0.48
    // Cancel even an already scheduled extra refresh. A drag, scroll, or
    // pointer update must never wait for a timer from the previous state.
    let wasExtended = extended
    extended = false
    if wasExtended { due = lastPresentation + period }
    guard t < interactiveUntil else {
      if spare.count > 3 { spare.removeFirst(spare.count-3) }
      if wasExtended { return take(at:t) }
      return nil
    }
    guard let tail = spare.last else { return nil }
    return immediate(tail,at:t)
  }

  private mutating func immediate(_ s: Sample, at t: Double) -> Sample {
    spare.removeAll(keepingCapacity:true)
    extended = false
    extraTick = false
    lastPresentation = t
    last = s.id
    due = t + period
    return s
  }
  mutating func take(at t: Double) -> Sample? {
    guard !spare.isEmpty, t + 0.00035 >= due else { return nil }
    let limit = capacity(at:t)
    while spare.count > 1 && (spare.count > limit ||
          t - spare[0].ready >= period*Double(limit-1) + 0.004) {
      spare.removeFirst()
    }
    // At most one extra display tick, and only with a recent real frame.
    // The caller's one-shot timer drains this even if the stream stops here.
    let passive = t - lastEvent > 0.65 && t < repeatingUntil
    let horizon = lastPresentation + period * 2
    let short=shortBurst(t)
    if !extended, spare.count == 1, (short || canSpread(at:t)),
       t > lastPresentation + 0.003, t < horizon - 0.0004,
       t - spare[0].ready < (short ? 0.065 : (passive ? 0.055 : 0.021)) {
      extended = true
      extraTick = true
      due = horizon
      return nil
    }
    extended = false
    lastPresentation = t
    let next = spare.removeFirst()
    last = next.id
    due = min(t+period+0.00030, max(t-period*0.04,due)+period)
    return next
  }
  // The queue only uses pictures that have arrived already. One extra
  // refresh is useful during unattended video with recurrent jitter.
  private func capacity(at t:Double) -> Int {
    let passive = t - lastEvent > 0.65 && t < repeatingUntil
    // Holding an already decoded picture in the queue doesn't change the
    // input deadline. Only take() may extend a tick, never during input.
    if shortBurst(t) {return 5}
    return passive || (t >= interactiveUntil && forecast.covers(t)) ? 4 : 3
  }
  private func canSpread(at t: Double) -> Bool {
    steadyFrames < 4 && pending == 0 && t >= interactiveUntil && t < smoothUntil && forecast.covers(t)
  }
  mutating func offer(_ pixel: Pixel, epoch: UInt64, id: UInt64, afterInput: UInt64,
                      at t: Double, bypass: Bool, superseded: Bool, captured:Double=0) -> Sample? {
    if generation != epoch {
      self = MotionPlayout()
      generation = epoch
    }
    guard id > (spare.last?.id ?? last) else { return nil }
    let interval = t-previous
    if previous > 0 {
      // A repair bypasses this queue but its arrival is still evidence
      // of a transport gap within the current stream.
      if interval > 0.205 {
        lastLong = -Double.infinity
        runLength = 0
        fastSamples = 0
      } else if interval > 0.065 {
        runLength = t-lastLong <= 0.250 ? min(3,runLength+1) : 1
        lastLong=t
        fastSamples=0
      } else if interval < 0.012 && t-lastLong <= 0.065 {
        fastSamples=min(4,fastSamples+1)
      }
      // A real interruption consumes the extra tick. If it never happens,
      // return to the newest picture after four regular decode intervals.
      if interval > 0.040 { extraTick = false }
      steadyFrames = abs(interval - period) <= 0.0015 ? min(4, steadyFrames + 1) : 0
      if interval > 0.650 {
        forecast = GapForecast()
      } else if bypass || interval > 0.30 {
        forecast.discardIssued()
      } else {
        forecast.observe(previous:previous, at:t)
      }
      if interval > 0.30 {
        smoothUntil = 0; gap = -1
        lastBurst = -Double.infinity; repeatingUntil = -Double.infinity
      }
      else if interval > 0.032 { gap = t }
      else if interval < 0.011 && t-gap < 0.105 {
        smoothUntil = t+0.75
        if lastBurst != gap {
          if gap - lastBurst < 0.75 { repeatingUntil = t+0.75 }
          lastBurst = gap
        }
      }
    }
    previous = t
    let sample = Sample(pixel:pixel,epoch:epoch,id:id,ready:t,afterInput:afterInput,captured:captured)
    let response = pending != 0 && afterInput >= pending && t <= expiry
    if afterInput >= pending || t > expiry { pending = 0 }
    if bypass || response || (extraTick && steadyFrames == 4) || t < interactiveUntil || t >= smoothUntil {
      guard bypass || response || !superseded else { return nil }
      return immediate(sample,at:t)
    }
    spare.append(sample)
    while spare.count > capacity(at:t) { spare.removeFirst() }
    // A second picture arrived while waiting. Release the first now.
    if extended && spare.count > 1 && t < due { due = t }
    return take(at:t)
  }
}

// Learn the spacing between the ends of recent decoder gaps. The input is
// the local decode clock only. No host time or assumed radio cycle is used.
struct GapForecast {
  private var ends = [Double]()
  private var lengths = [Double]()
  private var upcoming = [Double]()
  private var lastIssued = -Double.infinity

  mutating func discardIssued() {
    upcoming.removeAll(keepingCapacity: true)
    lastIssued = -Double.infinity
  }

  func covers(_ t: Double) -> Bool {
    upcoming.contains { t >= $0 - 0.033 && t <= $0 + 0.050 }
  }

  @discardableResult
  mutating func observe(previous: Double, at t: Double) -> Double? {
    let gap = t - previous
    guard gap > 0 else { return nil }
    if gap > 0.650 {
      self = GapForecast()
      return nil
    }
    if let first = upcoming.first, t > first + 0.050 {
      upcoming.removeAll { t > $0 + 0.050 }
    }
    guard gap > 0.060 else { return nil }
    ends.removeAll { previous - $0 > 11 }
    guard gap <= 0.185 else { return nil }
    if ends.count == 25 { ends.removeFirst() }
    if lengths.count == 19 { lengths.removeFirst() }
    ends.append(t)
    lengths.append(gap)
    guard let cycle = recurrence() else { return nil }
    // Require another recent gap on this phase. A late or unrelated
    // observation cannot change any deadline that we already published.
    let votes: [Double] = ends.compactMap { end in
      let periods = ((t - end) / cycle).rounded(.toNearestOrEven)
      let aligned = end + periods * cycle
      return periods < 5 && abs(aligned - t) <= 0.020 ? aligned + cycle : nil
    }
    guard votes.count >= 2 else { return nil }
    let next = Self.median(votes.sorted()[...]) - Self.median(lengths.sorted()[...])
    guard next - t >= 0.090, next - lastIssued >= 0.060 else { return nil }
    lastIssued = next
    upcoming.append(next)
    return next
  }

  private static func median(_ sorted: ArraySlice<Double>) -> Double {
    let middle = sorted.startIndex + sorted.count / 2
    return sorted.count.isMultiple(of: 2)
      ? (sorted[middle - 1] + sorted[middle]) * 0.5 : sorted[middle]
  }

  // Only run on a gap, with at most 25 timestamps and 300 differences.
  private func recurrence() -> Double? {
    guard ends.count >= 8, let newest = ends.last else { return nil }
    var offsets = [Double]()
    offsets.reserveCapacity(ends.count * (ends.count - 1) / 2)
    for index in ends.indices {
      for later in ends[(index + 1)...] {
        let distance = later - ends[index]
        if distance >= 1.900 { break }
        if distance > 0.280 { offsets.append(distance) }
      }
    }
    offsets.sort()
    var left = 0, best = 0..<0
    for i in offsets.indices {
      while offsets[i] - offsets[left] > 0.036 { left += 1 }
      if i + 1 - left > best.count { best = left..<(i + 1) }
    }
    guard best.count >= 5 else { return nil }
    let center = Self.median(offsets[best])
    let eligible = ends.prefix { $0 + center <= newest + 0.020 }.count
    guard best.count * 4 >= 3 * eligible else { return nil }
    let clustered = offsets.filter { abs($0 - center) <= 0.020 }
    return clustered.isEmpty ? nil : Self.median(clustered[...])
  }
}
