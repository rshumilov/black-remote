import AppKit
import CoreImage
import Metal
import QuartzCore

// Record only a relative displacement, sequence and time, and only for
// an actual primary drag. Plain clicks, text and other buttons are omitted.
private final class OutgoingDragMeter {
  private struct Record {
    let epoch:UInt64,id:UInt64,at:Double,age:Double,x:Double,y:Double
  }
  private var press:Record?
  private(set) var moving=false
  private static let writer=DispatchQueue(label:"remote.drag.telemetry",qos:.utility)
  private static let output:FileHandle? = {
    let url=FileManager.default.temporaryDirectory.appendingPathComponent("BlackRemote-\(getpid())-drag.csv")
    let fd=open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
    guard fd>=0 else{return nil}
    let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    do{try f.write(contentsOf:Data("now,epoch,id,press,kind,age,dx,dy\n".utf8))}catch{return nil}
    return f
  }()
  private let handle:FileHandle
  private var lines=0
  init?() {
    guard CommandLine.arguments.contains("--stream-statistics"),let log=Self.output else{return nil}
    handle=log
  }
  func reset(){press=nil;moving=false}
  private func write(_ r:Record,about p:Record,kind:Int) {
    guard lines<864_000 else{return}
    lines+=1
    let file=handle
    Self.writer.async {
      let row="\(r.at),\(r.epoch),\(r.id),\(p.id),\(kind),\(r.age),\(r.x-p.x),\(r.y-p.y)\n"
      try? file.write(contentsOf:Data(row.utf8))
    }
  }
  func sent(_ s:Stroke,_ e:UInt64,_ i:UInt64,_ age:Double) {
    guard s.button==0,(s.action == .down || s.action == .drag || s.action == .up) else{return}
    let r=Record(epoch:e,id:i,at:now(),age:age,x:s.x,y:s.y)
    if s.action == .down {press=r;moving=false;return}
    guard let p=press,p.epoch==e,p.id<i else{reset();return}
    if s.action == .up {
      if moving {write(r,about:p,kind:3)}
      reset()
    } else {
      if !moving {write(p,about:p,kind:1);moving=true}
      write(r,about:p,kind:2)
    }
  }
}

// Decide after decoding and acknowledging the sample. References must
// reach the decoder even when a blocked link delivers them in a burst.
enum FrameDelivery {
  static func superseded(id:UInt64, newest:UInt64, intra:Bool, live:Bool,
                         sinceDelivery:Double, extraTransit:Double?) -> Bool {
    // The current tail can become a still image at any time. Keep the
    // first image after a reset and any new keyframe, including resizes.
    guard live, !intra, id < newest else {return false}
    if sinceDelivery < 1.0 / 60 {return true}
    guard let extraTransit, extraTransit.isFinite else {return false}
    // Bound the wait even if a slow decoder is continuously behind.
    return sinceDelivery < 0.16 && extraTransit > 0.020
  }
}

