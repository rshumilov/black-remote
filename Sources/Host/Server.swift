import CoreVideo
import Foundation
import Network

final class Server {
  private typealias OutputEncoder=Encoder
  private let activity = StreamActivity()
  private var hub: Hub?, control: PipeLink?, video: PipeLink?
  private var route: Route?
  private var media: MediaSender?
  private var supportsSound=false
  private var sound:DesktopSound?
  var readingVoice:Bool { sound?.readingVoice == true }
  func soundFeed(for e:UInt64)->DesktopFeed? {
    guard phase == .live,epoch==e,!pauseScheduled else{return nil}
    return sound?.feed
  }
  private var acceptsOpeningMedia=false
  private var openingRetry:(id:UInt64,bytes:Data,task:DispatchWorkItem)?
  private var supportsRegions = false
  private var acceptsWindowCandidate = false
  private var regions: RegionSender?
  private var comparisons=RegionSender.Comparisons()
  private var regionFrames=0,regionShortcuts=0,regionCopies=0,regionBytes=0
  private var previousBase: UInt64 = 0
  private var actionClock = CaptureActions()
  private var sourceChange = SourceChange()
  private var captureDamage = [CGRect]()
  private var screenDetail=ScreenDetail()
  private var changeTotals = ChangeTotals()
  private var moves = 0, drags = 0, scrolls = 0, dragGaps = 0
  private var lastDrag: Double?, longestDragGap = 0.0, dispatchTime = 0.0
  private var ackTokens = [UInt64:NSNumber]()
  private var confirmed: (id: UInt64, token: NSNumber)?
  private var repairPending = false
  private var returningToUDP = false
  private var smallerRepair = false
  private var lastReliableID: UInt64 = 0
  private var lastBypass = -Double.infinity
  private(set) var lastVideoPath = "tls"
  private(set) var lastWireCost = 0
  private var token = "", timer: Timer?, report: NWConnection.PendingDataTransferReport?
  private var info = Ownership(), screen: Desktop?, started = false
  // Only the format of a native keyframe. Keeping its byte arrays independent
  // of the encoded picture prevents retaining any previous screen content.
  private var lastSetup:(desktop:Desktop,regions:Bool,sets:[Data])?
  private var appliedReceipts = false, firstShown = false
  private var minShown: UInt64 = 0
  private var pathRTT = 0.0, rememberedCapacity = 0.0, measuredAt = 0.0
  private var flight = 0, largestFlight = 0, decodeDepth = 0, pacingUntil = 0.0
  private var hoverSince = 0.0, hoverSent = 0.0
  private var sourceClock = SourceCadence()
  private var lastPictureAction:UInt64=0
  private var lastSubmission=0.0
  private var creditWaitStarted:Double?
  private var lastGenerated = 0.0, captureDelay = 0.0, encodeDelay = 0.0, maxAge = 0.0
  private var scheduled: DispatchWorkItem?
  private var scheduledAt = 0.0
  private var preparing = false, lastQuality = 0.0
  private var sent = [UInt64: (Double, Int, Bool, Int)](), lastReport = 0.0, acknowledged = 0
  private var since = 0.0, nextDue = 0.0, lastCapture = 0.0
  private var skipped = 0, attempts = 0, changes = 0, waiting = 0, receipts = 0
  private var transmitted = 0
  private var beforeResize=0
  private var upgradeBegan:Double?
  private var detail=StillPolicy()
  private var progress=Refinement()
  private var revision:UInt64=0
  // The newest source wins, except during the short lifetime of the first
  // edit over an idle full-resolution reference. At most one newer buffer
  // may wait here. These contain pixels only, never queued input events.
  private var editUntil=0.0
  private var following:(CVPixelBuffer,Double,[CGRect])?
  private func expireEdit(_ e:UInt64,_ rev:UInt64) {
    guard epoch==e, phase == .live, rev==revision, editUntil>0 else {return}
    editUntil=0
    if let (b,t,damage)=following {
      following=nil
      frame(b,epoch:e,generated:t,damage:damage)
    } else {submit()}
  }
  private var slowStill:Bool {
    adaptive.constrained && adaptive.level>0
  }
  private var fullPixels:Int {
    guard let size=captureTarget?.qualitySize(1) else {return 0}
    return size.0 * size.1
  }
  private func canRefine(_ t:Double) -> Bool {
    if !slowStill {return true}
    return !fresh && !needKey && detail.ready(now:t,last:lastCapture,pixels:fullPixels,
       capacity:adaptive.capacity,rtt:adaptive.rtt,jitter:adaptive.jitter)
  }
  private var nextID: UInt64 = 0, firstAck = false, needKey = true, refined = false, encoding = 0
  private var latest: CVPixelBuffer?, fresh = false
  private var encoder: OutputEncoder? {
    didSet {
      if oldValue !== encoder {
        motionCost = 0.009; costCount = 0
        regions = supportsRegions && encoder?.codec == .hevc ? RegionSender(comparisons:comparisons) : nil
      }
    }
  }
  private var dims = (0, 0)
  private var motionCost = 0.009, costCount = 0
  private var adaptive = Adaptive()
  var codec = Codec.preferred
  var begin: ((Desktop, UInt64) -> Void)?, end: (() -> Void)?, post: ((Stroke) -> Void)?
  var status: ((Phase) -> Void)?, listening: (() -> Void)?, failure: ((String) -> Void)?
  var layout: ((String) -> Void)?
  var trackWindow: ((Stroke, UInt64, UInt64) -> Void)?
  var holdingWindow: ((UInt64,UInt64) -> Bool)?
  var gripDuration: ((Double,Bool) -> Void)?
  func prepareDrag(_ box: DragBounds, epoch e: UInt64, press: UInt64) -> Bool {
    // Optional geometry only. No media, acknowledgements, input ownership
    // or gesture state may advance on a hint.
    guard acceptsWindowCandidate, e==epoch, press>0, info.lastID==press,
          phase == .live, firstShown, requestedVisible, !pauseScheduled,
          box.valid, !restoring(), let control, !control.closed,
          control.pendingBytes < 4096, points.isEmpty, readyToControl() else {return false}
    var hint=Control(.applied,epoch:e,id:press)
    hint.candidateWindow=box
    control.send(hint)
    return true
  }
  func confirmDrag(_ box: DragBounds, epoch e: UInt64, press: UInt64) {
    guard box.valid, press != 0, epoch == e, phase == .live, firstShown, readyToControl() else {return}
    sourceChange.confirmed(box,press:press,at:now())
    var receipt = Control(.applied,epoch:e,id:press)
    receipt.movingWindow = box
    control?.send(receipt)
  }
  var readyToControl: () -> Bool = { true }
  func stopProjection(epoch e: UInt64, press: UInt64) {
    guard e == epoch, press > 0, phase == .live, firstShown else { return }
    sourceChange.invalidate(press)
    var receipt = Control(.applied, epoch:e, id:press)
    receipt.stopMovingWindow = true
    control?.send(receipt)
  }
  func windowLanding(_ enabled:Bool, epoch e:UInt64, press:UInt64,observed:Double?) {
    guard press>0,e==epoch,phase == .live,firstShown else {return}
    var receipt=Control(.applied,epoch:e,id:press)
    receipt.landingWindow=enabled
    receipt.landedAt=observed
    control?.send(receipt)
  }
  func mayFinishDrag(_ generation:UInt64,_ last:UInt64) -> Bool {
    guard epoch==generation,phase == .live,firstShown,info.lastID==last,
          points.allSatisfy({$0.command.stroke?.action == .move}),
          let control,!control.closed,now()-control.last<0.35 else {return false}
    return readyToControl()
  }
  // Only one WindowServer round trip at a time. Input ownership, ordering
  // and actual posting stay on the main queue. A release never has to wait.
  var reviewConsole: ((@escaping (Bool,Double) -> Void) -> Void)?
  private struct QueuedPoint {
    let command:Control, received:Double
  }
  private var points=[QueuedPoint]()
  private var reviewingSince:Double?
  private var reviewedCount=0, reviewedPeak=0
  private var reviewedTime=0.0

  private func flushPoints(through end:Double,reviewBegan:Double=0) {
    // The result cannot authorize a later arrival. Anything that came in
    // after completion is checked again, even within one run-loop turn.
    let count=points.prefix(while:{$0.received<=end}).count
    if count==0 {return}
    let batch=points.prefix(count)
    points.removeFirst(count)
    guard let first=batch.first,now()-first.received<0.35,
          now()-first.command.stamp<0.65 else {
      releaseInput()
      return
    }
    for i in batch.indices {
      let item=batch[i]
      // Coalesce only the reviewed prefix. Replacing an in-flight event
      // with a later arrival here could starve a continuous gesture.
      if i+1 < batch.endIndex,CompactMotion.adjacent(item.command,batch[i+1].command) {continue}
      guard phase == .live, item.command.epoch==epoch, firstShown else {return}
      applyInput(item.command,arrived:item.received,reviewBegan:reviewBegan,
                 checked:reviewBegan>0 ? end:0,reviewed:count)
    }
  }

  private func releaseInput() {
    points.removeAll(keepingCapacity:true)
    sourceChange.clear()
    lastDrag=nil
    post?(Stroke(action:.release))
  }

  private func inspectConsole() {
    guard let reviewConsole else {
      if readyToControl() {flushPoints(through:now())} else {lock(true)}
      return
    }
    if let since=reviewingSince {
      // A hung system query must not leave the session running.
      if now()-since>0.20 {lock(true)}
      return
    }
    let generation=epoch, began=now()
    reviewingSince=began
    reviewConsole { [weak self] allowed,checked in
      guard let self,self.reviewingSince==began else {return}
      self.reviewingSince=nil
      guard self.hasPeer, self.phase != .locked else {return}
      if generation==self.epoch {
        guard allowed, checked>=began, checked-began<=0.20 else {self.lock(true);return}
        if self.statistics != nil {
          self.reviewedCount+=1
          self.reviewedTime+=checked-began
        }
        if now()-checked<=0.020 {self.flushPoints(through:checked,reviewBegan:began)}
      }
      if !self.points.isEmpty {self.inspectConsole()}
    }
  }

