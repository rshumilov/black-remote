import Foundation

struct DatagramRecovery {
  private var failures = 0
  private var previous = -Double.infinity
  mutating func retry(after time: Double) -> Double {
    // A lost Wi-Fi burst should not disable datagrams for the rest of a call.
    // Increase cooldown only for repeatedly failing probes with live TLS.
    if time - previous > 36 { failures = 0 }
    previous = time
    let delay = [0.11, 0.50, 2.0, 7.0, 24.0][min(failures, 4)]
    failures = min(4, failures+1)
    return time+delay
  }
  // Replace the first regular retry with four early path checks. Only
  // if TLS has also stalled can the bounded second half be useful.
  static let quickIntervals = [0.04,0.04,0.04,0.04,0.06,0.08,0.10,0.12]
  static let firstGroup = 4
  static func probeDelay(sent: Int, quick: Bool) -> Double {
    if quick && sent < quickIntervals.count { return quickIntervals[sent] }
    let index = max(0, sent - (quick ? quickIntervals.count : 1))
    return [0.14,0.28,0.65,2.0,8.0,20.0][min(index,5)]
  }
  static func probeAllowed(sent: Int, started: Double, lastCredit: Double, now: Double) -> Bool {
    sent < quickIntervals.count && now-started <= 0.65 &&
      (sent < firstGroup || lastCredit<=started)
  }
  mutating func stable() { failures = 0 }
  static func expired(sinceCredit age: Double, controlAge: Double, rtt: Double) -> Bool {
    // During a bidirectional pause no observation distinguishes the two
    // paths. Give queued receipts a chance to arrive before changing lanes.
    let threshold = min(1.1,max(0.32,rtt*2.6+0.1))
    return age > threshold && (controlAge < threshold*0.55 || age > max(1.15,threshold*2))
  }
}

// A reference refresh sent through TLS can arrive after its UDP children.
// Keep just one such picture. A specific authenticated request may claim
// it once while the same epoch is live and bandwidth permits a second copy.
struct ReferenceBackup {
  private var saved: (epoch:UInt64,id:UInt64,time:Double,bytes:Data)?
  mutating func remember(_ data:Data, epoch:UInt64, id:UInt64, at t:Double) {
    saved = nil
    guard epoch>0, id>0, !data.isEmpty, data.count<=MediaPacket.maxSize else { return }
    saved = (epoch,id,t,data)
  }
  mutating func expire(_ t:Double, through id:UInt64 = 0) {
    if let v = saved, id>=v.id || t-v.time > 0.22 { saved=nil }
  }
  mutating func claim(_ id:UInt64, epoch:UInt64, at t:Double, budget:Int) -> Data? {
    expire(t)
    guard let v=saved, v.epoch==epoch, v.id==id, t>=v.time,
          MediaPacket.cost(v.bytes.count,protected:true)<=budget else { return nil }
    saved=nil
    return v.bytes
  }
}

// The control connection owns negotiation, credits and repair. A datagram
// is never interpreted as a command, keystroke or access grant.
final class MediaSender {
  private struct Pending {
    let time: Double, bytes: Data, disposable: Bool, serialization: Double
    var retried = false
  }
  private var peer: MediaPort?
  private var epoch: UInt64 = 0, challenge: UInt64 = 0
  private var recent = [UInt64:Pending]()
  private var backup = ReferenceBackup()
  private var lastRepeat = -Double.infinity
  private var nextProbe = 0.0, probes = 0, cooldown = 0.0, protectedUntil = 0.0
  private var probeTimer:DispatchWorkItem?
  private var rapid=false, interruption=0.0
  var fastPath:(()->Bool)?
  var returned:(()->Void)?
  private var lastRequest = 0.0, cycle = 0.0, lastCredit = 0.0
  private var badIntervals = 0, demands = 0
  private var monitor: DispatchWorkItem?
  private var checkID: UInt64 = 0, creditDelay = 0.17
  private var rhythm = PathRhythm()
  private var retry = DatagramRecovery()
  private var provedAt = 0.0
  private var probingBackup = false
  private(set) var returnProof: Double?
  var counts: MediaPort.Counts { peer?.stats ?? MediaPort.Counts() }
  private(set) var ready = false
  private(set) var datagrams = 0, reliable = 0, bytes = 0, retransmits = 0, fallbacks = 0
  private(set) var repairs = 0, replaced = 0
  var offer: UInt16? { peer?.port }
  var recover: (() -> Void)?
  var verify: ((UInt64) -> Void)?
  var negotiated: Bool { peer != nil }
  var path: String { ready ? "udp" : "tls" }
  var soundReceived: ((Data,UInt64)->Void)? {
    get {peer?.soundReceived}
    set {peer?.soundReceived=newValue}
  }
  func sound(_ payload:Data,epoch e:UInt64)->Bool {
    ready && epoch==e && peer?.sound(payload,epoch:e)==true
  }