// Keep the stream alive while the same AppKit window moves between Spaces.
final class Viewer {
  private let route: Route, key: Data,
    decodeQueue = DispatchQueue(label: "remote.decode", qos: .userInteractive)
  private let activity = StreamActivity()
  private var control: PipeLink?, video: PipeLink?, timer: Timer?, decoder = RegionDecoder()
  // Accessed only on main. Retain the parameter sets of a successfully
  // decoded real IDR, never a picture, decoder or control state.
  private static var lastHEVC:(Desktop,[Data])?
  private static let setupQueue=DispatchQueue(label:"remote.decoder.setup",qos:.userInitiated)
  private var preparedParameters:[Data]?
  private var acceptsRegions = false
  private(set) var decodedRegions=0
  private var media: MediaPort?, salt: Data?
  private var acceptsSound=false
  private var sound:ViewerSound?
  var soundFocused:(()->Bool)?
  func updateSound() {
    guard acceptsSound,running,videoBound,visible,epoch>0,confirmed==visibilityID,
      phase == .live,(hasFrame || sound != nil),let control,!control.closed,
      now()-stampAt<1.25,soundFocused?()==true else {stopSound();return}
    if sound==nil {sound=ViewerSound(epoch:epoch,link:control,media:media)}
    sound?.tick()
  }
  func stopSound() {
    let old=sound
    sound=nil
    if old != nil,SoundTrace.enabled {
      let flags=(visible ? 1:0) | (phase == .live ? 2:0) | (hasFrame ? 4:0) |
        (running ? 8:0) | (soundFocused?()==true ? 16:0)
      SoundTrace.note(32,flags,Int(min(9999,max(0,now()-stampAt)*1000)))
    }
    old?.stop()
  }
  private var order = MediaOrder(), decodedBase: UInt64 = 0
  private var missingTask: DispatchWorkItem?, missingID: UInt64 = 0, requests = 0
  private(set) var udpReceived = 0, fecRepairs = 0, repairRequests = 0
  private(set) var path = "tls"
  var mediaCounts: MediaPort.Counts { media?.stats ?? lastCounts }
  private var lastCounts = MediaPort.Counts()
  private var fastRepair: (id: UInt64, time: Double)?
  private var running = false, stamp = 0.0, stampAt = 0.0
  private var lastMotionProbe = -Double.infinity
  private var pressedWindow: UInt64 = 0
  private var checkedWindow: UInt64 = 0
  private var checkedAt = -Double.infinity
  private var queriedAt = -Double.infinity
  private var gripQuery: (press: UInt64, timestamp: Double, suspended: Bool)?
  var gripping: (() -> Bool)?
  private var videoReady = false, videoBound = false
  private var joinTicket: String?
  private var lastOutputID: UInt64 = 0
  private var firstReceive = 0.0
  private var sampleRTT = Double.infinity, offset = 0.0, sampledAt = 0.0
  private var motionRTT = 0.0
  var motionBackedUp: Bool { (control?.pending ?? 0) >= 3 }
  var motionInterval: Double {
    // On a clear path, the upper bound is four positions per 60 Hz frame.
    // Keep room for discrete input when the control path is slowing down.
    if now()-stampAt > 0.32 || (control?.pending ?? 0) > 1 { return 1.0/60 }
    if motionRTT > 0.070 { return 1.0/120 }
    return 1.0/240
  }
  struct Timing {
    let epoch:UInt64,id:UInt64
    let received:Double,hostCapture:Double,hostSend:Double
    let offset:Double,rtt:Double,bytes:Int
    var udp = false
    var region = false
    var independent = false
    var afterInput:UInt64 = 0
    var admitted:Double = 0
  }
  var timing: ((Timing) -> Void)?
  var launchClock: ((Double,Double,Double,Bool)->Void)?
  var decompressed: ((UInt64,UInt64,Double) -> Void)?
  private var earlyKeyframe: (UInt64, Data)?
  private var visibilityID: UInt64 = 0, confirmed: UInt64 = 0
  // Only an authenticated state on the current foreground link can
  // offer system login. Never accept a URL from an incoming message.
  var screenSharingURL: URL? {
    #if BR_DUPLEX && !BR_LOCAL_BLACK
    guard running, phase == .locked, visible, confirmed == visibilityID,
          epoch != 0, control?.closed == false, route.host == Route.production.host,
          route.port == Route.production.port else { return nil }
    return URL(string: "vnc://\(Route.production.host)")
    #else
    return nil
    #endif
  }
  private var foregroundSince = 0.0
  private var awaitingPictureAt: Double?
  private var askedForPicture = false
  // The user may still be confirming storage of a newly authenticated key.
  // Keep the transport heartbeat active without expiring an unshown frame.
  var waitingForKeychain = false {
    didSet { if oldValue && !waitingForKeychain && !hasFrame { awaitPicture() } }
  }
  private func awaitPicture() {
    awaitingPictureAt = visible && phase == .live ? now() : nil
    askedForPicture = false
  }
  private(set) var visible = true
  private(set) var authenticationFailures = 0
  #if MENU_TEST
    private(set) var backgroundPings = 0
  #endif
  // Never use the decoder queue as a reason to tear down a healthy
  // control channel. Every work item belongs to exactly one generation.
  private var pending = [UInt64: DispatchWorkItem]()
  private var admission: DispatchWorkItem?
  private var submittedAt=[UInt64: Double]()
  private var awaitingIDR = false, requiredFrame: UInt64 = 0
  private var lastDelivered = 0.0, lastError = 0.0, lastDecodeProgress = 0.0
  // A stalled path can deliver many different capture times in one read.
  // Still decode every required parent. Prefer the most recent completed
  // picture before the next display slot, even after a long silence.
  private var admittedTail:(arrival:Double,capture:Double,after:UInt64)?
  private var burstTail:(pixel:CVPixelBuffer,id:UInt64,after:UInt64,capture:Double)?
  private var burstTimer:DispatchWorkItem?
  private var burstUntil=0.0
  private(set) var burstReplaced=0,burstExpired=0,burstCoalesced=0
  private(set) var refreshes = 0, skipped = 0, peakDepth = 0, biggestIDR = 0
  var refreshing: (() -> Void)?
  var clickSent: ((UInt64,Double) -> Void)?
  var windowCandidate: ((UInt64,UInt64,DragBounds) -> Void)?
  var windowConfirmed: ((UInt64,UInt64,DragBounds) -> Void)?
  var windowInvalidated: ((UInt64,UInt64) -> Void)?
  var windowLanding: ((UInt64,UInt64,Bool,Double?) -> Void)?
  var resetKeys: (() -> Void)?
  private var inputLayout: String?
  func followLayout(_ name: String?) {
    let source = name.flatMap { KeyboardSource.known.contains($0) ? $0 : nil }
    guard visible, confirmed == visibilityID, phase == .live, hasFrame,
      let c = control, now() - stampAt < 0.55, inputLayout != source else {return}
    inputLayout = source
    if let source {
      c.send(Control(.ping,epoch:epoch,stamp:inputStamp,layout:source))
    }
  }
  // On receipt of a host timestamp its age is at least zero. Add only elapsed
  // local time, never an estimated network delay, to avoid future input.
  private var inputStamp: Double { stamp + max(0, now() - stampAt - 0.002) }
  var connectionStage: ((PassageStage) -> Void)?
  var diagnostic: ((String) -> Void)?
  private var id: UInt64 = 0, generation = 0, frameID: UInt64 = 0, backoff = 0.2
  private(set) var screen: Desktop, phase = Phase.offline, epoch: UInt64 = 0, hasFrame = false
  var changed: ((Phase) -> Void)?, decoded: ((CVPixelBuffer, UInt64, UInt64) -> Void)?,
    applied: ((UInt64) -> Void)?
  var paired: (() -> Void)?, paused = false
  init(route: Route, key: Data, screen: Desktop) {
    self.route = route
    self.key = key
    self.screen = screen
  }
  func geometry(_ d: Desktop) {
    guard d.valid, d != screen else { return }
    screen = d
    hasFrame = false
    awaitPicture()
    control?.send(Control(.geometry, screen: d))
  }
  func start() {
    guard !running else { return }
    running = true
    connect()
    heartbeat()
  }
  private func heartbeat() {
    timer?.invalidate()
    guard running else { return }
    let t = Timer(timeInterval: visible ? 0.18 : 3, repeats: true) { [weak self] _ in
      guard let self, let c = self.control else { return }
      self.updateSound()
      let waiting = self.epoch != 0 && (!self.visible || self.phase == .locked)
      if now() - max(c.last, self.foregroundSince) > (waiting ? 16 : 2.2) {
        self.disconnect("controlTimeout")
        return
      }
      // Pongs prove only the control socket. An entirely idle *displayed*
      // desktop must never time out. A missing first frame has a deadline.
      if self.visible, self.phase == .live, !self.hasFrame, !self.waitingForKeychain,
         let start = self.awaitingPictureAt {
        let age = now() - start
        if age > 6.0 {
          self.disconnect("pictureTimeout")
          return
        }
        if age > 2.6, !self.askedForPicture, self.firstReceive > 0,
           self.lastDelivered == 0, !self.awaitingIDR {
          self.askedForPicture = true
          c.send(Control(.keyframe, epoch: self.epoch))
        }
      }
      if self.videoBound {
        #if MENU_TEST
          if !self.visible { self.backgroundPings += 1 }
        #endif
        if now()-self.lastMotionProbe >= 0.045 { c.send(Control(.ping, stamp:now())) }
      }
    }
    if !visible { t.tolerance = 0.45 }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }
  func setVisible(_ value: Bool) {
    guard visible != value else { return }
    SoundTrace.note(33,value ? 1:0)
    if !value { stopSound();activity.set(false); release() }
    media?.activate(0)
    visible = value
    awaitingPictureAt = nil
    if value { foregroundSince = now() }
    visibilityID &+= 1
    if control != nil { generation += 1 }
    earlyKeyframe = nil
    resetDecoder()
    hasFrame = false
    stampAt = 0
    frameID = 0
    heartbeat()
    if !value { changed?(.background) }
    guard let control else { return }
    if videoBound {
      control.send(Control(.visibility, id: visibilityID, visible: value))
      if value { control.send(Control(.ping, stamp:now())) }
    }
  }
  func stop() {
    running = false
    stopSound()
    if let old = control {
      let stream = video
      control = nil
      video = nil
      old.finish(.leave, epoch: epoch, visibility: visibilityID, video: stream)
    }
    timer?.invalidate()
    timer = nil
    disconnect("stop")
  }
  private(set) var deliveredInput:UInt64=0
  private(set) var deliveredCapture:Double=0
  let scrollMeter=ScrollMeter()
  var mayScroll:Bool {visible && phase == .live && hasFrame && !awaitingIDR &&
    confirmed==visibilityID && now()-stampAt<0.40}
  private let dragMeter=OutgoingDragMeter()
  private var interactiveUntil = -Double.infinity
  var interactive:Bool { now() < interactiveUntil }
  var deliveredTiming: ((UInt64,UInt64,Double)->Void)?
  private var playout = MotionPlayout<CVPixelBuffer>()
  private var playoutTimer: DispatchSourceTimer?
  private var scheduledPlayout: Double?
  private func present(_ sample: MotionPlayout<CVPixelBuffer>.Sample?) {
    guard let sample, sample.epoch == epoch, visible, phase == .live, !awaitingIDR else { return }
    if lastDelivered == 0 { diagnostic?("decoded") }
    lastDelivered = now()
    deliveredInput=sample.afterInput
    deliveredCapture=sample.captured
    deliveredTiming?(sample.epoch,sample.id,lastDelivered)
    scrollMeter?.arriving(sample.epoch,sample.id,sample.afterInput)
    decoded?(sample.pixel, sample.epoch, sample.id)
    scrollMeter?.observe(sample.pixel,sample.epoch,sample.id,sample.afterInput)
  }
  private func schedulePlayout() {
    guard let due = playout.deadline else {
      if scheduledPlayout != nil { playoutTimer?.schedule(deadline:.distantFuture) }
      scheduledPlayout = nil
      return
    }
    guard scheduledPlayout != due else { return }
    if playoutTimer == nil {
      let timer = DispatchSource.makeTimerSource(flags:.strict,queue:.main)
      timer.setEventHandler { [weak self] in
        guard let self, self.scheduledPlayout != nil else { return }
        self.scheduledPlayout = nil
        self.present(self.playout.take(at:now()))
        self.schedulePlayout()
      }
      playoutTimer = timer
      timer.resume()
    }
    scheduledPlayout = due
    playoutTimer?.schedule(deadline:.now()+max(0,due-now()),leeway:.microseconds(150))
  }
  private func prioritize(_ id: UInt64, tracking:Bool = false) {
    let t=now()
    // Include the return path of the final event. This is only a choice
    // of which decoded picture to show and never delays live input.
    interactiveUntil = t + min(0.48,max(0.14,motionRTT*1.5+0.095))
    present(playout.input(id,at:t,tracking:tracking))
    schedulePlayout()
  }
  private func resetDecoder() {
    admittedTail=nil
    clearBurst()
    preparedParameters=nil
    if gripQuery?.suspended == true { release("dragResetStream"); resetKeys?() }
    forgetGrip()
    let wasDragging = dragMeter?.moving == true
    dragMeter?.reset()
    lastMotionProbe = -.infinity
    if wasDragging { diagnostic?("dragResetStream") }
    scrollMeter?.reset()
    playoutTimer?.cancel()
    playoutTimer = nil
    scheduledPlayout = nil
    deliveredInput=0
    deliveredCapture=0
    interactiveUntil = -Double.infinity
    playout = MotionPlayout()
    missingTask?.cancel()
    missingTask = nil
    missingID = 0
    requests = 0
    fastRepair = nil
    decodedBase = 0
    order = MediaOrder()
    admission?.cancel()
    admission = nil
    submittedAt.removeAll(keepingCapacity:true)
    video?.gateFrames(false)
    for work in pending.values { work.cancel() }
    pending.removeAll(keepingCapacity: true)
    let retired = decoder
    decoder = RegionDecoder()
    decodeQueue.async { retired.reset() }
    lastOutputID = 0
    firstReceive = 0
    awaitingIDR = false
    requiredFrame = 0
    lastDelivered = 0
    lastDecodeProgress = 0
  }
  func disconnect(_ reason: String = "test") {
    if SoundTrace.enabled {
      let reasons=["stop","controlTimeout","pictureTimeout","authenticationRejected","controlClosed",
                   "videoClosed","invalidJoin","badPacket","decoderFailure"]
      SoundTrace.note(30,reasons.firstIndex(of:reason) ?? -1)
    }
    stopSound()
    acceptsSound=false
    acceptsRegions=false
    if let media { lastCounts = media.stats }
    media?.close()
    media = nil
    salt = nil
    path = "tls"
    activity.set(false)
    diagnostic?(reason)
    generation += 1
    let g = generation
    let a = control
    let b = video
    control = nil
    video = nil
    videoReady = false
    videoBound = false
    joinTicket = nil
    sampleRTT = .infinity
    motionRTT = 0
    sampledAt = 0
    a?.lost = nil
    b?.lost = nil
    a?.close()
    b?.close()
    earlyKeyframe = nil
    phase = .offline
    awaitingPictureAt = nil
    confirmed = 0
    stamp = 0
    stampAt = 0
    inputLayout = nil
    hasFrame = false
    epoch = 0
    resetDecoder()
    frameID = 0
    changed?(.offline)
    guard running else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { [weak self] in
      if let self, self.generation == g, self.running, self.control == nil { self.connect() }
    }
    backoff = min(2, backoff * 1.55)
  }
  private func connect() {
    guard running, control == nil else { return }
    let l = PipeLink(route, key)
    control = l
    l.ready = { [weak self, weak l] in
      guard let self, self.running, let l, self.control === l else { return }
      self.authenticationFailures = 0
      self.connectionStage?(.secure)
      self.diagnostic?("controlReady")
      var hello=Control(.hello, id:self.visibilityID, stamp:now(), screen:self.screen,
                        visible:self.visible, version:Control.wireRevision, applied:self.applied != nil)
      hello.regionRevision=RegionFrame.version
      if self.soundFocused != nil {hello.soundRevision=SoundPacket.revision}
      hello.wantsWindowCandidate=self.windowCandidate != nil
      l.send(hello)
    }
    l.messages { [weak self, weak l] in
      guard let self, let l, self.control === l, self.running else { return }
      self.command($0)
    }
    l.lost = { [weak self, weak l] in
      guard let self, let l, self.control === l else { return }
      let rejected = l.authenticationRejected
      self.authenticationFailures = rejected ? self.authenticationFailures + 1 : 0
      self.disconnect(rejected ? "authenticationRejected" : "controlClosed")
    }
    diagnostic?("controlStart")
    l.start()
    prepareVideo()
  }
  private func prepareVideo() {
    guard running, control != nil, video == nil else {return}
    let v = PipeLink(route,key,video:true)
    video = v
    v.limit = 12 * 1024 * 1024
    v.ready = { [weak self, weak v] in
      guard let self, self.video === v else {return}
      self.videoReady = true
      self.diagnostic?("videoReady")
      self.bindVideo()
    }
    v.packet = { [weak self, weak v] data in
      guard let self, let v, self.video === v, self.videoBound else {return}
      self.read(data)
    }
    v.lost = { [weak self, weak v] in
      guard let self, self.video === v else {return}
      self.video = nil
      self.videoReady = false
      // Only the control link classifies a rejected key. A speculative video
      // handshake that finishes first must never hide or duplicate that result.
      if self.videoBound || self.joinTicket != nil { self.disconnect("videoClosed") }
    }
    v.start()
  }
  private func bindVideo() {
    guard videoReady, !videoBound, let video, let ticket=joinTicket else { return }
    videoBound = true
    joinTicket = nil
    var hello = Control(.video,id:visibilityID,ticket:ticket,visible:visible,version:Control.wireRevision)
    hello.mediaPort = media?.port
    hello.mediaSalt = salt
    if acceptsSound {hello.soundRevision=SoundPacket.revision}
    if media != nil { hello.openingDatagram=true }
    salt = nil
    video.send(hello)
  }
  private func prepareDecoder(_ m:Control) {
    guard running,videoBound,visible,visibilityID==confirmed,epoch>0,m.epoch==epoch,
          phase == .live,m.kind == .state,firstReceive==0,frameID==0,
          !CommandLine.arguments.contains("--stream-statistics") ||
          !CommandLine.arguments.contains("--decoder-on-demand") else{return}
    let last=Self.lastHEVC
    guard let sets=m.warmHEVC ?? (last?.0==screen ? last?.1:nil),
          sets.count==3,sets.allSatisfy({$0.count<=1024}) else{return}
    let g=generation,e=epoch,layout=screen
    diagnostic?(m.warmHEVC==nil ? "primePrevious":"primeHost")
    Self.setupQueue.async { [weak self] in
      let candidate=RegionDecoder()
      let ready=candidate.prepareHEVC(sets,epoch:e)
      DispatchQueue.main.async { [weak self] in
        // Neither the actual IDR nor any following decode ever waits here.
        guard let self,self.running,self.generation==g,self.epoch==e,self.screen==layout,
              self.phase == .live,self.videoBound,self.visible,self.visibilityID==self.confirmed,
              self.firstReceive==0,self.frameID==0,self.pending.isEmpty,ready else {
          Self.setupQueue.async {candidate.reset()}
          if self?.generation==g {self?.diagnostic?(ready ? "primeLate":"primeRejected")}
          return
        }
        self.decoder=candidate
        self.preparedParameters=sets
        self.diagnostic?("primeReady")
      }
    }
  }
  private func updateClock(_ m:Control) {
    guard let echo = m.echo, echo>0, m.stamp>0 else {return}
    let t = now(), rtt = t-echo
    guard rtt>=0, rtt<1 else {return}
    launchClock?(echo,t,m.stamp,m.kind == .pong)
    motionRTT = motionRTT == 0 ? rtt : motionRTT + 0.32 * (rtt-motionRTT)
    guard rtt<sampleRTT || t-sampledAt>10 else {return}
    sampleRTT=rtt
    offset = (echo+t)*0.5-m.stamp
    sampledAt=t
  }
  private func command(_ m: Control) {
    switch m.kind {
    case .join:
      guard let ticket=m.ticket, !ticket.isEmpty, joinTicket==nil, !videoBound else {
        disconnect("invalidJoin")
        return
      }
      guard m.currentRevision else {
        diagnostic?("protocolMismatch")
        changed?(.denied)
        if running { stop() }
        return
      }
      updateClock(m)
      joinTicket=ticket
      acceptsSound = soundFocused != nil && m.soundRevision == SoundPacket.revision
      acceptsRegions = m.regionRevision == RegionFrame.version
      if let remote = m.mediaPort, let endpoint = MediaPort(route,host:false) {
        let random = Pair.random()
        if endpoint.connect(remote,ticket:ticket,salt:random) {
          media = endpoint
          salt = random
          endpoint.received = { [weak self, weak endpoint] data,id,fixed in
            guard let self, let endpoint, self.media === endpoint else { return }
            self.read(data,datagram:id,fixed:fixed)
          }
          endpoint.partial = { [weak self, weak endpoint] id,parts in
            guard let self, let endpoint, self.media === endpoint, self.visible,
                  self.confirmed == self.visibilityID, self.phase == .live, !self.awaitingIDR,
                  id > self.frameID, self.fastRepair?.id != id else { return }
            self.fastRepair = (id,now())
            self.repairRequests += 1
            var message = Control(.repair,epoch:self.epoch,id:id)
            message.fragments = parts
            self.control?.send(message)
          }
        }
      }
      connectionStage?(.joined)
      diagnostic?("joined")
      if video==nil {prepareVideo()}
      bindVideo()
    case .state, .pong:
      guard videoBound, let p = m.phase, m.epoch >= epoch else { return }
      // This message is terminal for the authenticated connection, even
      // if an in-flight Space change has advanced the visibility counter.
      // The link identity was checked by the control callback above.
      if m.kind == .state && p == .denied {
        diagnostic?("hostStopped")
        changed?(.denied)
        if running { stop() }
        return
      }
      guard m.id == visibilityID else { return }
      if epoch == 0 { paired?() }
      guard running else { return }
      updateClock(m)
      stamp = m.stamp
      stampAt = now()
      if p == .live, phase == p, epoch==m.epoch, m.kind == .pong {
        checkGripReply(m)
      }
      backoff = 0.2
      if epoch != m.epoch || phase != p || confirmed != visibilityID {
        if SoundTrace.enabled {
          let states:[Phase]=[.offline,.starting,.live,.local,.locked,.background,.denied]
          SoundTrace.note(31,states.firstIndex(of:p) ?? -1,epoch != m.epoch ? 1:0)
        }
        stopSound()
        control?.cancelInput()
        inputLayout = nil
        confirmed = visibilityID
        generation += 1
        epoch = m.epoch
        phase = p
        awaitPicture()
        activity.set(p == .live && visible)
        media?.activate(p == .live && visible ? epoch : 0)
        resetDecoder()
        hasFrame = false
        frameID = 0
        if p == .local || p == .locked { paused = true }
        changed?(p == .live ? .starting : p)
        guard running, epoch == m.epoch else { return }
        if p == .live && visible {
          if let (e, bytes) = earlyKeyframe, e == epoch {
            read(bytes)
          } else {
            prepareDecoder(m)
          }
          // Each ownership epoch is opened by a mandatory IDR. Requesting
          // another one here would transmit a second large image immediately.
        }
        if let earlyKeyframe, earlyKeyframe.0 <= epoch { self.earlyKeyframe = nil }
      }
    case .sound:
      guard m.epoch==epoch,sound != nil else{return}
      if m.soundPayload==nil {updateSound()}
      sound?.control(m)
    case .mediaCheck:
      if m.epoch == epoch, phase == .live, visible, confirmed == visibilityID,
         frameID < m.id, pending.count < 8, order.count == 0, !awaitingIDR {
        control?.send(Control(.mediaCheck,epoch:epoch,id:m.id))
      }
    case .applied:
      if epoch == m.epoch {
        if m.stopMovingWindow == true {
          guard m.id>0 else { return }
          if pressedWindow==m.id { endCheck() }
          windowInvalidated?(epoch,m.id)
        } else if let enabled=m.landingWindow {
          guard visible,hasFrame,phase == .live,m.id>0 else {return}
          if m.id==pressedWindow {
            if enabled, m.landedAt==nil, let c=control, gripping?()==true {
              askGrip(c, suspend:false)
            } else { endCheck() }
          }
          windowLanding?(epoch,m.id,enabled,m.landedAt)
        } else if let box=m.movingWindow {
          guard visible, hasFrame, phase == .live, box.valid, m.id>0 else {return}
          windowConfirmed?(epoch,m.id,box)
        } else if let box=m.candidateWindow {
          guard visible,hasFrame,phase == .live,confirmed==visibilityID,!awaitingIDR,
                m.id>0,pressedWindow==m.id,box.valid,gripping?()==true else {return}
          windowCandidate?(epoch,m.id,box)
        } else { applied?(m.id) }
      }
    default: break
    }
  }
  private func read(_ data: Data, datagram: UInt64? = nil, fixed: Int = 0) {
    guard visible else { return }
    guard let pic = Picture(data), pic.captureTime > 0, pic.sendTime >= pic.captureTime else {
      if datagram == nil { disconnect("badPacket") }
      return
    }
    if let datagram {
      guard pic.id == datagram, pic.epoch == epoch else { return }
      if pic.intra {
        guard media != nil, videoBound, firstReceive==0, frameID==0,
              pic.codec == .hevc, pic.parent==0, Picture.validHEVCSetup(pic.params),
              !pic.isRegion, !pic.disposable, !pic.recovery else {return}
      } else if pic.parent==0 {return}
    }
    // The two TLS streams are independently ordered. A fast IDR may beat its control message.
    if pic.epoch > epoch && pic.intra {
      earlyKeyframe = (pic.epoch, data)
      return
    }
    guard confirmed == visibilityID, phase == .live, pic.epoch == epoch, pic.id > frameID else {
      return
    }
    if pic.isRegion && !acceptsRegions {
      // May have been sent before our opt-out reached the host. Return its
      // budget without advancing the display, media order or decoder base.
      skipped+=1
      control?.send(Control(.ack,epoch:epoch,id:pic.id))
      return
    }
    let received=now()
    if datagram != nil { udpReceived += 1; fecRepairs += fixed }
    let nextPath = datagram == nil ? "tls" : "udp"
    if path != nextPath {
      path = nextPath
      if udpReceived == 1 { diagnostic?("video-udp") }
    }
    let sample = MediaOrder.Sample(frame:pic,received:received,size:data.count,udp:datagram != nil)
    if awaitingIDR && !pic.intra {
      skipped += 1
      control?.send(Control(.ack,epoch:epoch,id:pic.id))
      return
    }
    guard pic.intra || pic.parent != 0 else { resync("missingReference"); return }
    order.insert(sample)
    // During an actual decoder backlog let MediaOrder discard superseded
    // independent updates before spending a VT slot on them. A completion
    // drains the tail even when no further data arrives.
    if sample.udp,hasFrame,received<interactiveUntil,pending.count>=3,
       received-lastDelivered>0.035,pic.maySupersede,pic.regionSeed==nil,
       order.missing==nil,order.count<8 {return}
    drainMedia()
  }
  private func drainMedia() {
    let before=order.skipped
    defer {burstCoalesced+=order.skipped-before}
    while pending.count < 8, let sample = order.next() {
      guard visible, phase == .live, sample.frame.epoch == epoch else { return }
      admit(sample)
    }
    let gap = order.missing ?? 0
    if gap != missingID {
      missingTask?.cancel()
      missingTask = nil
      missingID = gap
      requests = 0
    }
    guard gap != 0, missingTask == nil, requests < 2, pending.count < 8, !awaitingIDR else { return }
    let g = generation
    let task = DispatchWorkItem { [weak self] in
      guard let self, self.generation == g, self.missingID == gap else { return }
      self.media?.missing(gap,epoch:self.epoch) { [weak self] parts in
        guard let self, self.generation == g, self.missingID == gap,
              self.visible, self.phase == .live, !self.awaitingIDR else { return }
        self.missingTask = nil
        self.requests += 1
        self.repairRequests += 1
        var message = Control(.repair,epoch:self.epoch,id:gap)
        message.fragments = parts
        self.control?.send(message)
        self.drainMedia()
      }
    }
    missingTask = task
    let retry = min(0.42,max(0.040,motionRTT*1.25+0.024))
    var delay = requests == 0 ? 0.006 : retry
    if let fastRepair, fastRepair.id == gap {
      delay = max(delay, retry - (now() - fastRepair.time))
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:task)
  }
  private func clearBurst() {
    burstTimer?.cancel()
    burstTimer=nil
    burstTail=nil
    burstUntil=0
  }
  private func preferNewer(_ pixel:CVPixelBuffer,_ pic:Picture,_ received:Double,
                           _ delivery:Double,_ extra:Double?)->Bool {
    let wasHolding=burstTail != nil
    if wasHolding {burstReplaced+=1}
    guard hasFrame,!awaitingIDR,!pic.intra,!pic.recovery,delivery<interactiveUntil,
          delivery-lastDelivered>0.035,frameID>pic.id,let tail=admittedTail,
          tail.after>=pic.afterInput,abs(tail.arrival-received)<0.009,
          tail.capture-pic.captureTime>0.009 || tail.after>pic.afterInput,
          (extra ?? 0)>0.018 || tail.capture-pic.captureTime>0.032,
          !wasHolding || delivery<burstUntil else {
      if wasHolding {clearBurst()}
      return false
    }
    burstTail=(pixel,pic.id,pic.afterInput,pic.captureTime)
    if !wasHolding {
      // One budget for the entire burst, never restarted by newer frames.
      // No hold on a lone image or when the newer picture is still in flight.
      let g=generation,e=epoch
      burstUntil=delivery+0.005
      let task=DispatchWorkItem { [weak self] in
        guard let self,g==self.generation,e==self.epoch,let b=self.burstTail else{return}
        self.clearBurst()
        guard self.visible,self.phase == .live,!self.awaitingIDR,b.id==self.lastOutputID else{return}
        self.burstExpired+=1
        let s=self.playout.offer(b.pixel,epoch:e,id:b.id,afterInput:b.after,at:now(),
          bypass:true,superseded:false,captured:b.capture)
        self.present(s)
        self.schedulePlayout()
      }
      burstTimer=task
      DispatchQueue.main.asyncAfter(deadline:.now()+0.005,execute:task)
    }
    return true
  }
  private func admit(_ sample: MediaOrder.Sample) {
    let pic = sample.frame, received = sample.received
    frameID = pic.id
    if firstReceive==0 {
      firstReceive=received
      if let p=preparedParameters {
        preparedParameters=nil
        diagnostic?(pic.intra && pic.codec == .hevc && p==pic.params ? "primeMatch":"primeMiss")
      }
      connectionStage?(.packet)
      diagnostic?("firstPacket")
    }
    if let timing {
      timing(Timing(epoch:epoch,id:pic.id,received:received,
                    hostCapture:pic.captureTime,hostSend:pic.sendTime,
                    offset:sampleRTT.isFinite ? offset : 0,
                    rtt:sampleRTT.isFinite ? sampleRTT : 0,bytes:sample.size,udp:sample.udp,
                    region:pic.isRegion,independent:pic.disposable,afterInput:pic.afterInput,admitted:now()))
    }
    if pic.intra { biggestIDR = max(biggestIDR, sample.size) }
    if awaitingIDR {
      if !pic.intra {
        skipped += 1
        control?.send(Control(.ack, epoch: epoch, id: pic.id))
        return
      }
      awaitingIDR = false
      requiredFrame = pic.id
    }
    // Delivery credit is independent of decompression. Control is still
    // gated by an explicit presentation receipt for the first fresh frame.
    // Estimate forward delivery separately from a delayed or compressed
    // stream of ACKs. This estimate is never used to validate input.
    admittedTail=(received,pic.captureTime,pic.afterInput)
    let span = sampleRTT.isFinite && pic.sendTime > 0
      ? received - offset - pic.sendTime + sampleRTT * 0.5 : nil
    sendReceipt(Control(.ack,epoch:epoch,id:pic.id,stamp:received,
                        depth:UInt8(pending.count),echo:span))
    let g = generation
    let dec = decoder
    let layout = screen
    let regions=acceptsRegions
    let work = DispatchWorkItem { [weak self] in
      dec.decode(pic,enabled:regions) { [weak self] pixel in
        let finished=now()
        DispatchQueue.main.async {
          guard let self, self.generation == g, self.pending[pic.id] != nil else { return }
          if pixel == nil && !pic.isRegion {
            if now() - self.lastError < 0.7 {
              self.disconnect("decoderFailure")
            } else {
              self.lastError = now()
              self.resync("decoderReset")
            }
            return
          }
          self.pending.removeValue(forKey: pic.id)
          self.submittedAt.removeValue(forKey:pic.id)
          if self.admission != nil && self.pending.count<=4 {
            self.admission?.cancel()
            self.admission=nil
            self.video?.gateFrames(false)
          }
          guard let pixel else {
            // A malformed or unavailable region is disposable. It cannot
            // change ownership, clear held keys or invalidate the HEVC chain.
            if self.acceptsRegions {
              self.acceptsRegions=false
              var decline=Control(.ack,epoch:pic.epoch,id:pic.id)
              decline.regionRevision=0
              self.control?.send(decline)
              self.diagnostic?("regionsDisabled")
            }
            self.skipped+=1
            self.drainMedia()
            return
          }
          if pic.isRegion {self.decodedRegions+=1}
          if pic.intra,pic.codec == .hevc,self.screen==layout,Picture.validHEVCSetup(pic.params) {
            Self.lastHEVC=(layout,pic.params)
          }
          self.lastDecodeProgress = now()
          if !pic.disposable { self.decodedBase = max(self.decodedBase,pic.id) }
          self.decompressed?(pic.epoch,pic.id,finished)
          if self.order.count > 0 { self.drainMedia() }
          guard pic.id > self.lastOutputID else {return}
          self.lastOutputID=pic.id
          let delivery=now()
          let transit = pic.sendTime>0 && self.sampleRTT.isFinite
            ? received - pic.sendTime - self.offset - self.sampleRTT*0.5 : nil
          if self.preferNewer(pixel,pic,received,delivery,transit) {return}
          let obsolete = FrameDelivery.superseded(id:pic.id,newest:self.frameID,intra:pic.intra,
                                                   live:self.hasFrame,sinceDelivery:delivery-self.lastDelivered,
                                                   extraTransit:transit)
          // Outside compressed arrivals, do not starve the display
          // when the decoder is continuously behind.
          let interacting=delivery<self.interactiveUntil
          let starved=interacting && delivery-self.lastDelivered>2.0/60
          let fresh=interacting && (!obsolete || starved)
          let excess=self.playout.depth>=2 && !obsolete
          let direct = !self.hasFrame || pic.intra || pic.recovery || fresh || excess
          let sample = self.playout.offer(pixel,epoch:pic.epoch,id:pic.id,afterInput:pic.afterInput,
            at:delivery,bypass:direct,superseded:obsolete,captured:pic.captureTime)
          self.present(sample)
          self.schedulePlayout()
        }
      }
    }
    pending[pic.id] = work
    // Arrival can precede admission by several RTTs when a reference is
    // late. Only time spent in the actual decode pipeline is a stall.
    submittedAt[pic.id]=now()
    peakDepth = max(peakDepth, pending.count)
    decodeQueue.async(execute: work)
    if pending.count>=8 { waitForDecoder() }
  }
  private func sendReceipt(_ receipt:Control) {
    var response = receipt
    if media != nil, decodedBase > 0, decodedBase <= receipt.id { response.decodedBase = decodedBase }
    if acceptsRegions {
      let prime=decoder.primedArea
      if prime>0,prime<=receipt.id {response.primedArea=prime}
    }
    control?.send(response)
  }
  private func waitForDecoder() {
    guard admission == nil else { return }
    video?.gateFrames(true)
    let g=generation
    let oldest=submittedAt.values.min() ?? now()
    // Creating an accelerated decoder can take longer than eight incoming
    // frames. Keep the first reference in the bounded queue instead of
    // repeatedly tearing down the session before it produces a pixel.
    // A previously held packet can still be old while the decoder is
    // draining several frames in a millisecond. Count only stalled time.
    let timeout = lastDecodeProgress == 0 ? 0.55 : 0.09
    let progress = max(oldest, lastDecodeProgress)
    let job=DispatchWorkItem { [weak self] in
      guard let self,self.generation==g,self.admission != nil else {return}
      self.admission=nil
      guard self.pending.count>=8 else {
        self.video?.gateFrames(false)
        return
      }
      let last = max(self.lastDecodeProgress, self.submittedAt.values.min() ?? now())
      let limit = self.lastDecodeProgress == 0 ? 0.55 : 0.09
      guard now()-last >= limit else { self.waitForDecoder(); return }
      self.resync("decoderBurst")
    }
    admission=job
    DispatchQueue.main.asyncAfter(deadline:.now()+max(0,timeout-(now()-progress)),execute:job)
  }
  private func resync(_ reason: String) {
    let obsolete = pending.count
    generation += 1
    resetDecoder()
    refreshes += 1
    skipped += obsolete
    hasFrame = false
    if awaitingPictureAt == nil { awaitPicture() }
    awaitingIDR = true
    requiredFrame = .max
    // Invalidate input even if a previously queued drawable is presented now.
    // Ask for a keyframe before returning credits, so the next send is usable.
    release()
    control?.send(Control(.keyframe, epoch: epoch))
    refreshing?()
    diagnostic?(reason)
  }
  func displayed(_ e: UInt64, id: UInt64? = nil) {
    guard visible, confirmed == visibilityID, phase == .live, e == epoch, !awaitingIDR,
      (id ?? frameID) >= requiredFrame else { return }
    if !hasFrame {
      sendReceipt(Control(.ack,epoch:e,id:id ?? frameID,stamp:now(),phase:.live))
      hasFrame = true
      awaitingPictureAt = nil
      paused = false
      changed?(.live)
      updateSound()
    }
  }
  // Transport only a request for ownership. This has no key, coordinates,
  // or event ID and can never become a click when the phase changes.
  func requestControl() {
    guard phase == .local, visible, confirmed == visibilityID, now() - stampAt < 0.55 else { return }
    control?.send(Control(.wake, epoch: epoch, stamp: inputStamp, stroke: Stroke(action: .down)))
  }
  private func forgetGrip() {
    pressedWindow=0
    checkedWindow=0
    checkedAt = -.infinity;queriedAt = -.infinity
    gripQuery=nil
  }
  // Video and control can advance independently. Renew the exact original
  // grip on the existing control channel when video is unusually late.
  // A reply only affects visual continuity. It never supplies an event,
  // extends an input deadline, or changes the current ownership epoch.
  func visualGrip(epoch e:UInt64,press:UInt64)->Bool {
    let t=now()
    guard e==epoch,press != 0,press==pressedWindow,press==checkedWindow,
          visible,confirmed==visibilityID,phase == .live,hasFrame,!awaitingIDR,
          t-stampAt<0.39,gripping?()==true,let c=control,!c.closed else{return false}
    if gripQuery==nil,t-queriedAt>0.15,c.pending<=1 {askGrip(c,suspend:false)}
    return gripQuery?.suspended != true && t-checkedAt<0.29
  }
  private func endCheck() {
    if gripQuery?.suspended == true {
      release("dragCheckEnded")
      resetKeys?()
    } else { forgetGrip() }
  }
  private func askGrip(_ c:PipeLink,suspend:Bool) {
    let press=pressedWindow, t=now()
    guard press>0 else { return }
    if let pending=gripQuery,pending.press==press,t-pending.timestamp<0.45 {
      // A newer request must not invalidate a matching reply already on
      // the way. If the input clock expires, suspend now but keep the
      // original timeout, challenge and ownership checks intact.
      if suspend && !pending.suspended {
        gripQuery=(press,pending.timestamp,true)
        diagnostic?("dragCheckWait")
      }
      return
    }
    queriedAt=t
    gripQuery=(press,t,suspend)
    var probe=Control(.ping,epoch:epoch,stamp:t)
    probe.checkingPress=press
    c.send(probe)
    if suspend { diagnostic?("dragCheckWait") }
    DispatchQueue.main.asyncAfter(deadline:.now()+0.45) { [weak self] in
      guard let self,self.gripQuery?.timestamp==t else { return }
      self.endCheck()
    }
  }
  private func checkGripReply(_ m:Control) {
    guard let q=gripQuery, q.press==m.checkingPress,
          q.timestamp==m.echo, q.press==pressedWindow else { return }
    guard m.stillHeld==true, now()-q.timestamp<0.45, gripping?()==true,
          visible,confirmed==visibilityID,hasFrame else {
      if checkedWindow==q.press,!q.suspended {windowInvalidated?(epoch,q.press)}
      endCheck();return
    }
    gripQuery=nil
    checkedWindow=q.press
    checkedAt=q.timestamp
    diagnostic?(q.suspended ? "dragCheckResumed" : "dragCheckOK")
  }
  private enum TouchSequence { case pan, lifted, coast, zoom }
  private var touch: (kind: TouchSequence, epoch: UInt64, visibility: UInt64, time: Double)?
  private func acceptTouch(_ event: Stroke) -> Bool {
    guard let raw = event.trackPhase, let coast = event.trackMomentum else {
      if event.action == .down || event.action == .scroll { touch = nil }
      return true
    }
    let t = now()
    if touch?.epoch != epoch || touch?.visibility != visibilityID { touch = nil }
    let kind: TouchSequence = event.pinch != nil ? .zoom : (coast == 0 ? .pan : .coast)
    let step = NSEvent.Phase(rawValue: UInt(coast == 0 ? raw : coast))
    if step == .mayBegin || step.isEmpty { touch = nil; return true }
    if step == .began {
      // Momentum is only meaningful after a pan in this foreground session.
      if kind == .coast {
        guard let last = touch, last.kind == .pan || last.kind == .lifted,
              t - last.time < 0.35 else { return false }
      }
    } else if touch?.kind != kind { return false }
    if step == .cancelled || (step == .ended && kind != .pan) { touch = nil }
    else { touch = (step == .ended ? .lifted : kind, epoch, visibilityID, t) }
    return true
  }
  @discardableResult func input(_ event: Stroke, active: Bool = true, motionAge: Double = 0) -> UInt64? {
    guard visible, confirmed == visibilityID, let c = control, active, event.valid else { return nil }
    let heldDrag = event.action == .drag && event.button == 0 && pressedWindow != 0 &&
      pressedWindow==checkedWindow && phase == .live && hasFrame && gripping?()==true
    if gripQuery?.suspended == true {
      // No position is buffered. An up or any other action ends the hold.
      if !heldDrag { endCheck() }
      return nil
    }
    guard now() - stampAt < 0.55 else {
      // Only the same, already verified title drag is eligible. A stale
      // clock still authorizes zero input. Request a new, correlated host
      // check and discard all motion until a fresh response arrives.
      if heldDrag, now()-stampAt < 0.65, !c.closed {
        askGrip(c,suspend:true)
        return nil
      }
      // Never suppress the only release for a held key/button. Invalidate
      // the whole chord and ask for a fresh clock sample without replay.
      if phase == .live && [.up, .keyUp, .flags, .keyDown, .down, .drag].contains(event.action) {
        release("dragExpiredClock")
        resetKeys?()
        c.send(Control(.ping, stamp:now()))
      }
      return nil
    }
    if phase == .local && event.action.deliberate {
      if event.trackPhase != nil { return nil }
      // Never transmit the characters or coordinates of the wake-up gesture.
      c.send(Control(.wake, epoch: epoch, stamp: inputStamp, stroke: Stroke(action: event.action)))
      return nil
    }
    guard phase == .live, hasFrame, acceptTouch(event) else { return nil }
    id &+= 1
    if event.action != .drag {
      forgetGrip()
      if event.action == .down && event.button == 0 && event.clicks==1 { pressedWindow=id }
    }
    let source = [.keyDown,.flags].contains(event.action) ? inputLayout : nil
    if event.action == .down { clickSent?(id,now()) }
    let age = (event.action == .move || event.action == .drag) ? max(0, motionAge) : 0
    c.send(Control(.input, epoch: epoch, id: id, stamp: inputStamp-age, stroke: event, layout: source))
    // A delayed heartbeat must not cost the rest of a live drag. Ask for
    // a fresh host stamp *after* actual input and only on a clear control
    // queue. A probe never authorizes input, changes the expiry or replays
    // any press, and stops with the gesture.
    if event.action == .drag || event.action == .scroll {
      let t = now()
      if t-stampAt >= 0.074, t-lastMotionProbe >= 0.074, c.pending <= 1 {
        lastMotionProbe = t
        c.send(Control(.ping, stamp:t))
      }
    }
    dragMeter?.sent(event,epoch,id,age)
    if event.pinch != nil || (event.trackPhase != nil && event.dx != 0) { scrollMeter?.reset() }
    else { scrollMeter?.sent(event,id:id) }
    prioritize(id,tracking:[.move,.drag,.scroll].contains(event.action))
    return id
  }
  func release(_ reason: String = "dragLostFocus") {
    touch = nil
    forgetGrip()
    let wasDragging = dragMeter?.moving == true
    dragMeter?.reset()
    scrollMeter?.reset()
    inputLayout = nil
    control?.send(Control(.input, epoch: epoch, stroke: Stroke(action: .release)))
    if wasDragging { diagnostic?(reason) }
  }
}