  private func receiveInput(_ m:Control) {
    guard let s=m.stroke,m.epoch==epoch else {return}
    if s.action == .release {releaseInput();return}
    let arrived=now()
    guard phase == .live,firstShown,s.valid,m.id>info.lastID else {return}
    if reviewConsole != nil && (s.action == .drag || s.action == .move || s.action == .scroll) {
      // Never merge scroll deltas, modifier changes or different gestures.
      guard points.count<128 else {lock(true);return}
      points.append(QueuedPoint(command:m,received:arrived))
      reviewedPeak=max(reviewedPeak,points.count)
      inspectConsole()
      return
    }
    // Keys and buttons retain a synchronous, fresh authorization boundary.
    // Flush earlier motion in order, including the final position before up.
    guard readyToControl() else {lock(true);return}
    flushPoints(through:now())
    applyInput(m,arrived:arrived)
  }
  var restoring: () -> Bool = { false }
  private var pauseScheduled = false
  private var visibilityID: UInt64 = 0
  private var requestedVisible = true
  private var releaseAfterLoss: DispatchWorkItem?
  var suspend: (() -> Void)?, resume: ((Desktop, UInt64) -> Void)?
  var phase: Phase { info.phase }
  var epoch: UInt64 { info.epoch }
  var rate: Int { adaptive.bps }
  static let columns = "seconds,width,height,target_bps,delivered_bps,target_fps,ack_fps,rtt_ms,jitter_ms,ack_budget_ms,excess_ms,retransmitted,send_blocked,waiting,inflight_limit,decision,capture_fps,sent_fps,interval,peak_flight_bytes,flight_limit_bytes,est_bps,decoder_peak,capture_ms,encode_ms,max_ack_ms,codec" + mediaColumns
    + RegionSender.Comparisons.columns
    + ",pong_groups,pong_queue_max_ms,pong_local_max_ms,grip_ok,grip_no"
    + ChangeTotals.columns
    + ",live_s,begin_s,screen_s,request_s,inventory_s,filter_s,capture_s,encoder_s,first_display_s,first_buffer_s,first_submit_s,first_send_s,first_receipt_s"
    + ",opening_udp,opening_tls,opening_repair,prepare_catalog_s,use_catalog_s"
  var statistics: ((String) -> Void)?
  // Only timestamps, byte counts and ordinals. One row per accepted
  // pointer sample or sent picture, no text, coordinates or pixel data.
  struct Observation {
    var epoch,id:UInt64
    var receive,finish:Double
    var action=0, focus=0
    var after:UInt64=0
    var capture=0.0, submit=0.0
    var bytes=0, wire=0, path=0, layer=0, queued=0
  }
  var observe: ((Observation)->Void)?
  // Absolute monotonic times at the boundaries of an authenticated opening.
  // A fresh epoch discards every earlier mark, including cancelled starts.
  private var entry = [Double](repeating:0,count:18)
  func noteEntry(_ index:Int,epoch e:UInt64,at time:Double?=nil) {
    guard statistics != nil, e==epoch, phase == .live, entry.indices.contains(index),
          entry[index]==0 else {return}
    entry[index]=time ?? now()
  }
  private var entrySample:String {
    entry.map { String(format:",%.6f",$0) }.joined()
  }
  var mediaCounts: MediaPort.Counts { media?.counts ?? lastCounts }
  private var lastCounts = MediaPort.Counts()
  private(set) var lastLayer = "base"
  private(set) var encoderTarget = 0
  static let mediaColumns = ",path,udp_frames,tls_frames,udp_wire_bytes,part_retries,media_repairs,udp_fallbacks,superseded,udp_sent_packets,udp_sent_bytes,udp_send_errors,udp_queue_skips,encoder_bps,moves,drags,scrolls,drag_gaps_25,drag_max_ms,input_dispatch_max_ms,region_frames,region_fast,region_moves,region_wire_bytes,session_reviews,input_batch_peak,review_ms"
  private func mediaSample() -> String {
    guard let m = media else { return ",tls,0,0,0,0,0,0,0,0,0,0,0,\(encoderTarget)" }
    let stats = m.counts
    return ",\(m.path),\(m.datagrams),\(m.reliable),\(m.bytes),\(m.retransmits),\(m.repairs),\(m.fallbacks),\(m.replaced)"
      + ",\(stats.sent),\(stats.sentBytes),\(stats.sendErrors),\(stats.discarded),\(encoderTarget)"
  }
  private func resetSample() {
    acknowledged = 0
    attempts = 0
    skipped = 0
    waiting = 0
    receipts = 0
    changes = 0
    transmitted = 0
    largestFlight = flight
    decodeDepth = 0
    captureDelay = 0
    encodeDelay = 0
    maxAge = 0
    moves = 0; drags = 0; scrolls = 0; dragGaps = 0
    longestDragGap = 0; dispatchTime = 0
    reviewedCount=0;reviewedPeak=0;reviewedTime=0
  }
  private var streamTarget: Desktop?
  // Native raster is separate from the viewer's geometry. The latter
  // governs input, layout, and the existing constrained-link ladder.
  var sourceRaster: ((Desktop,Bool)->Desktop?)?
  private var usingSourceRaster = false
  private func raster(_ d:Desktop,planning:Bool)->Desktop? {
    let compatible=codec == .hevc && supportsRegions
    guard compatible,let grid=sourceRaster?(d,planning),
          grid.valid, grid.w >= d.w, grid.h >= d.h, grid.w <= 4096, grid.h <= 4096,
          grid.w*grid.h > d.w*d.h, grid.w*grid.h*5 <= 6*d.w*d.h,
          (grid.w|grid.h)&1 == 0,
          abs(Double(grid.w*d.h)/Double(grid.h*d.w)-1) < 0.003 else {return nil}
    return grid
  }
  func fitSource(_ source: CGSize) {
    guard let d = screen, source.width > 1, source.height > 1 else { return }
    usingSourceRaster=false
    streamTarget=nil
    let fit = Desktop.fit(source, inside: CGRect(x: 0, y: 0, width: d.w, height: d.h))
    if abs(source.width / source.height / (Double(d.w) / Double(d.h)) - 1) > 0.003 {
      streamTarget = Desktop(w: Int(fit.width), h: Int(fit.height), scale: d.scale)
    } else if let grid=raster(d,planning:false),
              abs(source.width/source.height/(Double(grid.w)/Double(grid.h))-1)<0.003 {
      streamTarget=grid
      usingSourceRaster=true
    }
  }
  var captureTarget: Desktop? { streamTarget ?? screen }
  var paired: (() -> Void)?
  var frameSent: ((UInt64, Bool, Int) -> Void)?
  // Only the menu host opts in. A listener may be replaced without taking
  // down a valid connected session. Stop/Quit revokes the whole generation.
  var reconnectListener: (() -> Bool)?
  var waitingForNetwork: (() -> Void)?
  private var listenerGeneration: UInt64 = 0
  private var retryListener: DispatchWorkItem?
  private var retryDelay = 0.4
  var holdsDesktop: Bool { started }
  var hasPeer: Bool { info.connected && video != nil && control != nil }
  // A validated hello reserves the host role before the video socket arrives.
  var inboundBusy: Bool { control != nil || video != nil || started || pauseScheduled }
  var permitsIncoming: () -> Bool = { true }
  func start(_ route: Route, _ key: Data) throws {
    guard hub == nil, retryListener == nil else { return }
    self.route = route
    listenerGeneration &+= 1
    let current = listenerGeneration
    do { try listen(route, key, current) } catch {
      guard reconnectListener?() == true else { throw error }
      reconnect(route, key, current)
    }
  }
  private func listen(_ route: Route, _ key: Data, _ current: UInt64) throws {
    guard listenerGeneration == current else { return }
    let h = try Hub(route, key)
    hub = h
    h.onJoin = { [weak self, weak h] link, msg in
      guard let self, let h, self.hub === h, self.listenerGeneration == current else {
        link.close()
        return
      }
      self.join(link, msg)
    }
    h.onReady = { [weak self, weak h] in
      guard let self, let h, self.hub === h, self.listenerGeneration == current else { return }
      self.retryDelay = 0.4
      if self.control == nil { self.listening?() }
    }
    h.onFail = { [weak self, weak h] in
      guard let self, let h, self.hub === h, self.listenerGeneration == current else { return }
      self.hub = nil
      h.stop()
      if self.reconnectListener?() == true { self.reconnect(route, key, current) }
      else {
        self.stop()
        self.failure?("Network unavailable")
      }
    }
    h.start()
    heartbeat()
  }
  private func reconnect(_ route: Route, _ key: Data, _ current: UInt64) {
    guard listenerGeneration == current, retryListener == nil, reconnectListener?() == true else { return }
    if control == nil { waitingForNetwork?() }
    let job = DispatchWorkItem { [weak self] in
      guard let self, self.listenerGeneration == current else { return }
      self.retryListener = nil
      guard self.reconnectListener?() == true, self.hub == nil else { return }
      do { try self.listen(route, key, current) }
      catch { self.reconnect(route, key, current) }
    }
    retryListener = job
    DispatchQueue.main.asyncAfter(deadline: .now()+retryDelay, execute: job)
    retryDelay = min(5, retryDelay*1.7)
  }
  private func heartbeat() {
    timer?.invalidate()
    guard hub != nil || control != nil else { return }
    let t = Timer(timeInterval: video != nil && !info.visible ? 1.0 : 0.1, repeats: true) {
      [weak self] _ in self?.tick()
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }
  func stop() {
    lastSetup=nil
    listenerGeneration &+= 1
    retryListener?.cancel()
    retryListener = nil
    retryDelay = 0.4
    let oldHub = hub
    hub = nil
    oldHub?.stop()
    timer?.invalidate()
    timer = nil
    if hasPeer { disconnectWhite() } else { drop(recoverable: false) }
  }
  func drop(recoverable: Bool = true, source: Int = #line) {
    if control != nil || video != nil {
      SoundTrace.note(40, source, recoverable ? 1 : 0)
    }
    let grace = recoverable && phase == .background && started
    releaseAfterLoss?.cancel()
    releaseAfterLoss = nil
    let a = control
    let b = video
    control = nil
    video = nil
    token = ""
    if let media { lastCounts = media.counts }
    media?.close()
    media = nil
    report = nil
    info.link(false)
    clear(keepDesktop: grace)
    if grace {
      // A short Wi-Fi handover need not dismantle the desktop. Never hold it
      // indefinitely after a sleeping client, failed connection or app crash.
      let job = DispatchWorkItem { [weak self] in
        guard let self, !self.info.connected, self.started else { return }
        self.releaseAfterLoss = nil
        self.clear()
      }
      releaseAfterLoss = job
      DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: job)
    }
    heartbeat()
    a?.lost = nil
    b?.lost = nil
    a?.close()
    b?.close()
    status?(.offline)
  }
  private func join(_ link: PipeLink, _ m: Control) {
    guard m.currentRevision, permitsIncoming() else { link.close(); return }
    // A new authenticated hello never steals a healthy session. Retire
    // a dead half-open or expired peer by the same rules as the watchdog.
    if m.kind == .hello, m.screen?.valid == true, let c = control, expired(c, at: now()) {
      drop()
    }
    if m.kind == .hello, let d = m.screen, d.valid, control == nil {
      control = link
      if statistics != nil {link.echoTimes=PipeLink.EchoTimes()}
      appliedReceipts = m.applied == true
      acceptsWindowCandidate = m.wantsWindowCandidate == true
      screen = d
      requestedVisible = m.visible ?? true
      visibilityID = m.id
      token = Pair.random().base64EncodedString()
      since = now()
      link.lost = { [weak self, weak link] in
        guard let self, let link, self.control === link else { return }
        self.drop()
      }
      link.messages { [weak self, weak link] msg in
        guard let self, let link, self.control === link else { return }
        self.command(msg)
      }
      link.acceptsInput = true
      media = route.flatMap { MediaSender($0) }
      var accepted = Control(.join, stamp:now(), ticket:token, version:Control.wireRevision, echo:m.stamp)
      accepted.mediaPort = media?.offer
      #if BR_DUPLEX
        supportsSound = m.soundRevision == SoundPacket.revision
        if supportsSound {accepted.soundRevision=SoundPacket.revision}
      #endif
      supportsRegions = m.regionRevision == RegionFrame.version && codec == .hevc
      if supportsRegions {accepted.regionRevision=RegionFrame.version}
      regionFrames=0;regionShortcuts=0;regionCopies=0;regionBytes=0
      comparisons=RegionSender.Comparisons()
      changeTotals=ChangeTotals()
      link.send(accepted)
      return
    }
    guard m.kind == .video, control != nil, video == nil, !token.isEmpty, token == m.ticket else {
      link.close()
      return
    }
    if media?.connect(m,ticket:token) != true { media = nil }
    supportsSound = supportsSound && m.soundRevision == SoundPacket.revision
    acceptsOpeningMedia = media != nil && m.openingDatagram==true
    media?.recover = { [weak self] in self?.recoverMedia() }
    media?.fastPath = { [weak self] in
      guard let self, let c=self.control, !c.closed, self.phase == .live, self.video != nil else {return false}
      return self.firstShown && !self.adaptive.constrained && self.adaptive.rtt<0.065 &&
        now()-c.last<0.36 && self.readyToControl()
    }
    media?.returned = { [weak self] in
      guard let self, let c=self.control, !c.closed, self.phase == .live,
            self.video != nil, self.readyToControl() else {return}
      self.recoverBackup(at:now(),control:c)
    }
    media?.verify = { [weak self] id in
      guard let self, self.phase == .live else { return }
      self.control?.send(Control(.mediaCheck,epoch:self.epoch,id:id))
    }
    token = ""
    video = link
    pathRTT = min(0.5, max(0.001, now()-since))
    link.lost = { [weak self, weak link] in
      guard let self, let link, self.video === link else { return }
      self.drop()
    }
    link.packet = { [weak link] _ in link?.close() }
    link.writable = { [weak self, weak link] in
      // The socket may drain before a remote receipt. Retry the most
      // recent waiting change even when no more source frames arrive.
      guard let self, let link, self.video === link, self.fresh, self.phase == .live else { return }
      self.submit()
    }
    paired?()
    guard video === link else { return }
    if m.id >= visibilityID, let visible = m.visible {
      requestedVisible = visible
      visibilityID = m.id
    }
    releaseAfterLoss?.cancel()
    releaseAfterLoss = nil
    // The console may have changed with no peer attached. Resolve it on
    // both authenticated links before announcing even a hidden desktop.
    info.lock(!readyToControl())
    info.visibility(requestedVisible)
    info.link(true)
    heartbeat()
    transition(reuse: started)
  }
  func physical(own: Bool = false, source: Int = #line, origin: LocalOrigin? = nil) {
    let old = epoch
    let wasLive = phase == .live
    info.physical(now(), own: own)
    guard old != epoch, !pauseScheduled else { return }
    SoundTrace.note(41, source, own ? 1 : 0)
    if wasLive && phase == .local { origin?.trace() }
    media?.pause()
    // Immediately revoke the epoch. No screen calls, IO or UI work inside the tap.
    pauseScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.pauseScheduled = false
      if self.phase == .local {
        self.transition()
      } else if !self.info.connected && self.started {
        self.clear()
      }
    }
  }
  func lock(_ locked: Bool, source: Int = #line) {
    if !locked && info.locked && !readyToControl() { return }
    let old = epoch
    info.lock(locked)
    if old != epoch { SoundTrace.note(42, source, locked ? 1 : 0); transition() }
  }
  private func clear(keepDesktop: Bool = false) {
    let oldSound=sound
    sound=nil
    oldSound?.stop()
    cancelOpening()
    media?.pause()
    previousBase = 0
    regions = nil
    lastReliableID = 0
    lastBypass = -Double.infinity
    returningToUDP = false
    smallerRepair = false
    actionClock = CaptureActions()
    reviewingSince=nil
    captureDamage.removeAll()
    screenDetail=ScreenDetail()
    lastDrag = nil
    ackTokens.removeAll()
    confirmed = nil
    repairPending = false
    activity.set(false)
    releaseInput()
    if started {
      if keepDesktop {
        suspend?()
      } else {
        started = false
        end?()
      }
    }
    streamTarget = nil
    usingSourceRaster=false
    sent.removeAll()
    flight = 0
    pacingUntil = 0
    firstShown = false
    minShown = nextID &+ 1
    scheduled?.cancel()
    scheduled = nil
    scheduledAt = 0
    preparing = false
    if adaptive.capacity > 0 && firstAck {
      rememberedCapacity=adaptive.capacity
    }
    resetSessions()
    upgradeBegan=nil
    beforeResize=0
    detail=StillPolicy()
    progress=Refinement()
    hoverSince=0
    hoverSent=0
    sourceClock = SourceCadence()
    lastPictureAction=0
    lastSubmission=0
    creditWaitStarted=nil
    editUntil=0
    following=nil
    lastCapture=0
    repaired=false
    health=EncoderHealth()
    lastAutomaticSetup=nil
    latest = nil
    firstAck = false
    needKey = true
    fresh = false
    encoding = 0
    refined = false
    let size = screen?.qualitySize(1) ?? (0, 0)
    adaptive = Adaptive(pixels: size.0 * size.1)
    if phase == .live {
      adaptive.bootstrap(rtt:pathRTT,remembered:now()-measuredAt<25 ? rememberedCapacity : 0)
    }
    resetSample()
    nextDue = 0
    lastReport = now()
    report = nil
  }
  private func announce(_ kind: Control.Kind = .state, echo:Double? = nil) {
    var state=Control(kind, epoch:epoch, id:visibilityID, stamp:now(), phase:phase, echo:echo)
    if kind == .state, phase == .live, hasPeer, codec == .hevc,
       let lastSetup, lastSetup.desktop==screen, lastSetup.regions==supportsRegions {
      state.warmHEVC=lastSetup.sets
    }
    control?.send(state)
  }
  private func transition(reuse: Bool = false) {
    // A visibility change or a wake can race the lock notification.
    // Never publish a provisional live epoch or its decoder setup.
    if phase == .live && !readyToControl() { info.lock(true) }
    if statistics != nil {
      entry=[Double](repeating:0,count:entry.count)
      noteEntry(0,epoch:epoch)
    }
    // Invalidate video and input together. Only a background hold retains the display lease.
    announce()
    let continuing = phase == .live && started && reuse
    clear(keepDesktop: phase == .background || continuing)
    status?(phase)
    if phase == .live, let d = screen {
      // Recheck after teardown as well, before any capture or audio begins.
      guard readyToControl() else { lock(true); return }
      started = true
      activity.set(true)
      media?.start(epoch)
      if supportsSound,let control {
        let e=epoch
        sound=DesktopSound(epoch:e,link:control,media:media) { [weak self] in
          guard let self else{return false}
          return self.epoch==e && self.phase == .live && self.requestedVisible &&
                 !self.pauseScheduled && self.video != nil
        }
      }
      prepareEncoder(d)
      report = video?.net.startDataTransferReport()
      since = now()
      noteEntry(1,epoch:epoch)
      if continuing, let resume { resume(d, epoch) } else { begin?(d, epoch) }
    }
  }
  // All control-channel and ownership work stays on main. Creating and
  // retiring VT sessions can synchronously wait for another process.
  private var backup:OutputEncoder?
  private var backupSize=(0,0)
  private var setupID:UInt64=0
  private var setupTask:BlockOperation?
  private var resizing=false
  private var repaired=false
  private var health=EncoderHealth()
  private var replacementReady=false
  private var lastAutomaticSetup:Double?
  private func repairSession() {
    guard !repaired else {reject("Video encoder unavailable");return}
    repaired=true
    resetSessions()
    needKey=true
    fresh=true
    schedule(now()+0.08)
  }

  private func resetSessions() {
    setupID &+= 1
    setupTask?.cancel()
    setupTask=nil
    resizing=false
    replacementReady=false
    health.changedSession()
    backup=nil
    backupSize=(0,0)
    encoder=nil
    dims=(0,0)
  }
  private func prepareEncoder(_ d:Desktop) {
    preparing=true
    let source = adaptive.scale==1 ? (raster(d,planning:true) ?? d) : d
    requestSession(source.qualitySize(adaptive.scale),rate:adaptive.bps,initial:true)
  }
  private func requestSession(_ size:(Int,Int), rate:Int, initial:Bool, replacement:Bool=false) {
    guard !resizing else {return}
    resizing=true
    setupID &+= 1
    let ticket=setupID, e=epoch, selected=codec, fps=adaptive.fps
    // A safe region substitution also needs the codec's disposable layer
    // when the two authenticated TCP connections are the only available path.
    let datagrams = media?.negotiated == true || supportsRegions
    let retiring=replacement ? encoder.map(ObjectIdentifier.init) : nil
    // One spare is enough for fast transitions between motion and detail.
    // Release any other cached session before queueing a third allocation.
    if !initial && (replacement || backupSize != size) {
      backup=nil
      backupSize=(0,0)
      replacementReady=false
    }
    let operation=BlockOperation { [weak self] in
      let created=try? OutputEncoder(selected,size.0,size.1,rate,fps:fps,datagrams:datagrams)
      DispatchQueue.main.async {
        guard let self, self.setupID==ticket, self.epoch==e, self.phase == .live else {return}
        self.setupTask=nil
        self.preparing=false
        self.resizing=false
        if replacement {
          // A healthy network may still have an encoder suppressing most
          // pictures. The active one keeps serving until the new one exists.
          guard let created, let retiring,
                self.encoder.map(ObjectIdentifier.init)==retiring,
                self.dims==size, self.codec==selected else {self.submit();return}
          self.backup=created
          self.backupSize=size
          self.replacementReady=true
          self.fresh = self.latest != nil
          self.submit()
          return
        }
        guard let created else {
          guard selected == .hevc else {
            self.reject("Video encoder unavailable")
            return
          }
          self.codec = .h264
          self.resetSessions()
          self.needKey=true
          self.submit()
          return
        }
        if initial {
          self.noteEntry(7,epoch:e)
          self.encoder=created
          self.dims=size
        } else {
          self.backup=created
          self.backupSize=size
        }
        // Resolve size and the latest buffer again. A new edit may already have
        // cancelled the still, or a newer estimate may now favor a different size.
        self.submit()
      }
    }
    setupTask=operation
    Encoder.creation.addOperation(operation)
  }
  private func ensureSession(_ size:(Int,Int),rate:Int) -> Bool {
    if replacementReady {
      // Once prepared, block new submissions until all older completions
      // have drained. The first picture after the swap must be independent.
      guard encoding==0 else {return false}
      replacementReady=false
      if let renewed=backup, backupSize==size, dims==size, renewed.codec==codec {
        encoder=renewed
        beforeResize=0
        health.changedSession()
        needKey=true
      }
      backup=nil
      backupSize=(0,0)
    }
    if dims==size && encoder != nil {return true}
    guard encoding==0 else {return false}
    guard let ready=backup, backupSize==size, ready.codec==codec else {
      requestSession(size,rate:rate,initial:false)
      return false
    }
    backup=encoder
    backupSize=dims
    encoder=ready
    health.changedSession()
    dims=size
    beforeResize=0
    needKey=true
    return true
  }
  func reject(_ reason: String, source: Int = #line) {
    // ScreenCaptureKit can report the end of the stream before macOS
    // delivers its lock notification. Retain the authenticated sockets.
    if hasPeer && (info.locked || !readyToControl()) {
      lock(true)
      return
    }
    SoundTrace.note(43, source)
    // Failure of one display or capture must not revoke the owner's
    // standing permission to listen. The next attempt requires a fresh gesture.
    guard reconnectListener?() == true else {
      control?.send(Control(.state, epoch: epoch, id: visibilityID, phase: .denied))
      stop()
      failure?(reason)
      return
    }
    disconnectWhite()
  }
  func disconnectWhite(source: Int = #line) {
    SoundTrace.note(44, source)
    let retired = control, pictures = video
    control = nil
    video = nil
    info.physical(now())
    if let retired {
      retired.finish(.state, epoch: epoch, visibility: visibilityID, video: pictures, phase: .denied)
    } else { pictures?.close() }
    drop(recoverable: false)
  }
  private func recoverMediaCredits() {
    // Everything superseded by this refresh has been intentionally retired.
    // It cannot hold a window slot or trigger a transport timeout.
    sent.removeAll()
    flight = 0
    media?.retire()
  }
  private func cancelOpening() {
    openingRetry?.task.cancel()
    openingRetry=nil
  }
  // A proved path can deliver the first HEVC picture without waiting for
  // TCP slow start. There is only one ID in flight before its first receipt.
  // When that receipt is late, send the exact same bytes once over TLS.
  private func insureOpening(_ bytes:Data, id:UInt64, epoch e:UInt64, video link:PipeLink) {
    cancelOpening()
    let work=DispatchWorkItem { [weak self,weak link] in
      guard let self, self.epoch==e, self.openingRetry?.id==id,
            let pending=self.openingRetry else { return }
      self.openingRetry=nil
      guard let link,self.video === link,!link.closed,self.phase == .live,
            !self.firstAck,let record=self.sent[id],self.readyToControl() else {return}
      let extra=pending.bytes.count
      self.sent[id]=(record.0,record.1+extra,record.2,record.3)
      self.flight+=extra
      self.largestFlight=max(self.largestFlight,self.flight)
      self.lastReliableID=id
      self.noteEntry(14,epoch:e,at:Double(extra))
      self.media?.countReliableOpening()
      link.sendData(pending.bytes)
    }
    openingRetry=(id,bytes,work)
    let wait=min(0.16,max(0.08,adaptive.rtt*2+0.045))
    DispatchQueue.main.asyncAfter(deadline:.now()+wait,execute:work)
  }
  private func recoverMedia() {
    guard phase == .live, firstAck, latest != nil else { return }
    returningToUDP = false
    smallerRepair = false
    recoverMediaCredits()
    repairPending = true
    fresh = true
    submit()
  }
  private func command(_ m: Control) {
    // Socket ordering protects the request, the revision rejects replies to earlier Space changes.
    if m.kind == .leave {
      drop(recoverable: false)
      return
    }
    if m.kind == .visibility, let visible = m.visible, m.id > visibilityID {
      requestedVisible = visible
      visibilityID = m.id
      guard video != nil else { return }
      let previous = phase
      info.visibility(visible)
      heartbeat()
      if phase != previous { transition(reuse: previous == .background) } else { announce() }
      return
    }
    guard video != nil else { return }
    switch m.kind {
    case .sound:
      if phase == .live,m.epoch==epoch,!pauseScheduled {
        sound?.control(m,shown:firstShown)
      }
    case .ping:
      if let press=m.checkingPress,press>0,m.layout==nil {
        let checkedFrom=now()
        let held = m.epoch==epoch && phase == .live && firstShown &&
          press<=info.lastID && !pauseScheduled && !restoring() &&
          holdingWindow?(epoch,press)==true && readyToControl()
        var reply=Control(.pong,epoch:epoch,id:visibilityID,stamp:now(),phase:phase,echo:m.stamp)
        reply.checkingPress=press
        reply.stillHeld=held
        if held {control?.echoTimes?.verified+=1} else {control?.echoTimes?.rejected+=1}
        control?.send(reply)
        gripDuration?(now()-checkedFrom,held)
        return
      }
      if let name = m.layout, m.epoch == epoch, phase == .live, firstAck,
        now() >= m.stamp, now() - m.stamp < 0.65, readyToControl() {
        layout?(name)
      }
      announce(.pong, echo:m.layout == nil ? m.stamp : nil)
    case .geometry:
      if let d = m.screen, d.valid, screen != d {
        screen = d
        if phase == .live {
          info.invalidate()
          transition()
        }
      }
    case .wake:
      if !pauseScheduled, !restoring(), let action = m.stroke?.action, now() >= m.stamp,
        now() - m.stamp < 0.65,
        info.wake(action, epoch: m.epoch, at: now(), active: true)
      {
        transition()
      }
    case .mediaCheck:
      if m.epoch == epoch && phase == .live { media?.absent(m.id) }
    case .repair:
      guard m.epoch == epoch, phase == .live, sent[m.id] != nil,
            firstAck || (openingRetry?.id==m.id && m.fragments?.isEmpty==false) else { return }
      // A repeated repair must fit both the byte window and about one
      // frame and a half of capacity. Never double the weak link's debt.
      let repeatBudget = adaptive.constrained ? 0 :
        min(adaptive.flightBudget-flight, Int(min(adaptive.capacity,200_000_000)*0.026/8))
      let cost = media?.requested(m, at: now(), rtt: adaptive.rtt, repeatBudget:repeatBudget) ?? 0
      if cost > 0, let record = sent[m.id] {
        if !firstAck {noteEntry(15,epoch:epoch,at:Double(cost))}
        sent[m.id] = (record.0,record.1+cost,record.2,record.3)
        flight += cost
        pacingUntil = max(now(),pacingUntil) + adaptive.transmitPeriod(cost)
      }
    case .ack:
      guard m.epoch == epoch, phase == .live else { return }
      if let id=m.primedArea,supportsRegions,id>0,id<=m.id,m.id<=nextID {
        regions?.seedConfirmed(id)
      }
      if let id=m.decodedBase,id<=m.id {regions?.confirm(id)}
      if m.regionRevision==0, supportsRegions,m.id>0,m.id<=nextID {
        // The client rejected a disposable update. Its video decoder is
        // still intact. Supply an ordinary frame even if the screen is idle.
        supportsRegions=false
        fresh = latest != nil
        schedule(now())
      }
      if let id = m.decodedBase, id <= m.id, id > (confirmed?.id ?? 0), let token = ackTokens[id] {
        confirmed = (id,token)
      }
      if m.phase == .live {
        if firstAck && m.id >= minShown && m.id <= nextID { firstShown=true }
        return
      }
      if let (sentAt, charged, isKey, n) = sent.removeValue(forKey:m.id) {
        let t = now()
        flight = max(0,flight-charged)
        if let media {
          media.acknowledged(m.id,at:t)
          // A higher admissible picture proves that superseded temporal
          // frames no longer matter. Don't count them as delivered bytes.
          for id in sent.keys where id < m.id {
            if let older = sent.removeValue(forKey:id) { flight = max(0,flight-older.1) }
          }
        }
        detail.received(m.id)
        maxAge=max(maxAge,t-sentAt)
        decodeDepth=max(decodeDepth,Int(m.depth ?? 0))
        var elapsed = t - sentAt
        // A previous minimum RTT can survive a path change. For slower
        // links prefer the duration on the sender's own monotonic clock.
        // Use the forward estimate only for unusually delayed ACKs.
        if let reported=m.echo, reported>0, reported.isFinite,
            !adaptive.constrained || adaptive.rtt<=0.045 ||
            elapsed-reported>max(0.050,adaptive.rtt*0.55) {
          elapsed = min(elapsed,reported)
        }
        if firstAck && adaptive.constrained && adaptive.rtt>0.045 {
          if !isKey {
            adaptive.movingReceipt()
            adaptive.spacing(m.stamp,sent:sentAt,bytes:n)
            adaptive.delivery(bytes:n,elapsed:elapsed,first:false)
          }
        } else {
          adaptive.delivery(bytes:n,elapsed:elapsed,first:!firstAck)
        }
        measuredAt=t
        if !firstAck {
          cancelOpening()
          noteEntry(12,epoch:epoch)
          firstAck = true
          lastReport = t
          resetSample()
          report = video?.net.startDataTransferReport()
          // The startup key has drained. Do not pace again for its bytes.
          pacingUntil=0
          nextDue=0
        } else {
          if !(isKey && adaptive.constrained && adaptive.rtt>0.045) {acknowledged += n}
          receipts += 1
          adaptive.acknowledged(after:t-sentAt)
        }
        submit()
      }
    case .keyframe:
      if epoch == m.epoch && phase == .live && firstAck {
        if media != nil { recoverMediaCredits() }
        firstShown=false
        minShown=nextID &+ 1
        releaseInput()
        needKey = true
        fresh = true
        submit()
      }
    case .input:
      receiveInput(m)
    default: break
    }
  }
  private func applyInput(_ m:Control,arrived:Double,reviewBegan:Double=0,
                          checked:Double=0,reviewed:Int=0) {
    guard let event=m.stroke else {return}
    if info.accept(m, at: now(), frameReady: firstShown) {
      if let name = m.layout { layout?(name) }
      if event.action.deliberate {
        let at=now()
        detail.activity(at)
        progress.input(at)
      } else if event.action == .move || event.action == .drag {
        // Only an accepted, current-epoch movement can affect scheduling.
        // Keep the earliest input in a burst until its image is captured.
        let at = now()
        if hoverSince <= hoverSent || at-hoverSince > 0.11 {
          hoverSince = at
          if at-hoverSent >= 0.065 {
            detail.activity(at)
            progress.input(at)
          }
        }
      }
      post?(event)
      let posted = now()
      actionClock.mark(m.id, at: posted)
      if supportsRegions {sourceChange.posted(event,id:m.id,at:posted)}
      trackWindow?(event,epoch,m.id)
      if statistics != nil {
        dispatchTime = max(dispatchTime, posted - arrived)
        if let observe {
          let action:Int
          switch event.action {
          case .move:action=1
          case .drag:action=2
          case .scroll:action=3
          default:action=0
          }
          if action != 0 {
            observe(Observation(epoch:epoch,id:m.id,receive:arrived,finish:posted,action:action,
                                capture:reviewBegan,submit:checked,queued:reviewed))
          }
        }
        switch event.action {
        case .move: moves += 1
        case .drag:
          drags += 1
          if let lastDrag {
            longestDragGap = max(longestDragGap, posted - lastDrag)
            if posted - lastDrag > 0.025 { dragGaps += 1 }
          }
          lastDrag = posted
        case .scroll: scrolls += 1
        case .down, .up: lastDrag = nil
        default: break
        }
      }
      if appliedReceipts && event.action.deliberate { control?.send(Control(.applied, epoch: epoch, id: m.id)) }
    } else if m.epoch == epoch && now() - m.stamp >= 0.65 {
      releaseInput()
    }
  }
  private func expired(_ c: PipeLink, at time: Double) -> Bool {
    c.closed || time-c.last > (video != nil && (!info.visible || info.locked) ? 18.0 : 2.5) ||
      (video == nil && time-since > 4)
  }
  private func recoverBackup(at t:Double,control c:PipeLink) {
    // TCP may still have an unacknowledged tail after a radio outage.
    // Once a full-sized probe has made a verified round trip, use the
    // last decoded reference to bridge it without waiting for that tail.
    if let m = media, m.ready, let proof = m.returnProof {
      if t-proof > 1.5 || sent[lastReliableID] == nil {
        m.consumeReturn()
      } else if firstShown, confirmed != nil, encoder?.longTerm == true,
                latest != nil, !needKey, !repairPending, !refined, !resizing,
                t-c.last < 0.36, t-lastBypass > 0.9, !adaptive.constrained,
                t-measuredAt > max(0.095,adaptive.rtt*1.8+0.045) {
        m.consumeReturn()
        lastBypass = t
        recoverMediaCredits()
        repairPending = true
        returningToUDP = true
        smallerRepair = false
        fresh = true
        submit()
      }
    }
  }
  private func tick() {
    let t = now()
    guard let c = control else { return }
    if t - c.last > 0.65 && phase == .live { releaseInput() }
    if expired(c, at: t) {
      drop()
      return
    }
    if phase == .locked {
      // A missed unlock notification can only take us to local ownership.
      if readyToControl() { lock(false) }
      return
    }
    if hasPeer {inspectConsole()}
    guard phase == .live, let v = video else { return }
    sound?.tick()
    media?.check(t,rtt:adaptive.rtt,controlAge:t-c.last)
    recoverBackup(at:t,control:c)
    let age = sent.values.map { t - $0.0 }.max() ?? 0
    let dataTimeout = min(14.0,max(3.5,Double(flight)*8/450_000+0.8))
    if age > dataTimeout || (!firstAck && t - since > max(8.0,dataTimeout+1)) {
      drop()
      return
    }
    if firstAck && t - lastReport >= 0.5 {
      let filteredAge = adaptive.constrained && adaptive.rtt>0.045 ?
        (sent.values.filter{!$0.2}.map{t-$0.0}.max() ?? 0) : age
      let dt = t - lastReport
      let bytes = acknowledged
      let blocked = Double(skipped) / Double(max(1, attempts))
      let gated = Double(waiting) / Double(max(1, attempts))
      let moving = changes > 8
      let captured = changes, submitted = transmitted
      let frames = receipts, dimensions = dims, target = adaptive.bps, hz = adaptive.fps
      let e = epoch
      let high=largestFlight, depth=decodeDepth
      let captureMs=captureDelay*1000/Double(max(1,captured))
      let encodeMs=encodeDelay*1000/Double(max(1,submitted))
      let ackMs=maxAge*1000, format=codec
      let input = statistics == nil ? "" : String(format: ",%d,%d,%d,%d,%.2f,%.3f",
        moves, drags, scrolls, dragGaps, longestDragGap*1000, dispatchTime*1000)
      let checks = statistics == nil ? "" : String(format:",%d,%d,%.3f",reviewedCount,reviewedPeak,
        1000*reviewedTime/Double(max(1,reviewedCount)))
      report?.collect(queue: .main) { [weak self] r in
        guard let self, self.epoch == e else { return }
        let p = r.aggregatePathReport
        let loss =
          Double(p.retransmittedTransportByteCount) / Double(max(1, p.sentTransportByteCount))
        let latency = p.transportSmoothedRTT > 0 ? p.transportSmoothedRTT : self.adaptive.rtt
        if bytes > 0 || filteredAge > 0.15 {
          let excess = self.adaptive.excess(oldest: filteredAge, latency: latency)
          self.adaptive.measure(
            bytes: bytes, interval: dt, latency: latency, variation: p.transportRTTVariance,
            loss: loss, queue: excess, blocked: blocked, moving: moving, waiting: gated)
          if let record = self.statistics {
            let a = self.adaptive
            record(String(format:
              "%.3f,%d,%d,%d,%.0f,%d,%.1f,%.1f,%.1f,%.1f,%.1f,%.3f,%.3f,%.3f,%d,",
              t - self.since, dimensions.0, dimensions.1, target, Double(bytes) * 8 / dt, hz,
              Double(frames) / dt, latency * 1000, a.jitter * 1000, a.ackBudget * 1000,
              excess * 1000, loss, blocked, gated, a.window) + a.reason
              + String(format: ",%.2f,%.2f,%.4f,%d,%d,%.0f,%d,%.3f,%.3f,%.2f,", Double(captured) / dt,
                       Double(submitted) / dt, dt, high, min(Int(Int32.max),a.flightBudget),a.capacity,depth,
                       captureMs,encodeMs,ackMs) + (format == .hevc ? "hevc" : "h264") + self.mediaSample() + input
                   + ",\(self.regionFrames),\(self.regionShortcuts),\(self.regionCopies),\(self.regionBytes)" + checks
                   + self.comparisons.row + (self.control?.echoTimes?.take() ?? ",0,0,0,0,0")
                   + self.changeTotals.row + self.entrySample)
          }
        }
      }
      lastReport = t
      report = (media?.ready == true ? c : v).net.startDataTransferReport()
      resetSample()
    }
    if firstAck && !refined && t - lastCapture > 0.22 && latest != nil && flight==0
      && encoding==0 && t-lastQuality>0.5 && canRefine(t) {
      lastQuality=t
      refined = true
      fresh = true
      // A new session forces an IDR on installation. Until then the current
      // reference can still carry a new edit without another keyframe.
      if !slowStill || dims.0*dims.1==fullPixels {needKey=true}
    }
    submit()
  }
  func frame(_ buffer: CVPixelBuffer, epoch e: UInt64, generated:Double=0,damage:[CGRect]=[]) {
    guard e == epoch, phase == .live, started else { return }
    let arrived=now()
    if !firstAck {
      if generated>0 { noteEntry(8,epoch:e,at:generated) }
      noteEntry(9,epoch:e,at:arrived)
    }
    if editUntil>arrived && fresh && !needKey {
      following=(buffer,generated>0 ? generated:arrived,damage)
      return
    }
    editUntil=0
    following=nil
    revision &+= 1
    latest = buffer
    captureDamage=damage
    fresh = true
    let t=now()
    let detailed=slowStill && refined && encoder != nil && !needKey
    detail.newFrame(t,last:lastCapture,detailed:detailed,
                    full:detailed && dims.0*dims.1==fullPixels,fps:adaptive.fps)
    refined = detail.held
    progress.capture(keep:refined)
    if detailed && !refined {beforeResize=dims.0}
    lastCapture = t
    lastGenerated = generated>0 && generated<=lastCapture && lastCapture-generated<1 ? generated : lastCapture
    sourceClock.observe(lastGenerated)
    if refined && detail.canExpedite(t,last:lastGenerated) && encoder?.explicitQP==true &&
        encoding>0 && !needKey {
      let life=min(0.078,max(0.033,1.6/Double(adaptive.fps)))
      editUntil=lastGenerated+life
      let key=revision
      DispatchQueue.main.asyncAfter(deadline:.now()+max(0,editUntil-t)) { [weak self] in
        self?.expireEdit(e,key)
      }
    }
    captureDelay += lastCapture-lastGenerated
    changes += 1
    submit()
  }
  private func schedule(_ due:Double) {
    guard scheduled==nil || due<scheduledAt-0.001 else {return}
    scheduled?.cancel()
    scheduledAt=due
    let e=epoch
    let task=DispatchWorkItem { [weak self] in
      guard let self,self.epoch==e else {return}
      self.scheduled=nil
      self.submit()
    }
    scheduled=task
    DispatchQueue.main.asyncAfter(deadline:.now()+max(0.0002,due-now()),execute:task)
  }
  private func submit() {
    guard regions?.preparing != true else {return}
    if encoding>0,supportsRegions,regions?.wantsVacancy==true {return}
    if !fresh && !needKey && refined && slowStill && progress.outstanding && firstAck &&
        !preparing && !resizing && encoding==0 && phase == .live &&
        latest != nil && sent.count<2 && video?.pending==0 {
      if let due=progress.advance(at:now(),last:lastCapture,rtt:adaptive.rtt) {
        schedule(due)
        return
      }
      fresh=true
    }
    guard !preparing, fresh, phase == .live, let d = captureTarget, let b = latest, let v = video else {
      return
    }
    let t = now()
    if editUntil>0 && t>=editUntil && following != nil {
      expireEdit(epoch,revision)
      return
    }
    let urgent=firstAck && firstShown && slowStill && refined && !needKey &&
      !progress.increment && encoder?.explicitQP==true && sent.count<=2 &&
      detail.canExpedite(t,last:lastGenerated) && t-lastGenerated<0.085
    // The first real hover update may use the next encoder slot early.
    // Keep the byte budget, one outstanding encoder slot and all reference
    // dependencies. Never force an extra frame on a static desktop.
    let hoverFrame = firstShown && !needKey && !refined && !adaptive.constrained &&
      hoverSince > hoverSent && lastGenerated >= hoverSince && t-hoverSince < 0.11 &&
      t-hoverSent > 0.025 && encoding == 0 && sent.count <= 2 && v.pending == 0
    // On a native 60 Hz source, use its timestamps instead of a second
    // free-running 60 Hz timer with an arbitrary phase. The wire byte
    // budget and in-flight caps remain authoritative.
    let pacedBySource = firstAck && !adaptive.constrained && !refined && adaptive.fps == 60
      && sourceClock.canSend(at: t)
    // An irregular 120 Hz source can deliver the first post-input image
    // just ahead of the normal 60 Hz slot. Spend at most part of that slot
    // on a real, ready region. Keep the following deadline unchanged.
    let inputAtCapture=actionClock.through(lastGenerated)
    let advance=firstShown && !urgent && !needKey && !hoverFrame && !pacedBySource &&
      !refined && !resizing && !repairPending && !adaptive.constrained && adaptive.fps==60 &&
      inputAtCapture>lastPictureAction && t-lastSubmission>=0.011 &&
      nextDue>t+0.0015 && nextDue<=t+0.006 && t-lastCapture<0.002 &&
      t-lastGenerated<0.012 && encoding==0 && sent.count<=2 && v.pending==0 &&
      supportsRegions && regions?.wantsVacancy==true
    // Prepare one delta while the previous frame is on the wire. Never
    // predict more than one source interval, or a key/still frame's cost.
    let pacedMotion = firstAck && adaptive.constrained && !needKey && !refined &&
      !hoverFrame && adaptive.rtt > 0.045
    let lead = pacedMotion && motionCost > 0.012
      ? min(0.018,1.0/Double(adaptive.fps),motionCost+0.0006) : 0.009
    let due=urgent ? 0 : max(needKey || hoverFrame || pacedBySource || advance ? 0 : nextDue-0.0015,pacingUntil-lead)
    guard t>=due else { schedule(due);return }
    guard encoding < (adaptive.constrained ? 1 : 2) else { return }
    attempts += 1
    // The TLS socket's write queue does not own the UDP window. Keep
    // its old two-frame limit for keys, refinements and normal recovery.
    let otherPath = media?.ready == true && firstAck && !needKey && !refined &&
      (!repairPending || returningToUDP) && t - lastBypass < 1.5 && v.pending <= 3
    guard v.pending < 2 || otherPath else { skipped += 1; return }
    guard urgent || flight < adaptive.flightBudget || (sent.count<2 && t>=pacingUntil)
      else {waiting+=1;return}
    guard sent.count + encoding < (firstAck ? adaptive.window : 1) else {
      waiting += 1
      return
    }
    // During a gap in BOTH directions several captures can carry the
    // exact same pointer position. Leave room for more recent samples in
    // the existing credit window instead of filling it with those frames.
    // New input, receipts and refreshes re-enter submit() immediately.
    // An initially fast path can stop returning receipts while the first
    // desktop is being composited. Do not spend the entire window on
    // stale animation, especially before the first actionable picture.
    // Recheck on each ACK or new input and always allow bounded progress.
    if firstAck,!urgent,!refined,!resizing,!needKey,!repairPending,
       adaptive.level==0,adaptive.rtt<0.065,sent.count>=4,flight>=65_536,
       t-measuredAt>max(0.065,adaptive.rtt*1.6),
       inputAtCapture==lastPictureAction {
      let due=min(measuredAt+0.24,lastSubmission+0.085)
      if t<due {
        if statistics != nil && creditWaitStarted==nil {creditWaitStarted=t}
        schedule(due)
        return
      }
    }
    let slots=adaptive.window-sent.count-encoding
    if firstShown,supportsRegions,!urgent,!refined,!resizing,!needKey,!repairPending,
       !progress.increment,adaptive.fps>=45,sent.count>=4,(1...3).contains(slots),
       t-measuredAt>max(0.075,adaptive.rtt*1.8),
       inputAtCapture>0,inputAtCapture==lastPictureAction,sourceChange.recentMotion(at:t) {
      let periods=slots==3 ? 2 : slots==2 ? 4 : 7
      let deadline=lastSubmission+min(0.12,Double(periods)/Double(adaptive.fps))
      if t<deadline {
        if statistics != nil && creditWaitStarted==nil {creditWaitStarted=t}
        schedule(deadline)
        return
      }
    }
    let target = usingSourceRaster && !refined && adaptive.scale<1 ? (screen ?? d) : d
    let wanted = target.qualitySize(refined ? 1 : adaptive.scale)
    let sendLastDelta = firstAck && firstShown && !needKey && !refined &&
        encoding==0 && encoder != nil && beforeResize==0 && adaptive.rtt>0.045 &&
        adaptive.constrained && dims.0>wanted.0 && adaptive.level>=3
    // A sharp rise in measured capacity can lead the encoder budget by
    // one feedback window. Avoid starting a native 50/60 Hz reference on
    // the old reduced budget. Continue the existing moving stream instead.
    let pixelsPerSecond=Double(wanted.0*wanted.1*adaptive.fps)
    let upgrading = firstShown && !needKey && !refined && encoder != nil &&
      dims.0<wanted.0 && adaptive.fps>=45 && adaptive.capacity>Double(adaptive.bps)*2 &&
      Double(adaptive.bps)<pixelsPerSecond*0.026
    if !upgrading {upgradeBegan=nil}
    else if upgradeBegan==nil {upgradeBegan=t}
    let waitForBudget=upgradeBegan.map{t-$0<0.75} ?? false
    let size = sendLastDelta || waitForBudget ? dims : wanted
    if wanted==dims {beforeResize=0}
    if sendLastDelta {beforeResize=dims.0}
    var encodedRate = refined && adaptive.constrained && adaptive.rtt>0.045
      ? max(950_000,adaptive.bps) : adaptive.bps
    if !refined, !adaptive.constrained, !needKey, let media {
      encodedRate = media.rate(encodedRate,at:t,pixels:size.0*size.1)
    }
    let inspect = firstShown && firstAck && supportsRegions && !refined && !needKey &&
      !resizing && !repairPending && adaptive.level==0 && !adaptive.constrained &&
      size.0==CVPixelBufferGetWidth(b) && size.1==CVPixelBufferGetHeight(b)
    let ordinaryRate=encodedRate
    if inspect {
      screenDetail.inspect(b,at:t) { [weak self] marks,cost in
        guard let self,self.statistics != nil else{return}
        self.changeTotals.sample(marks,cost:cost)
      }
      if adaptive.rtt<0.065,v.pending==0,sent.count<=3 {
        encodedRate=screenDetail.budget(encodedRate,target:adaptive.bps,
                                         capacity:adaptive.capacity,pixels:size.0*size.1,at:t)
      }
      if statistics != nil,encodedRate>ordinaryRate {changeTotals.boost()}
    }
    encoderTarget = encodedRate
    // Reenter automatic rate control with a clean reference at the
    // recovered budget. A steady fast session never enters this branch.
    let restoringBudget=firstShown && adaptive.level==0 && size==wanted &&
      !adaptive.constrained && adaptive.fps>=45 &&
      Double(encodedRate)>=Double(size.0*size.1*adaptive.fps)*0.034
    // A new encoder starts with an intra frame on TLS. Keep the
    // working UDP chain during the same bypass interval, while the
    // old reliable write may still be stalled.
    if restoringBudget && !replacementReady && t-lastBypass>=1.5 {
      if backupSize==size && backup?.usedFrameBudget==true {
        backup=nil
        backupSize=(0,0)
      }
      if dims==size && encoder?.usedFrameBudget==true && !resizing &&
          (lastAutomaticSetup.map {t-$0>4} ?? true) {
        lastAutomaticSetup=t
        requestSession(size,rate:encodedRate,initial:false,replacement:true)
      }
    }
    let ready=ensureSession(size,rate:encodedRate)
    // Never block ownership or source delivery on the size switch. During
    // setup the existing reference can still deliver current edits. If this
    // submit has no new source, send nothing until the new session is ready.
    let onPrevious = !ready && resizing && encoder != nil && !refined &&
      firstShown && !needKey && encoding==0
    guard ready || onPrevious else {return}
    let bridge=sendLastDelta || (onPrevious && dims.0>size.0)
    guard !repairPending || encoding == 0 else { return }
    if repairPending && (confirmed == nil || encoder?.longTerm != true) { needKey = true }
    if needKey { confirmed = nil; ackTokens.removeAll() }
    let recovery = repairPending && !needKey ? confirmed : nil
    let bridgeUDP = returningToUDP && recovery != nil
    let compactReturn = bridgeUDP && smallerRepair
    returningToUDP = false
    smallerRepair = false
    repairPending = false
    nextID &+= 1
    let e = epoch
    let n = nextID
    let k = needKey
    if !firstAck {noteEntry(10,epoch:e)}
    let generated=lastGenerated, capturedAt=lastCapture, sourceVersion=revision
    // Capture callbacks can arrive after several newer pointer samples.
    // Report only the last action that actually preceded this capture.
    let afterInput = inputAtCapture
    if let began=creditWaitStarted {
      changeTotals.resumed(after:t-began,newInput:afterInput>lastPictureAction)
      creditWaitStarted=nil
    }
    lastPictureAction=max(lastPictureAction,afterInput)
    lastSubmission=t
    if advance,statistics != nil {changeTotals.advanced(nextDue-t-0.0015)}
    let subsequent=following
    following=nil
    editUntil=0
    encoding += 1
    fresh = false
    needKey = false
    // Carry the fractional period across callbacks so a 50 Hz target on
    // 60 Hz input does not accidentally halve the frame rate.
    let interval = 1 / Double(adaptive.fps)
    if hoverSince > hoverSent && lastGenerated >= hoverSince { hoverSent = t }
    sourceClock.submitted(at: t)
    nextDue = pacedBySource || hoverFrame || nextDue < t - interval ? t + interval : nextDue + interval
    let nativeUpdate=slowStill && refined
    let estimate:Int?
    if nativeUpdate && encoder?.explicitQP==true {
      estimate=progress.value(key:k,estimate:detail.quality(capacity:adaptive.capacity,pixels:fullPixels),
                              capacity:adaptive.capacity,pixels:fullPixels)
    } else {estimate=nil}
    // Keep the cost of resuming a scroll below a fraction of one RTT.
    // Spend bits on changed regions and preserve the static reference.
    let reserve=min(0.20,max(0.105,adaptive.rtt*1.20+adaptive.jitter*2))
    let expeditedLimit=urgent ? min(40_960,max(6_144,Int(adaptive.capacity*reserve/8))) : 0
    let feedbackQP=estimate.map { value -> Int in
      guard urgent else {return value}
      let budget=Double(expeditedLimit)/Double(max(1,fullPixels))
      // Full-surface movement can cost more than a smaller IDR at an
      // ordinary still QP. Fit one low-cost delta into the available window.
      return max(value,min(51,max(41,Int((51-3.3*log2(max(0.1,budget/0.0055))).rounded()))))
    }
    if urgent {detail.usedExpedite()}
    let refinement=progress.increment
    // A path can regain a short RTT before it regains its bitrate.
    // Keep explicit frame budgeting while the current size is underfed.
    let underBudget=Double(encodedRate)<Double(dims.0*dims.1*adaptive.fps)*0.034
    let lean = !refined && ((adaptive.rtt>0.045 && adaptive.level>=1) || underBudget)
    let eligible = !k && !refined && !bridge && !onPrevious && firstAck &&
      adaptive.fps>=30 && !underBudget && !waitForBudget
    let hz=adaptive.fps,token=confirmed?.token
    let submittedTo=encoder.map(ObjectIdentifier.init)
    // Reference identity and native size are the authority for patches.
    // Either authenticated transport can carry a disposable update.
    let regionEligible = supportsRegions &&
      encoder?.layered==true && !bridge && !onPrevious && !refined && !refinement &&
      !urgent && !resizing && dims.0==CVPixelBufferGetWidth(b) && dims.1==CVPixelBufferGetHeight(b)
    let focus = regionEligible
      ? sourceChange.focus(at:generated,damage:captureDamage,constrained:adaptive.constrained)
      : RegionFocus()
    if statistics != nil {changeTotals.submit(focus,eligible:regionEligible,udp:media?.ready==true)}
    let snapshot:CVPixelBuffer? = regionEligible ? b:nil
    let complete: (Picture?,RegionSender.Job?) -> Void = { [weak self] p,job in
      DispatchQueue.main.async {
        guard let self, self.epoch == e, self.phase == .live, let v = self.video else { return }
        guard self.encoder.map(ObjectIdentifier.init)==submittedTo else {return}
        self.encoding = max(0, self.encoding - 1)
        if self.repairPending { self.submit(); return }
        if p?.isRegion != true && self.health.completed(picture:p != nil,
          eligible:eligible && !self.resizing && !self.replacementReady,
          at:now()) {
          self.requestSession(self.dims,rate:encodedRate,initial:false,replacement:true)
        }
        guard var p, !k || p.intra else {
          // A rate-controlled encoder may skip a frame. Break dependency
          // only if the missing output was itself a requested keyframe.
          self.needKey = self.needKey || k || recovery != nil
          if self.revision == sourceVersion && !self.fresh {
            if self.detail.retry() {
              self.fresh=true
              self.schedule(now()+0.024)
            } else if !k {
              // Retry a missing reference only after bounded delta retries.
              self.fresh=true
              self.needKey=true
              self.schedule(now()+0.05)
            } else {
              // One more chance with a fresh session after a missing IDR.
              self.repairSession()
            }
          } else if self.fresh {self.submit()}
          return
        }
        let shortcut=p.isRegion
        if self.supportsRegions, !k, recovery==nil, let lane=self.regions {
          // An optional region key fragment may be larger than the
          // current desktop frame. Keep it off a backed-up path until
          // credits return, without ever withholding the picture itself.
          let noReceiptFor=now()-self.measuredAt
          let udp=self.media?.ready == true
          let limited = !udp || v.pending>0
          let stalled=self.sent.count>=2 && noReceiptFor>max(0.042,2.0/Double(hz))
          let nearLimit=self.sent.count+2>=self.adaptive.window
          let room=self.adaptive.flightBudget-self.flight
          let pauseSeed = (stalled && (limited || nearLimit)) || v.pendingBytes>=16_384
          p=lane.select(p,job,parent:self.previousBase,seedBudget:pauseSeed ? 0:room,
                        datagrams:udp)
        }
        if p.isRegion && (!self.supportsRegions || p.parent != self.previousBase) {
          self.fresh=true
          self.submit()
          return
        }
        self.repaired=false
        let sentAt=now()
        if !self.firstAck {self.noteEntry(11,epoch:e,at:sentAt)}
        p.captureTime = generated
        p.afterInput = afterInput
        p.sendTime = sentAt
        if p.intra {
          self.ackTokens.removeAll()
          self.confirmed = nil
        } else if let recovery {
          p.parent = recovery.id
          p.recovery = true
          p.disposable = false
        } else {
          p.parent = self.previousBase
        }
        let queuedSuccessor=self.encoding>0 || (self.fresh && self.revision>sourceVersion)
        let largeTemporal=p.payload.count>MediaPacket.maxSize && self.encoding==0 &&
          self.revision==sourceVersion && self.latest != nil && !self.resizing && !self.needKey
        if inspect,!k,recovery==nil,!bridge,!onPrevious,self.previousBase != 0,
           (queuedSuccessor || largeTemporal),
           self.screenDetail.redundant(p,at:sentAt,rate:encodedRate) {
          // A non-reference repaint larger than a protected datagram group
          // would be followed by a second full repaint on the same socket.
          // Advance HEVC once using this still-unsent source if nothing newer
          // has arrived. The next desktop capture can supersede it normally.
          if !queuedSuccessor {self.fresh=true}
          if self.statistics != nil {self.changeTotals.superseded()}
          self.submit()
          return
        }
        let bytes = p.data
        // A large refresh on the way back from TLS must not re-enter
        // the same delayed TLS queue. Retry only this unsent picture
        // from a confirmed long-term reference, at most once.
        if bridgeUDP && !compactReturn && p.recovery && !p.intra,
           bytes.count > MediaPacket.maxSize, self.media?.ready==true,
           self.encoder?.explicitQP==true, self.confirmed != nil {
          self.repairPending=true
          self.returningToUDP=true
          self.smallerRepair=true
          self.fresh=true
          self.submit()
          return
        }
        if !p.disposable {
          self.previousBase = n
          self.regions?.save(snapshot,for:p,focus:focus)
          if let token = p.referenceToken {
            self.ackTokens[n] = token
            if self.ackTokens.count > 48, let oldest = self.ackTokens.keys.min() {
              self.ackTokens.removeValue(forKey:oldest)
            }
          }
        }
        // An unforeseen full repaint must not spend seconds in the urgent
        // slot. Discard the unsent dependency and require a fresh reference
        // from the motion encoder before any subsequent delta can be sent.
        if expeditedLimit>0 && bytes.count>expeditedLimit {
          self.encoder=nil
          self.dims=(0,0)
          self.progress=Refinement()
          self.refined=false
          self.fresh=true
          self.needKey=true
          self.submit()
          return
        }
        if nativeUpdate && p.intra {
          self.detail.submitted(n,bytes:bytes.count,pixels:size.0*size.1,time:sentAt)
        }
        if p.intra, p.codec == .hevc, !onPrevious, let desktop=self.screen,
           let target=self.captureTarget, size==target.qualitySize(1),
           Picture.validHEVCSetup(p.params) {
          self.lastSetup=(desktop,self.supportsRegions,p.params.map { Data([UInt8]($0)) })
        }
        // One preview can deliberately share a slot with a previous
        // refinement. Its residence time includes that work. Both count
        // toward the byte window and timeout, neither estimates motion.
        let initial = !self.firstAck && p.intra && self.acceptsOpeningMedia &&
          self.pathRTT<0.065 && !self.adaptive.constrained && self.sent.isEmpty
        let datagramCost = self.media?.send(bytes,p,reliableOnly:refinement || (p.recovery && !bridgeUDP),at:sentAt,
                                             capacity:self.adaptive.capacity,opening:initial)
        let wireCost = datagramCost ?? bytes.count
        self.lastVideoPath = datagramCost == nil ? "tls" : "udp"
        self.lastLayer = p.isRegion ? "regions" : p.intra ? "key" : p.recovery ? "repair" : p.disposable ? "temporal" : "base"
        if p.isRegion {
          self.regionFrames+=1
          if self.statistics != nil {self.changeTotals.sent(focus,udp:datagramCost != nil)}
          self.regionBytes+=wireCost
          if shortcut {self.regionShortcuts+=1}
          if !shortcut && job?.result?.shift != PixelShift.none {self.regionCopies+=1}
        }
        self.lastWireCost = wireCost
        self.screenDetail.charge(wireCost,region:p.isRegion,at:sentAt)
        self.sent[n] = (sentAt,wireCost,p.intra || refinement || expeditedLimit>0,wireCost)
        self.flight += wireCost
        self.largestFlight=max(self.largestFlight,self.flight)
        self.encodeDelay += sentAt-t
        let sample = sentAt-t
        if !p.intra && !refinement && self.adaptive.constrained &&
           submittedTo == self.encoder.map(ObjectIdentifier.init) && sample > 0 && sample < 0.040 {
          let weight = self.costCount < 4 ? 0.5 : 0.18
          self.motionCost += weight*(min(0.025,sample)-self.motionCost)
          self.costCount += 1
        }
        if self.firstAck {
          let cost=self.adaptive.transmitPeriod(wireCost)
          self.pacingUntil=max(self.pacingUntil,sentAt)+cost
          if self.flight>=self.adaptive.flightBudget && self.adaptive.constrained {
            self.pacingUntil=max(self.pacingUntil,sentAt+cost)
          }
        }
        if let estimate, self.revision==sourceVersion && self.refined {
          let reduced=(feedbackQP ?? estimate)>estimate
          self.progress.submitted(estimate,after:max(sentAt+0.016,self.pacingUntil),preview:reduced)
        }
        self.transmitted += 1
        if datagramCost == nil {
          if !self.firstAck {self.noteEntry(14,epoch:e,at:Double(bytes.count))}
          self.lastReliableID = n
          v.sendData(bytes)
        } else if initial {
          self.noteEntry(13,epoch:e,at:Double(wireCost))
          self.insureOpening(bytes,id:n,epoch:e,video:v)
        }
        if let observe=self.observe {
          let layer=p.isRegion ? (p.regionDependency == nil ? 1:2):
            (p.intra ? 3:(p.recovery ? 4:(p.regionSeed == nil ? 0:5)))
          observe(Observation(epoch:e,id:n,receive:capturedAt,finish:sentAt,
            focus:focus.kind.rawValue,after:afterInput,capture:generated,submit:t,
            bytes:bytes.count,wire:wireCost,path:datagramCost == nil ? 0:1,
            layer:layer,queued:self.sent.count))
        }
        self.frameSent?(n, p.intra, bytes.count)
        self.submit()
      }
    }
    let encode: (RegionSender.Job?) -> Void = { [weak self] job in
      guard let self, self.epoch==e, self.phase == .live,
            self.encoder.map(ObjectIdentifier.init)==submittedTo else {return}
      let encoder=self.encoder
      encoder?.submit(b, epoch: e, id: n, key: k, rate: encodedRate,fps:hz, lean:lean, bridge:bridge,stillQP:compactReturn ? 36 : feedbackQP,
                      acknowledged:token,refresh:recovery != nil) { complete($0,job) }
    }
    let job=regions?.start(b,epoch:e,id:n,parent:previousBase,
      allowed:regionEligible && !k && recovery==nil && firstShown && !needKey,
      overlapping:encoding>1,
      limit:min(32_768,max(1050,encodedRate/max(1,hz)/8)),focus:focus) { delta in
        if let delta {complete(delta,nil)} else {encode(nil)}
      }
    if regions?.preparing != true {encode(job)}
    if let (frameAfter,stamp,damage)=subsequent {frame(frameAfter,epoch:e,generated:stamp,damage:damage)}
  }
}