  init?(_ route: Route) {
    guard let endpoint = MediaPort(route,host:true) else { return nil }
    peer = endpoint
    endpoint.proved = { [weak self] n in
      guard let self, self.epoch != 0, n == self.challenge, n != 0 else { return }
      self.challenge = 0
      self.probeTimer?.cancel()
      self.probeTimer=nil
      self.ready = true
      self.probes = 0
      self.cycle = now()
      self.provedAt = self.cycle
      if self.probingBackup {
        self.returnProof = self.provedAt
        self.probingBackup = false
        if self.rapid {self.returned?()}
      }
      self.rapid=false
    }
    endpoint.failed = { [weak self] in
      guard let self, self.ready else { return }
      self.fallback(now())
    }
  }
  func connect(_ request: Control, ticket: String) -> Bool {
    guard let port = request.mediaPort, let salt = request.mediaSalt,
          peer?.connect(port,ticket:ticket,salt:salt) == true else { close(); return false }
    return true
  }
  func close() {
    pause()
    peer?.close()
    peer = nil
  }
  func retire() {
    backup = ReferenceBackup()
    peer?.cancelOutput()
    monitor?.cancel()
    monitor = nil
    checkID = 0
    recent.removeAll()
  }
  func pause() {
    probeTimer?.cancel()
    probeTimer=nil
    rapid=false
    peer?.activate(0)
    retire()
    ready = false
    epoch = 0
    challenge = 0
    probes = 0
    badIntervals = 0
    demands = 0
    lastRequest = 0
    returnProof = nil
    probingBackup = false
    rhythm = PathRhythm()
  }
  func start(_ e: UInt64) {
    epoch = e
    peer?.activate(e)
    nextProbe = cooldown
    lastCredit = now()
    check(lastCredit, rtt:0.05)
  }
  private func fallback(_ t: Double) {
    let lost = !recent.isEmpty
    fallbacks += 1
    ready = false
    cooldown = retry.retry(after:t)
    probingBackup = true
    returnProof = nil
    // Only an isolated interruption of a previously verified fast path
    // gets early probes. Keep the usual backoff for a blocked path.
    rapid = lost && cooldown-t<0.2 && t-lastCredit<0.37 && fastPath?()==true
    interruption = t
    nextProbe = rapid ? t+DatagramRecovery.probeDelay(sent:0,quick:true) : cooldown
    challenge = 0
    probes = 0
    retire()
    scheduleProbe()
    if lost { requestRefresh(t) }
  }
  private func scheduleProbe() {
    probeTimer?.cancel()
    probeTimer=nil
    guard rapid,probes<DatagramRecovery.quickIntervals.count,!ready,probingBackup,epoch>0 else {return}
    let due=nextProbe,e=epoch
    let work=DispatchWorkItem { [weak self] in
      guard let self,self.epoch==e,!self.ready,self.probingBackup,self.nextProbe==due else {return}
      self.probeTimer=nil
      let stamp=now()
      guard DatagramRecovery.probeAllowed(sent:self.probes,started:self.interruption,
                                          lastCredit:self.lastCredit,now:stamp),
            self.fastPath?()==true else {
        self.rapid=false
        self.probes=min(self.probes,1)
        self.nextProbe=max(self.nextProbe,self.cooldown,stamp+0.08)
        return
      }
      self.probe(at:stamp)
    }
    probeTimer=work
    DispatchQueue.main.asyncAfter(deadline:.now()+max(0.001,due-now()),execute:work)
  }
  private func probe(at t:Double) {
    guard let peer,epoch != 0,!ready else {return}
    if probes==0 {challenge=UInt64.random(in:1 ... .max)}
    peer.probe(epoch,challenge:challenge)
    probes+=1
    nextProbe=t+DatagramRecovery.probeDelay(sent:probes,quick:rapid)
    scheduleProbe()
  }
  private func requestRefresh(_ t: Double) {
    lastRequest = t
    retire()
    repairs += 1
    recover?()
  }
  func consumeReturn() { returnProof = nil }
  func check(_ t: Double, rtt: Double, controlAge: Double = 0) {
    guard peer != nil, epoch != 0 else { return }
    backup.expire(t)
    creditDelay = min(0.48,max(0.068,rtt*1.40 + 0.046))
    if !ready {
      if t>=nextProbe && probeTimer==nil {probe(at:t)}
      return
    }
    if t - cycle >= 1 {
      // Isolated losses are cheap to repair. Persistent damage should not
      // force the decoder into a sequence of increasingly expensive IDRs.
      badIntervals = demands >= 4 ? badIntervals + 1 : max(0,badIntervals-1)
      demands = 0
      cycle = t
      if badIntervals >= 2 { badIntervals = 0; fallback(t); return }
    }
    guard let oldest = recent.values.map(\.time).min(),
          DatagramRecovery.expired(sinceCredit:t-max(oldest,lastCredit),
                                   controlAge:controlAge,rtt:rtt) else { return }
    // No later ID may exist on a static desktop. A one-way black hole,
    // including loss of the very last delta, must not strand that image.
    fallback(t)
  }
  // Avoid declaring a radio pause to be a UDP failure. Ask on the still
  // responsive TLS channel whether an old datagram is actually missing.
  private func arm() {
    guard monitor == nil, checkID == 0, let first = recent.keys.min(), let item = recent[first] else { return }
    let e = epoch
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.ready, self.epoch == e else { return }
      self.monitor = nil
      guard let id = self.recent.keys.min(), let packet = self.recent[id] else { return }
      guard now() - packet.time >= self.creditDelay + packet.serialization - 0.001 else { self.arm(); return }
      self.checkID = id
      self.verify?(id)
    }
    monitor = work
    let due = item.time + creditDelay + item.serialization
    DispatchQueue.main.asyncAfter(deadline:.now()+max(0.001,due-now()),execute:work)
  }
  func absent(_ id: UInt64) {
    guard id > 0, checkID == id, ready, recent[id] != nil else { return }
    fallback(now())
  }
  func rate(_ desired: Int, at time: Double, pixels: Int) -> Int {
    rhythm.rate(desired,at:time,pixels:pixels)
  }

  // Return the complete byte charge, including protection and IP/UDP
  // headers. The existing byte and frame budgets apply to both transports.
  func send(_ image: Data, _ frame: Picture, reliableOnly: Bool, at t: Double,
            capacity: Double, opening: Bool = false) -> Int? {
    if frame.intra || frame.recovery { backup = ReferenceBackup() }
    let initial = opening && frame.intra && frame.codec == .hevc && frame.parent == 0 &&
      !frame.disposable && !frame.recovery && !frame.isRegion &&
      Picture.validHEVCSetup(frame.params) && recent.isEmpty
    guard ready, let peer, epoch == frame.epoch, !reliableOnly, !frame.intra || initial,
          image.count <= MediaPacket.maxSize, recent.count < 12 else {
      if frame.recovery, !frame.intra, epoch == frame.epoch {
        backup.remember(image, epoch:epoch, id:frame.id, at:t)
      }
      reliable += 1
      return nil
    }
    let expendable=frame.maySupersede
    let protect = initial || frame.recovery || (!expendable && MediaPacket.count(image.count) >= 5)
      || (t < protectedUntil && MediaPacket.count(image.count) >= 3)
    let cost = MediaPacket.cost(image.count,protected:protect)
    // A TLS probe can overtake a large picture on a narrow downlink.
    // Allow for the work on the wire before deciding the picture is lost.
    let extra = capacity > 0 ? min(0.32, max(0,Double(cost)*8/capacity-0.022)) : 0
    recent[frame.id] = Pending(time:t,bytes:image,disposable:expendable,serialization:extra)
    // The initial picture has its own bounded reliable retry. A probe for
    // a later missing dependency cannot establish that this IDR arrived.
    if !initial {arm()}
    datagrams += 1
    bytes += cost
    peer.send(image,epoch:epoch,id:frame.id,protected:protect,
              maySkip:expendable,pace:rhythm.pace(at:t))
    return cost
  }
  func countReliableOpening() { reliable += 1 }
  func acknowledged(_ id: UInt64, at t: Double) {
    backup.expire(t,through:id)
    if let item = recent[id] {
      rhythm.credit(t,after:t-item.time)
      if t-provedAt > 8 && badIntervals == 0 { retry.stable() }
    }
    lastCredit = t
    for key in recent.keys where key <= id {
      if let old = recent.removeValue(forKey:key), key < id, old.disposable { replaced += 1 }
    }
    if id >= checkID { checkID = 0 }
    arm()
  }
  func requested(_ m: Control, at t: Double, rtt: Double, repeatBudget:Int) -> Int {
    guard ready, m.epoch == epoch, epoch > 0, let peer,
          t - lastRequest > 0.015 else { return 0 }
    let parts = m.fragments ?? []
    if parts.isEmpty, t-lastRepeat >= 0.45, rtt<0.065,
       let data=backup.claim(m.id,epoch:epoch,at:t,budget:repeatBudget) {
      let cost=MediaPacket.cost(data.count,protected:true)
      lastRepeat=t
      lastRequest=t
      retransmits+=1
      bytes+=cost
      peer.send(data,epoch:epoch,id:m.id,protected:true,pace:rhythm.pace(at:t))
      return cost
    }
    guard var item = recent[m.id], !item.disposable else { return 0 }
    let n = MediaPacket.count(item.bytes.count)
    guard parts.count <= min(24,n), Set(parts).count == parts.count,
          parts.allSatisfy({ Int($0) < n }) else { return 0 }
    protectedUntil = t + 1.8
    demands += 1
    if !item.retried, (!parts.isEmpty && (n <= 8 || parts.count*2 <= n)) || n <= 5,
       t-item.time <= max(0.105,rtt*1.4 + 0.07) {
      lastRequest = t
      item.retried = true
      recent[m.id] = item
      let cost = parts.isEmpty ? MediaPacket.cost(item.bytes.count,protected:false) :
        parts.reduce(0) { $0 + MediaPacket.overhead + min(MediaPacket.chunk,item.bytes.count-Int($1)*MediaPacket.chunk) }
      bytes += cost
      retransmits += 1
      peer.send(item.bytes,epoch:epoch,id:m.id,protected:false,parts:parts.isEmpty ? nil : parts)
      return cost
    }
    requestRefresh(t)
    return 0
  }
}