final class Surface: NSView, CAMetalDisplayLinkDelegate {
  let metal = CAMetalLayer()
  let device = MTLCreateSystemDefaultDevice()!
  lazy var queue = device.makeCommandQueue()!
  lazy var context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
  private var current: (CVPixelBuffer, UInt64, UInt64)?, busy = 0, revision = 0
  private let drawables = DrawableSource("desktop")
  private let renderMeter = RenderMeter.shared
  private var drawableRequested = 0.0
  private var cadence = PresentationCadence()
  private var useDeadlines = false
  private var slot = RefreshSlot()
  private var retrySlot: DispatchSourceTimer?
  private var lowLatency = false
  private var readyForDirect = false
  private var vblank: CADisplayLink?
  private var wheelLink: CAMetalDisplayLink?
  private var lastWheelTick = -Double.infinity, wheelUpdate = -Double.infinity
  private var wheelCooldown = -Double.infinity
  private let paceWheel = !(CommandLine.arguments.contains("--stream-statistics") &&
                            CommandLine.arguments.contains("--scroll-unpaced"))
  // A late pointer sample on the regular display link reached the captured
  // desktop sooner on White. Retain the Metal variant for direct comparison.
  private let paceDrag = CommandLine.arguments.contains("--stream-statistics") &&
                         CommandLine.arguments.contains("--drag-paced") &&
                         !CommandLine.arguments.contains("--drag-unpaced")
  // Reuse one display link for an input-driven surface. While bound,
  // the link is the sole producer of a new drag presentation.
  var dragPulse:(()->Void)?
  var dragActive:(()->Bool)?
  var linkedDrag:Bool { pointerClocked && wheelLink != nil }
  var measuredOrigin:SIMD4<Double>?
  var measuredLivePointer=false
  private var leavingProjection=false
  private var scrollRedraw=false
  private var scrollSubmission:(UInt64,UInt64,UInt64)?
  private var deadlineTime=0.0,displayTime=0.0
  private var reserve: ((CVPixelBuffer,UInt64,UInt64),Double)?
  var interactive=false {
    didSet {if interactive {reserve=nil}}
  }
  private var lastDirect = -Double.infinity
  @objc private func pulse(_ link: CADisplayLink) {
    if !lowLatency || pointerClocked || window == nil || now()-lastReceived > 0.4 {
      link.invalidate()
      vblank = nil
      return
    }
    slot.pulse(link.targetTimestamp,interval:link.targetTimestamp-link.timestamp)
  }
  private func directOutput(_ enabled: Bool) {
    guard enabled != lowLatency else { return }
    lowLatency = enabled
    metal.displaySyncEnabled = !enabled
    resetSlots()
  }
  private func resetSlots() {
    stopWheel()
    wheelUpdate = -.infinity
    reserve = nil
    lastDirect = -Double.infinity
    slot = RefreshSlot()
    vblank?.invalidate()
    vblank = nil
    retrySlot?.cancel()
    retrySlot = nil
  }
  private func waitForSlot() -> Bool {
    guard lowLatency else { return false }
    if vblank == nil {
      vblank = window?.screen?.displayLink(target:self,selector:#selector(pulse(_:)))
      vblank?.add(to:.main,forMode:.common)
    }
    let current=CACurrentMediaTime()
    // Keep the newest real response. The display link is useful for
    // passive playback, but waiting for the next predicted phase here
    // costs an additional 60 Hz refresh during scroll and direct input.
    let delay = interactive ? max(0,lastDirect+0.008-current) : slot.remaining(current)
    if delay < 0.00025 {
      retrySlot?.cancel()
      retrySlot = nil
      return false
    }
    if retrySlot == nil {
      let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
      timer.schedule(deadline: .now() + delay, leeway: .microseconds(100))
      timer.setEventHandler { [weak self] in
        guard let self else { return }
        self.retrySlot?.cancel()
        self.retrySlot = nil
        self.renderLatest()
      }
      retrySlot = timer
      timer.activate()
    }
    return true
  }
  // During verified scroll projection both input and video can offer a
  // newer picture for the same refresh. Select both sources together at
  // the display callback, without queuing two presentations per refresh.
  private func stopWheel() {
    wheelLink?.invalidate()
    wheelLink = nil
  }
  private func wantsWheel(_ t:Double) -> Bool {
    guard lowLatency,!pendingReveal,t>=wheelCooldown,!metal.isHidden,
          current != nil,window?.isVisible==true else{return false}
    if pointerClocked {return paceDrag && dragActive?()==true}
    return paceWheel && interactive && t-wheelUpdate<0.075 && mayScroll?()==true
  }
  private func useWheelLink() -> Bool {
    let t = CACurrentMediaTime()
    guard wantsWheel(t) else {
      if wheelLink != nil { stopWheel() }
      return false
    }
    if wheelLink != nil { return true }
    retrySlot?.cancel()
    retrySlot = nil
    vblank?.invalidate()
    vblank = nil
    reserve = nil
    let link = CAMetalDisplayLink(metalLayer:metal)
    link.preferredFrameLatency = 1
    link.preferredFrameRateRange = CAFrameRateRange(minimum:60,maximum:60,preferred:60)
    link.delegate = self
    wheelLink = link
    lastWheelTick = t
    link.add(to:.main,forMode:.common)
    checkWheel(link)
    return true
  }
  private func checkWheel(_ link:CAMetalDisplayLink) {
    DispatchQueue.main.asyncAfter(deadline:.now()+0.050) { [weak self,weak link] in
      guard let self, let link, self.wheelLink === link else { return }
      let t = CACurrentMediaTime()
      if t-self.lastWheelTick > 0.045 || !self.wantsWheel(t) {
        if t-self.lastWheelTick > 0.045 { self.wheelCooldown = t+0.45 }
        self.stopWheel()
        self.renderLatest()
      } else {
        self.checkWheel(link)
      }
    }
  }
  func metalDisplayLink(_ link:CAMetalDisplayLink,needsUpdate update:CAMetalDisplayLink.Update) {
    guard wheelLink === link else { return }
    let t = CACurrentMediaTime()
    lastWheelTick = t
    guard wantsWheel(t) else {
      stopWheel()
      renderLatest()
      return
    }
    // Select the latest verified box and the actual pointer together at
    // the drawable callback. Never wait for the next video packet.
    if pointerClocked {dragPulse?()}
    guard wheelLink === link,dirty,busy<2,!drawables.waiting else{return}
    deadlineTime=update.targetTimestamp
    displayTime=update.targetPresentationTimestamp
    defer {deadlineTime=0;displayTime=0}
    drawableRequested = t
    render(update.drawable)
  }
  deinit { retrySlot?.cancel(); wheelLink?.invalidate() }
  private var dirty = false, retry = false, lastSize = CGSize.zero
  private var lastPresentation:(UInt64,UInt64)=(0,0)
  private var checking=false
  private var preparing = false
  private var repairs=0
  private var lastReceived=0.0
  #if MENU_TEST
    private(set) var directFrames=0
  #endif
  #if MENU_TEST
    private(set) var refractedFrames = 0
  #endif
  private var lens: WaveMoment?
  // Align the refraction with the full-panel glow even when the camera strip is excluded.
  var screenCrop: SIMD4<Float> {
    guard let window, let screen = window.screen, !bounds.isEmpty else { return SIMD4(0, 0, 1, 1) }
    let r = window.convertToScreen(convert(bounds, to: nil))
    let b = screen.frame
    return SIMD4(
      Float((r.minX - b.minX) / b.width), Float((b.maxY - r.maxY) / b.height),
      Float(r.width / b.width), Float(r.height / b.height))
  }
  private var intermediate: MTLTexture?
  func refract(_ moment: WaveMoment?) {
    guard moment != nil || lens != nil else { return }
    lens = moment
    if moment == nil { intermediate = nil }
    // Rerender static content, but never displace a newer decoded frame in the queue.
    guard current != nil, busy == 0 || moment == nil else { return }
    dirty = true
    renderLatest()
  }
  private func scratch(for output: MTLTexture) -> MTLTexture? {
    if let existing = intermediate, existing.width == output.width, existing.height == output.height
    {
      return existing
    }
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: output.pixelFormat, width: output.width, height: output.height, mipmapped: false)
    desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
    desc.storageMode = .private
    intermediate = device.makeTexture(descriptor: desc)
    return intermediate
  }
  private(set) var presentedRect = CGRect.zero, presentedSize = CGSize.zero
  private(set) var coalesced = 0
  func normalized(_ p: CGPoint) -> CGPoint? {
    let r = imageRect
    guard r.width > 0 && r.height > 0 else { return nil }
    return CGPoint(
      x: max(0, min(1, (p.x - r.minX) / r.width)), y: max(0, min(1, (r.maxY - p.y) / r.height)))
  }
  private(set) var imageRect = CGRect.zero
  var presented: ((UInt64, UInt64, Double) -> Void)?
  var sample: ((UInt64,UInt64,Double,Int,Int,Double) -> Void)?
  var discarded: ((UInt64) -> Void)?
  // A local drag recomposes the current source between video arrivals.
  // It never advances a decoder, a receipt or the source-frame counter.
  var composite: ((CVPixelBuffer,UInt64,UInt64,MTLTexture,MTLCommandBuffer,CGRect) -> Bool)?
  var pointerClocked = false {
    didSet {
      if oldValue != pointerClocked {
        resetSlots()
        // The unshifted source of an outstanding projected frame is not
        // an alternative picture for passive playout. Only a new drawFrame
        // may unpin it after release, loss of tracking or cancellation.
        if !pointerClocked {
          leavingProjection=true
          dirty=false
        }
      }
    }
  }
  var sourceImage: CVPixelBuffer? { current?.0 }
  var sourceEpoch:UInt64? {current?.1}
  weak var scrollMeter:ScrollMeter?
  var mayScroll:(()->Bool)?
  func redrawScroll() {
    guard !pointerClocked,current != nil,!pendingReveal,!metal.isHidden,
          window?.isVisible==true else{return}
    wheelUpdate = CACurrentMediaTime()
    if dirty { return }
    scrollRedraw=true
    dirty=true
    renderLatest()
  }
  func redrawPointer() {
    guard pointerClocked, current != nil, !pendingReveal, !metal.isHidden else {return}
    dirty = true
    renderLatest()
  }
  var resize: (() -> Void)?
  override var acceptsFirstResponder: Bool { true }
  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .arrow)
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    DesktopGPU.warm()
    metal.device = device
    metal.pixelFormat = .bgra8Unorm
    metal.framebufferOnly = false
    metal.displaySyncEnabled = true
    // On a 60 Hz display, a third drawable can add a whole refresh of lag.
    metal.maximumDrawableCount = 2
    metal.isOpaque = false
    metal.backgroundColor = NSColor.clear.cgColor
    metal.isHidden = true
    metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    wantsLayer = true
    layer = metal
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    reflow()
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    reflow()
  }
  func reflow() {
    let size = convertToBacking(bounds).size
    guard size.width > 1, size.height > 1 else { return }
    metal.contentsScale = window?.backingScaleFactor ?? 1
    if let screen = window?.screen {
      let fast = PresentationCadence.usesDeadlines(refreshHz: screen.maximumFramesPerSecond)
      if useDeadlines != fast {
        useDeadlines = fast
        cadence = PresentationCadence()
        metal.maximumDrawableCount = fast ? 3 : 2
      }
    }
    if lastSize != size || metal.drawableSize != size {
      readyForDirect = false
      directOutput(false)
      cadence = PresentationCadence()
      lastSize = size
      metal.drawableSize = size
      resize?()
      if current != nil {
        dirty = true
        renderLatest()
      }
    }
  }
  func settle() {
    reflow()
    guard current != nil else { return }
    // AppKit reparents a layer during the Space animation. Its drawable can be discarded
    // even after GPU completion, so check presentation again on the settled layer.
    dirty = true
    renderLatest()
    let generation = revision
    for delay in [0.09, 0.24, 0.55] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.revision == generation, self.current != nil else { return }
        self.reflow()
        if self.presentedSize != self.metal.drawableSize {
          self.dirty = true
          self.renderLatest()
        }
      }
    }
  }
  func freeze() {
    readyForDirect = false
    lastPresentation = (0,0)
    directOutput(false)
    cadence = PresentationCadence()
    revision += 1
    current = nil
    dirty = false
  }
  private static let returnFade = "BlackRemote.return"
  private(set) var pendingReveal = false
  #if MENU_TEST
    private(set) var revealCount = 0
  #endif
  // A compositor can stop presenting a fully transparent CAMetalLayer.
  // Use one alpha step over the dark local canvas until the new epoch
  // has actually presented. Never fade an old drawable back into view.
  private func setReturnOpacity(_ value: Float) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    metal.removeAnimation(forKey: Self.returnFade)
    metal.opacity = value
    CATransaction.commit()
  }
  func revealFreshFrame() {
    guard pendingReveal, current != nil, !metal.isHidden else { return }
    pendingReveal = false
    let start = metal.opacity
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = start
    fade.toValue = Float(1)
    fade.duration = reduced ? 0.09 : 0.20
    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.53, 0.34, 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    metal.opacity = 1
    metal.add(fade, forKey: Self.returnFade)
    CATransaction.commit()
    #if MENU_TEST
      revealCount += 1
    #endif
  }
  func blank(fadeOnReturn: Bool = false) {
    readyForDirect = false
    lastPresentation = (0,0)
    directOutput(false)
    cadence = PresentationCadence()
    current = nil
    revision += 1
    imageRect = .zero
    presentedRect = .zero
    presentedSize = .zero
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    metal.isHidden = true
    pendingReveal = fadeOnReturn
    setReturnOpacity(fadeOnReturn ? 1.0/255.0 : 1)
    CATransaction.commit()
    dirty = false
  }
  func drawFrame(_ pixel: CVPixelBuffer, _ e: UInt64, _ id: UInt64) {
    scrollRedraw=false
    if current?.1 != e {
      readyForDirect = false
      directOutput(false)
      scrollSubmission=nil
      leavingProjection=false
    }
    let arrival=now()
    if lowLatency, !interactive, !pointerClocked,!leavingProjection,let prior=current,dirty,
       prior.1==e, prior.2<id, arrival-lastReceived < 0.024 {
      reserve=(prior,lastReceived)
    } else {reserve=nil}
    current = (pixel, e, id)
    lastReceived=arrival
    repairs=0
    dirty = true
    renderLatest()
    ensurePresented()
  }
  // A layer can discard its last drawable while being resized or reparented.
  // Retry only the latest still image, never an older requeued desktop.
  private func ensurePresented() {
    guard !checking else {return}
    checking=true
    DispatchQueue.main.asyncAfter(deadline:.now()+0.08) { [weak self] in
      guard let self else {return}
      self.checking=false
      guard let (_,e,id)=self.current,self.lastPresentation != (e,id),self.repairs<2,
        self.window?.isVisible==true else {return}
      if now()-self.lastReceived>=0.075 {
        self.repairs+=1
        self.dirty=true
        self.renderLatest()
      }
      self.ensurePresented()
    }
  }
  private func drawDesktop(_ pixel: CVPixelBuffer, into output: MTLTexture,
                           using cmd: MTLCommandBuffer, box: CGRect, in r: CGRect,
                           section:DesktopGPU.Section?=nil) {
    if let gpu=DesktopGPU.shared,gpu.draw(pixel,to:output,in:r,on:cmd,section:section) {
      #if MENU_TEST
        directFrames+=1
      #endif
      return
    }
    // Core Image covers unusual matrix tags, non-IOSurface buffers or a
    // Metal pipeline that is still preparing on a cold launch.
    let size = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
    let img=CIImage(cvPixelBuffer:pixel)
    let transform=CGAffineTransform(a:r.width/size.width,b:0,c:0,d:r.height/size.height,
                                    tx:r.minX,ty:r.minY)
    let result=img.transformed(by:transform).composited(over:CIImage(color:.black).cropped(to:box))
    context.render(result,to:output,commandBuffer:cmd,bounds:box,colorSpace:metal.colorspace!)
  }

  // Hidden windows cannot present a CAMetalDrawable. Stage one complete image
  // from the latest decoded buffer using exactly the desktop colour pipeline.
  // Completing this command never grants input or sends a presentation ACK.
  var latestFrameID: UInt64? { current?.2 }
  // A single-use BGRA texture. The backing stays immutable for Core
  // Animation even while subsequent live frames are being submitted.
  private struct Backing {
    let buffer:MTLBuffer,texture:MTLTexture,row:Int
    init?(_ device:MTLDevice,_ desc:MTLTextureDescriptor) {
      guard device.hasUnifiedMemory,device.supportsFamily(.apple1),
            desc.storageMode == .shared,desc.pixelFormat == .bgra8Unorm else{return nil}
      let alignment=device.minimumLinearTextureAlignment(for:desc.pixelFormat)
      guard alignment>0 else{return nil}
      let bytes=(desc.width*4+alignment-1)/alignment*alignment
      guard bytes<=device.maxBufferLength/desc.height,
            let buf=device.makeBuffer(length:bytes*desc.height,options:.storageModeShared),
            let tex=buf.makeTexture(descriptor:desc,offset:0,bytesPerRow:bytes) else{return nil}
      buffer=buf;texture=tex;row=bytes
    }
    func image(in space:CGColorSpace)->CGImage? {
      // Called only after this command buffer completed. CGDataProvider
      // owns the buffer until the last image/CA transaction lets it go.
      let owner=Unmanaged.passRetained(buffer as AnyObject)
      guard let provider=CGDataProvider(dataInfo:owner.toOpaque(),data:buffer.contents(),
                   size:row*texture.height,releaseData:{ info,_,_ in
        if let info {Unmanaged<AnyObject>.fromOpaque(info).release()}
      }) else{owner.release();return nil}
      return CGImage(width:texture.width,height:texture.height,bitsPerComponent:8,bitsPerPixel:32,
        bytesPerRow:row,space:space,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue)
          .union(.byteOrder32Little),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
  }
  func prepareFirst(_ desktop: Desktop, completion: @escaping (UInt64, UInt64, CGImage?) -> Void) {
    guard !preparing, let (pixel, epoch, id) = current, desktop.valid else { return }
    let width = desktop.w, height = desktop.h
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = [.shaderWrite, .renderTarget]
    let copy=CommandLine.arguments.contains("--stream-statistics") && CommandLine.arguments.contains("--opening-copy")
    let shared=copy ? nil:Backing(device,desc)
    guard let target = shared?.texture ?? device.makeTexture(descriptor: desc), let cmd = queue.makeCommandBuffer()
    else { completion(epoch, id, nil); return }
    let size = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
    let box = CGRect(x: 0, y: 0, width: width, height: height)
    let fitted = abs(size.width / size.height / (box.width / box.height) - 1) < 0.003
      ? box : Desktop.fit(size, inside: box)
    let stamp = revision
    preparing = true
    drawDesktop(pixel, into: target, using: cmd, box: box, in: fitted)
    cmd.addCompletedHandler { [weak self] result in
      let image: CGImage? = autoreleasepool {
        guard result.status == .completed else { return nil }
        if let shared,let space=CGColorSpace(name:CGColorSpace.sRGB),
           let backing=shared.image(in:space) {return backing}
        let row = width * 4
        var bytes = Data(count: row * height)
        bytes.withUnsafeMutableBytes {
          target.getBytes($0.baseAddress!, bytesPerRow: row,
            from: MTLRegionMake2D(0,0,width,height), mipmapLevel: 0)
        }
        guard let data = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
          bytesPerRow: row, space: space,
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
            .union(.byteOrder32Little), provider: data, decode: nil, shouldInterpolate: true,
          intent: .defaultIntent)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        self.preparing = false
        if self.revision != stamp {
          // A new epoch may already have delivered its only (static) frame.
          if self.current != nil { self.prepareFirst(desktop, completion: completion) }
          return
        }
        completion(epoch, id, image)
      }
    }
    cmd.commit()
  }
  private func renderLatest() {
    guard dirty, current != nil, window?.isVisible == true else { return }
    guard busy < 2, !drawables.waiting else {
      coalesced += 1
      return
    }
    // Keep synchronized presentation for the first image, refraction,
    // Space changes, resume and variable refresh displays.
    let direct = readyForDirect && !useDeadlines && !pendingReveal && lens == nil
      && (window?.screen?.maximumFramesPerSecond ?? 0) == 60
      && metal.animation(forKey: Self.returnFade) == nil && presentedSize == metal.drawableSize
    directOutput(direct)
    if useWheelLink() { return }
    if !pointerClocked && waitForSlot() { return }
    metal.isHidden = false
    if renderMeter != nil { drawableRequested = CACurrentMediaTime() }
    drawables.request(metal) { [weak self] drawable in self?.render(drawable) }
  }
  private func render(_ drawable: CAMetalDrawable?) {
    guard dirty, let latest = current, window?.isVisible == true else { return }
    guard let drawable, let cmd = queue.makeCommandBuffer(),
          CGSize(width:drawable.texture.width,height:drawable.texture.height) == metal.drawableSize else {
      if !retry {
        retry = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
          self?.retry = false
          self?.renderLatest()
        }
      }
      return
    }
    var showing=latest
    dirty = false
    if lowLatency, !interactive, !pointerClocked,!leavingProjection,let (prior,t)=reserve,now()-t<0.024,
       prior.1==latest.1, prior.2<latest.2, prior.2>lastPresentation.1 || prior.1 != lastPresentation.0 {
      showing=prior
      dirty=true
    }
    reserve=nil
    let (pixel,e,id)=showing
    let size=CGSize(width:CVPixelBufferGetWidth(pixel),height:CVPixelBufferGetHeight(pixel))
    let box = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
    let delta = abs(size.width / size.height / (box.width / box.height) - 1)
    let r = delta < 0.003 ? box : Desktop.fit(size, inside: box)
    let drawn = convertFromBacking(r)
    imageRect = drawn
    func desktop(_ output: MTLTexture) {
      drawDesktop(pixel, into: output, using: cmd, box: box, in: r)
    }
    var warped = false
    if let lens, let gpu = WaveGPU.shared, gpu.device.registryID == device.registryID,
      CACurrentMediaTime() < lens.start + lens.travel, let src = scratch(for: drawable.texture)
    {
      desktop(src)
      warped = gpu.encode(
        cmd, target: drawable.texture, source: src, moment: lens,
        time: CACurrentMediaTime(), mode: .refraction, crop: screenCrop)
      #if MENU_TEST
        if warped { refractedFrames += 1 }
      #endif
    }
    measuredOrigin=nil
    measuredLivePointer=false
    let local = !warped && !pendingReveal && pointerClocked &&
      composite?(pixel,e,id,drawable.texture,cmd,r) == true
    let part = !warped && !pendingReveal && !local && !pointerClocked && interactive &&
      mayScroll?()==true ? scrollMeter?.section(pixel,epoch:e,id:id) : nil
    let wasScrollRequest=scrollRedraw
    scrollRedraw=false
    if part != nil,let cycle=scrollMeter?.cycle {
      scrollSubmission=(e,id,cycle)
      leavingProjection=true
    } else if wasScrollRequest,!warped,!local,!pointerClocked,!pendingReveal,
              let previous=scrollSubmission,previous.0==e,previous.1==id,
              previous.2==scrollMeter?.cycle,lastPresentation == (e,id) {
      // The requested wheel layer expired between request and drawable.
      // The display already contains the newest accepted position for this
      // exact source. A fresh source, reversal or reset is never suppressed.
      return
    }
    if !warped && !local {
      drawDesktop(pixel,into:drawable.texture,using:cmd,box:box,in:r,section:part?.content)
    }
    let revision = self.revision
    let width=CVPixelBufferGetWidth(pixel), height=CVPixelBufferGetHeight(pixel)
    // A compositor receipt may arrive three refreshes after GPU work.
    // Only the command buffer should retain the NV12 crop. The handler
    // needs timestamps and coordinates, never an extra surface reference.
    let receipt=part?.receipt
    busy += 1
    let submitted=CACurrentMediaTime()
    let sample = renderMeter?.sample(epoch:e,id:id,latest:latest.2,
      kind:warped ? 3 : local ? 2 : receipt == nil ? 0 : 1,
      mode:wheelLink != nil ? 3 : lowLatency ? 1 : useDeadlines ? 2 : 0,interactive:interactive,
      layer:metal,pointer:pointerClocked,reveal:pendingReveal,
      hz:window?.screen?.maximumFramesPerSecond ?? 0,depth:busy,
      request:drawableRequested,submitted:submitted,origin:measuredOrigin,
      deadline:deadlineTime,target:displayTime,livePointer:measuredLivePointer)
    drawable.addPresentedHandler { [weak self] d in
      let t = d.presentedTime
      sample?.record(presented:t)
      DispatchQueue.main.async {
        guard let self, self.revision == revision, e != 0 else {return}
        guard t>0,self.metal.drawableSize == box.size else {self.discarded?(e);return}
        guard self.current?.1 == e,
              self.lastPresentation.0 != e || self.lastPresentation.1 <= id else { return }
        if let receipt { self.scrollMeter?.receipt(receipt,frame:id,submitted:submitted,presented:t) }
        if (local || receipt != nil) && self.lastPresentation == (e,id) { return }
        self.readyForDirect = true
        self.lastPresentation=(e,id)
        self.sample?(e,id,t,width,height,submitted)
        self.presentedRect = drawn
        self.presentedSize = box.size
        self.presented?(e, id, t)
      }
    }
    cmd.addCompletedHandler { [weak self] buffer in
      sample?.record(gpuStart:buffer.gpuStartTime,gpuEnd:buffer.gpuEndTime)
      DispatchQueue.main.async {
        if let self {
          self.busy -= 1
          self.renderLatest()
        }
      }
    }
    if lowLatency {
      if !pointerClocked { slot.submitted(submitted); lastDirect=submitted }
      cmd.present(drawable)
    } else if !useDeadlines {
      cmd.addScheduledHandler { _ in drawable.present() }
    } else if let time = cadence.time(epoch: e, frame: id, now: CACurrentMediaTime()) {
      cmd.present(drawable, atTime: time)
    } else {
      cmd.present(drawable)
    }
    cmd.commit()
    // Once a fresh ordinary frame was actually submitted, the previous
    // projection can never again be selected as a reserved surface.
    if !local,receipt==nil,!pointerClocked,id==latest.2 {
      leavingProjection=false
      scrollSubmission=nil
    }
  }
}