import Foundation

// This sender receives a real NV12 buffer only when ScreenCaptureKit has new
// content. Finishing a still must not train the throughput estimate or force
// the next small edit to pay for a second resolution change.
struct StillPolicy {
  private var bytesPerPixel=0.036
  private var idleAllowance=0.0, observedAt=0.0
  private var lastInteraction=0.0, expedited=0.0
  func canExpedite(_ time:Double,last:Double)->Bool {
    held && lastInteraction>expedited && last>=lastInteraction &&
      time-lastInteraction<0.20
  }
  mutating func usedExpedite() {expedited=lastInteraction}
  private(set) var held=false
  private(set) var stillID:UInt64=0
  private var sentDetail=0.0
  private(set) var retries=0

  mutating func activity(_ t:Double) {
    lastInteraction=t
  }
  mutating func submitted(_ id:UInt64, bytes:Int, pixels:Int, time:Double) {
    if pixels>0 {
      let measured=max(0.026,min(0.11,Double(bytes)/Double(pixels)))
      bytesPerPixel=0.7*bytesPerPixel+0.3*measured
    }
    sentDetail=time
    stillID=id
  }
  mutating func received(_ id:UInt64) {
    if id==stillID {stillID=0}
  }
  mutating func newFrame(_ t:Double, last:Double, detailed:Bool, full:Bool, fps:Int) {
    let gap=t-last
    retries=0
    let single=gap>max(0.08,2.2/Double(max(fps,1)))
    if single && last>0 && gap<3.0 && !held && (!detailed || !full) {
      observedAt=t
      idleAllowance=min(1.70,max(idleAllowance*0.85,gap*1.34))
    }
    if detailed && stillID != 0 && t>=sentDetail {
      idleAllowance=min(1.85,max(idleAllowance,gap+0.25))
    }
    if gap>=3 {idleAllowance*=0.6}
    held=detailed && full && single
  }
  mutating func retry() -> Bool {
    guard retries<2 else {return false}
    retries+=1
    return true
  }
  func ready(now:Double, last:Double, pixels:Int, capacity:Double, rtt:Double, jitter:Double)->Bool {
    let wire=8.0*bytesPerPixel*Double(pixels)/max(260_000,capacity*0.94)
    let rhythm=now-observedAt<7 ? idleAllowance+min(0.60,wire) : 0
    let wait=min(1.65,max(0.34, rhythm, rtt+2*jitter+min(0.38,wire*0.20)))
    // Cap postponement when input events do not change the image.
    return now-last>=wait && (now-lastInteraction>max(0.09,rtt) || now-last>wait+0.32)
  }
  func quality(capacity:Double,pixels:Int) -> Int {
    let ratio=max(0.10,capacity/Double(max(1,pixels)))
    return Int((35.0-1.5*log2(ratio)).rounded().clampedStill)
  }
}
private extension Double {
  var clampedStill: Double { min(38,max(31,self)) }
}