// An idle or consistently fast connection keeps the full video budget.
// A burst of delayed receipts on an otherwise fast path calls for smaller
// changes per frame. Resolution, keyframes and still refinements are left
// alone. Re-open the budget gradually after the last late burst.
struct PathRhythm {
  private var best = 1.0
  private var previous = -2.0
  private var until = 0.0
  mutating func credit(_ time: Double, after delay: Double) {
    guard delay.isFinite, delay >= 0 else { return }
    best = min(delay,best+0.00001)
    guard best < 0.045, delay-best > 0.046, time-previous > 0.055 else { return }
    if time-previous < 1.5 || delay-best > 0.16 { until = time+3 }
    previous = time
  }
  func rate(_ requested: Int, at time: Double, pixels: Int) -> Int {
    guard until > 0, time < until+2 else { return requested }
    let limit = max(14_000_000,pixels*4)
    let fraction = max(0,time-until)*0.5
    return min(requested,limit+Int(Double(max(0,requested-limit))*fraction))
  }
  // Seconds per packet. Batches of eight provide a high burst rate on a
  // stable path and bound queue pressure when acknowledgements bunch up.
  func pace(at time: Double) -> Double {
    if until > time { return 0.000092 }
    return 0.000046
  }
}

// Arrival order and decode order can differ. Only discard frames that the
// encoder explicitly declared independent of all subsequent pictures.
// A refresh may skip a missing chain only from a decoded common reference.
struct MediaOrder {
  struct Sample {
    let frame: Picture, received: Double, size: Int
    var udp = false
  }
  private var waiting = [UInt64:Sample]()
  private(set) var base: UInt64 = 0, last: UInt64 = 0, key: UInt64 = 0
  // A temporary crop may reference an earlier crop. A complete desktop
  // picture only depends on base, even if a crop packet is missing.
  private var cropBase:UInt64=0
  private(set) var skipped = 0
  var count: Int { waiting.count }
  var missing: UInt64? {
    // A newer refresh can retire an older gap before the refresh itself
    // arrives. Follow the newest candidate to its first missing parent.
    var node = waiting.values.max(by: { $0.frame.id < $1.frame.id })?.frame
    while let f = node, !f.intra, !f.recovery, f.parent > base, f.parent < f.id {
      guard let earlier=waiting[f.parent] else { return f.parent }
      node=earlier.frame
    }
    while let f=node,f.parent==base,let part=f.regionDependency,
          part.reference>last,part.reference<f.id {
      guard let earlier=waiting[part.reference] else{return part.reference}
      node=earlier.frame
    }
    return nil
  }
  mutating func insert(_ sample: Sample) {
    let pic = sample.frame
    guard pic.id > last, waiting[pic.id] == nil else { return }
    if pic.intra {
      waiting = waiting.filter { $0.key > pic.id }
    } else if pic.parent < key || (!pic.recovery && pic.parent < base) {
      skipped += 1
      return
    }
    if waiting.count >= 12 {
      if let older = waiting.keys.filter({waiting[$0]?.frame.maySupersede == true}).min() {
        waiting.removeValue(forKey:older)
        skipped += 1
      } else if !pic.intra && !pic.recovery {
        return
      } else if let older = waiting.keys.min() {
        waiting.removeValue(forKey:older)
      }
    }
    waiting[pic.id] = sample
  }
  mutating func next() -> Sample? {
    var selected: Sample?
    for value in waiting.values {
      let frame = value.frame
      guard frame.intra || frame.parent == base ||
              (frame.recovery && frame.parent >= key && frame.parent <= base) else { continue }
      if let d=frame.regionDependency,d.reference != 0 && d.reference != cropBase {
        // Reject a missing earlier crop only after the regular repair
        // window. A full frame or fresh crop key bypasses this dependency.
        if d.reference>last && d.reference<frame.id {continue}
        // A stale or malformed chain is sent through validation once;
        // RegionVideoDecoder will decline it without displaying pixels.
      }
      if selected == nil || frame.id > selected!.frame.id { selected = value }
    }
    guard let selected else { return nil }
    let frame = selected.frame
    last = frame.id
    if frame.intra { key = last }
    if !frame.disposable { base = last;cropBase=0 }
    else if frame.regionDependency?.needed==true {cropBase=last}
    let old = waiting.count
    waiting = waiting.filter { $0.key > last }
    skipped += old - waiting.count - 1
    return selected
  }
}