// A single native IDR monopolizes a slow TCP stream. Start with a useful
// native reference, then add residuals. A new source revision always has
// priority over requested quality work. Only an already sent reference is
// eligible for the next increment.
struct Refinement {
  private var pending=[Int]()
  private var current:Int?
  private var next=0.0
  private var activity=0.0
  private(set) var increment=false
  var outstanding:Bool { !pending.isEmpty }
  mutating func input(_ t:Double) {activity=t}
  mutating func capture(keep:Bool) {
    increment=false
    if !keep {self=Refinement()}
  }
  mutating func advance(at now:Double,last:Double,rtt:Double)->Double? {
    let due=max(next,last+max(0.085,rtt),min(activity+0.11,last+0.42))
    if due>now {return due}
    increment=true
    return nil
  }
  mutating func value(key:Bool,estimate:Int,capacity:Double,pixels:Int) -> Int {
    if key || current == nil {
      let cost=Double(pixels)*0.035*8/max(260_000,capacity*0.94)
      let start=cost>0.95 ? 49 : cost>0.42 ? 45 : cost>0.25 ? 42 : estimate
      current=start
      let end=min(estimate,35)
      if start-end>4 {
        pending=[start-4]
        var cursor=start-4
        while cursor>end {
          cursor=max(end,cursor-2)
          pending.append(cursor)
        }
      } else {pending = start>end ? [end] : []}
      increment=false
      return start
    }
    return (increment ? pending.first : nil) ?? current ?? estimate
  }
  mutating func submitted(_ value:Int,after due:Double,preview:Bool) {
    current=value
    if pending.first==value {pending.removeFirst()}
    // A preview can be the only buffer of a single edit. Repay it even
    // when all detail work on the preceding image has already finished.
    if preview && pending.isEmpty {pending.append(value)}
    next=due
    increment=false
  }
}

// Only actual completions for one active moving encoder count here. A quiet
// screen, a full socket, delayed acknowledgements or a slow consumer cannot
// create missing completions. No single omitted picture triggers a reset.
struct EncoderHealth {
  private var history:UInt16=0
  private var samples=0, consecutive=0
  private var last=0.0, renewedAt:Double?
  mutating func changedSession() {
    history=0
    samples=0
    consecutive=0
    last=0
  }
  mutating func completed(picture:Bool, eligible:Bool, at t:Double)->Bool {
    if !eligible || t-last>0.24 { changedSession() }
    guard eligible else {return false}
    last=t
    history = (history << 1 | (picture ? 0:1)) & 0x0fff
    samples=min(12,samples+1)
    consecutive=picture ? min(120,consecutive+1) : 0
    if let prior=renewedAt {
      // A persistently faulty encoder cannot repeatedly create sessions.
      // Rearm only after sustained good output AND a quiet interval.
      if t-prior>2.5 && consecutive>=24 {renewedAt=nil}
      return false
    }
    guard !picture, samples>=6, history.nonzeroBitCount>=max(5,(samples+1)/2) else {return false}
    renewedAt=t
    changedSession()
    return true
  }
}
