import CoreVideo
import Foundation

// Except for the raw snapshot and its scanner, all state belongs to the
// server's serial admission queue. A late scan never holds up a VT callback.
final class RegionSender {
  final class Comparisons {
    var disposable=0, requested=0, finished=0, packed=0, shifted=0
    var rawBytes=0, patchBytes=0, videoBytes=0
    var probes=0,found=0,opened=0,attempts=0,frames=0,keys=0,dual=0,failed=0,expired=0
    var outside=0,tooBig=0,cropPixels=0,sourcePixels=0,cropBytes=0,sideBytes=0,costMicros=0
    var distribution=[Int](repeating:0,count:5)
    var primes=0,primeBytes=0,primeParts=0,primeReady=0,primeDelay=0,primeFailed=0
    var reanchors=0,retained=0,restarts=0
    var masked=0,maskedBytes=0,seedDeferred=0
    static let columns=",eligible_layers,patch_requests,patch_ready,patch_packed,patch_moves,patch_raw,patch_bytes,video_bytes"
      + ",area_probes,area_found,area_encoders,area_attempts,area_sent,area_keys,area_dual,area_failed,area_expired,area_outside,area_large,area_pixels,area_all_pixels,area_bytes,area_side_bytes,area_us,area_idle,area_hover,area_drag,area_wheel,area_transition"
      + ",area_primes,area_prime_bytes,area_prime_parts,area_prime_ready,area_prime_us,area_prime_failed"
      + ",area_reanchors,area_retained,area_restarts"
      + ",area_masked,area_masked_bytes,area_seed_deferred"
    var row:String {
      let extra=[probes,found,opened,attempts,frames,keys,dual,failed,expired,outside,tooBig,
                 cropPixels,sourcePixels,cropBytes,sideBytes,costMicros]+distribution +
                [primes,primeBytes,primeParts,primeReady,primeDelay,primeFailed,reanchors,retained,restarts,
                 masked,maskedBytes,seedDeferred]
      return ",\(disposable),\(requested),\(finished),\(packed),\(shifted),\(rawBytes),\(patchBytes),\(videoBytes)"
        + extra.map{",\($0)"}.joined()
    }
  }
  private let comparisons: Comparisons
  init(comparisons: Comparisons = Comparisons()) { self.comparisons = comparisons }
  final class Job {
    let parent:UInt64
    fileprivate var deferred:(()->Void)?
    fileprivate(set) var result:RegionChoice?
    fileprivate(set) var finished=false
    init(_ parent:UInt64) {self.parent=parent}
  }
  private let queue=DispatchQueue(label:"remote.changes",qos:.userInitiated)
  private let source=RegionSource()
  private(set) var budget=RegionBudget()
  private(set) var preparing=false
  private var savedID:UInt64=0
  private var confirmed:UInt64=0
  private weak var waiting:Job?
  private var proposal:RegionProposal?
  private var camera:RegionVideoEncoder?
  private var lastKind=RegionFocus.Kind.idle,lastGrip:UInt64=0
  private var lastProbe=0.0,readyUntil=0.0,backoffUntil=0.0
  private var cropRoot:UInt64=0,cropLast:UInt64=0
  private var detecting=false,opening=false
  private var ticket:UInt64=0
  private var duration=0,failures=0
  private var outgoing:RegionSeed?
  private var priming=false,seedAt=0.0
  private var standbyKey:UInt64=0,serial:UInt64=0
  private var regionalAck:UInt64=0
  private var retained:(key:UInt64,after:UInt64,until:Double)?
  private var misses=0
  private var allowance=0
  private var workCost=0,workLimit=0
  var wantsVacancy:Bool {
    (standbyKey>0 || cropLast>0) && proposal != nil && camera != nil &&
        now()<readyUntil && now()>=backoffUntil
  }

  private func cease(_ deferFor:Double=0) {
    proposal=nil;cropRoot=0;cropLast=0;duration=0;readyUntil=0
    serial &+= 1
    outgoing=nil;priming=false;standbyKey=0;allowance=0;seedAt=0
    regionalAck=0;retained=nil;misses=0
    workCost=0;workLimit=0
    if deferFor>0 {backoffUntil=now()+deferFor}
  }
  private func activate(_ p:RegionProposal,limit:Int) {
    guard p.kind==lastKind,p.press==lastGrip else{return}
    comparisons.found+=1
    if let camera,camera.matches(p.layout) {
      proposal=p;readyUntil=now()+0.32
      return
    }
    guard !opening else{return}
    opening=true
    // No frame or IOSurface is retained while VideoToolbox opens.
    Encoder.creation.addOperation { [weak self] in
      guard self != nil else{return}
      let created=RegionVideoEncoder(p.layout,limit:limit)
      DispatchQueue.main.async { [weak self] in
        guard let self else{return}
        self.opening=false
        guard let created else{self.backoffUntil=now()+1.5;return}
        self.camera=created;self.comparisons.opened+=1
        guard self.lastKind==p.kind,self.lastGrip==p.press else{return}
        self.proposal=p
        self.readyUntil=now()+0.32
      }
    }
  }
  private func discover(_ image:CVPixelBuffer,epoch:UInt64,parent:UInt64,
                        focus:RegionFocus,limit:Int) {
    let t=now()
    guard !detecting,!opening,t>=backoffUntil,t-lastProbe>0.026 else{return}
    detecting=true;lastProbe=t
    comparisons.probes+=1
    queue.async { [weak self] in
      guard let self else{return}
      let p=self.source.discover(image,epoch:epoch,parent:parent,focus:focus)
      DispatchQueue.main.async { [weak self] in
        guard let self else{return}
        self.detecting=false
        guard let p,now()-t<0.090 else{return}
        self.activate(p,limit:limit)
      }
    }
  }
  // Copy a real interaction into a separate hardware session. Until its
  // initial frame has actually decoded remotely, every new desktop image
  // follows the existing full video path without waiting for the region.
  private func prime(_ image:CVPixelBuffer,epoch:UInt64,id:UInt64,focus:RegionFocus,
                     area:RegionProposal,encoder:RegionVideoEncoder) {
    guard !priming,outgoing==nil,standbyKey==0,cropLast==0,allowance>=2048 else{return}
    priming=true
    seedAt=now();serial &+= 1
    let generation=serial,limit=allowance
    comparisons.primes+=1
    queue.async { [weak self] in
      guard self != nil else{return}
      encoder.prime(image,layout:area.layout,epoch:epoch,id:id,limit:limit,
                    constrained:focus.constrained) { [weak self] seed in
        DispatchQueue.main.async { [weak self] in
          guard let self,self.serial==generation,self.priming else{return}
          self.priming=false
          guard let seed,self.camera===encoder,now()<self.readyUntil else{
            self.comparisons.primeFailed+=1
            self.cease(0.35)
            return
          }
          self.outgoing=seed
        }
      }
    }
  }
  func seedConfirmed(_ id:UInt64) {
    if id>0 && (id==cropLast || id==retained?.key) {
      regionalAck=id
      resume()
      return
    }
    guard let s=outgoing,id==s.id,s.next==s.data.count,now()<readyUntil else{return}
    comparisons.primeReady+=1
    comparisons.primeDelay+=Int(max(0,now()-seedAt)*1e6)
    standbyKey=id;regionalAck=id;outgoing=nil
  }
  // An exterior repaint can overflow a small patch without making the
  // HEVC prediction chain inside the region unusable. A new desktop
  // reference and proof of successful region decoding are BOTH required.
  private func resume() {
    guard let stored=retained,now()<stored.until,savedID>stored.after,
          regionalAck==stored.key else{return}
    retained=nil;standbyKey=stored.key
    comparisons.reanchors+=1
  }
  private func take(_ image:CVPixelBuffer,epoch:UInt64,id:UInt64,parent:UInt64,
                    focus:RegionFocus,limit:Int,area:RegionProposal,encoder:RegionVideoEncoder,
                    fast:@escaping(Picture?)->Void) {
    let root=cropRoot==parent && cropLast>0 ? cropLast:standbyKey
    guard root>0,root<id else{cease();return}
    preparing=true;ticket &+= 1
    let token=ticket,started=now()
    comparisons.attempts+=1
    // There is one admitted frame. An overdue crop must not keep a
    // future full-screen transition waiting for an encoder indefinitely.
    func finish(_ result:RegionVideoEncoder.Result?,_ patch:Int,_ timeout:Bool=false,masked:Bool=false) {
      guard self.preparing,self.ticket==token else{return}
      self.preparing=false
      self.comparisons.costMicros+=Int(max(0,now()-started)*1e6)
      guard !timeout,self.savedID==parent,let result,let frame=result.output else{
        if timeout {self.comparisons.expired+=1}
        else if patch<0 {self.comparisons.outside+=1}
        else if result != nil {self.comparisons.tooBig+=1}
        else {self.comparisons.failed+=1}
        // A failed exterior check happened before calling the regional
        // encoder. Its reference is untouched. Submit this frame over
        // the normal stream and allow the next verified base to take over.
        if !timeout,patch<0,self.savedID==parent,self.misses<2,
           self.camera===encoder,self.proposal != nil {
          self.retained=(root,parent,now()+0.34)
          self.cropRoot=0;self.cropLast=0;self.standbyKey=0
          self.misses+=1
          self.comparisons.retained+=1
          fast(nil)
          return
        }
        self.failures=min(4,self.failures+1)
        self.cease((patch<0 ? 0.042:0.15)*Double(self.failures))
        fast(nil)
        return
      }
      self.cropRoot=parent
      self.misses=0
      self.cropLast=result.reference ? id:root
      self.standbyKey=0
      self.readyUntil=now()+0.32
      self.duration+=1
      if self.duration>4 {self.failures=0}
      self.comparisons.frames+=1
      if result.key {self.comparisons.keys+=1}
      if area.layout.count==2 {self.comparisons.dual+=1}
      self.comparisons.distribution[focus.kind.rawValue]+=1
      self.comparisons.cropPixels+=area.layout.width*area.layout.height
      self.comparisons.sourcePixels+=area.screenW*area.screenH
      self.comparisons.cropBytes+=frame.payload.count
      self.comparisons.sideBytes+=patch
      if masked {self.comparisons.masked+=1;self.comparisons.maskedBytes+=patch}
      self.workCost+=frame.payload.count
      self.workLimit+=limit
      if self.duration>=10 && self.workCost>self.workLimit*5/4 {
        self.cease(0.40)
      }
      fast(frame)
    }
    let deadline=DispatchWorkItem {finish(nil,0,true)}
    DispatchQueue.main.asyncAfter(deadline:.now()+0.024,execute:deadline)
    queue.async { [weak self] in
      guard let self else{return}
      guard let a=self.source.prepare(image,epoch:epoch,parent:parent,focus:focus,
                                     proposal:area,limit:limit) else{
        DispatchQueue.main.async {deadline.cancel();finish(nil,-1)}
        return
      }
      let bytes=a.patch.count
      let masked=bytes>=24 && a.patch[a.patch.startIndex+23]==1
      encoder.submit(image,aperture:a,epoch:epoch,id:id,parent:parent,
                     previous:root,limit:limit,constrained:focus.constrained) { output in
        DispatchQueue.main.async {deadline.cancel();finish(output,bytes,masked:masked)}
      }
    }
  }
  func confirm(_ id:UInt64) {
    if id != 0 && id == savedID {confirmed=id}
  }
  func save(_ input: CVPixelBuffer?,for pic:Picture,focus:RegionFocus=RegionFocus()) {
    guard !pic.disposable else {return}
    if cropLast>0 || pic.intra || pic.recovery || input==nil {cease()}
    savedID=0
    cropRoot=0;cropLast=0;duration=0;workCost=0;workLimit=0
    confirmed=0
    budget.anchor(key:pic.intra || pic.recovery)
    guard let input,pic.codec == .hevc else {budget.restart();return}
    savedID=pic.id
    resume()
    let e=pic.epoch,id=pic.id
    queue.async { [weak self] in self?.source.remember(input,epoch:e,id:id,focus:focus) }
    if let job=waiting,job.parent==id {
      waiting=nil
      let start=job.deferred
      job.deferred=nil
      start?()
    }
  }
  private func compare(_ job:Job,image:CVPixelBuffer,epoch:UInt64,limit:Int,focus:RegionFocus) {
    queue.async { [weak self, weak job] in
      guard let self,let job else {return}
      let change=self.source.candidate(image,epoch:epoch,parent:job.parent,quick:false,limit:limit,focus:focus)
      DispatchQueue.main.async { [weak job] in
        job?.result=change
        job?.finished=true
      }
    }
  }
  func start(_ image:CVPixelBuffer,epoch:UInt64,id:UInt64,parent:UInt64,
             allowed:Bool,overlapping:Bool,limit:Int,focus:RegionFocus=RegionFocus(),
             fast:@escaping(Picture?)->Void) -> Job? {
    guard id>0 else {return nil}
    let active=allowed && parent != 0 && savedID==parent &&
      focus.kind != .idle && focus.kind != .transition
    if !active || lastKind != focus.kind || lastGrip != focus.press {
      cease()
      if lastKind != focus.kind || lastGrip != focus.press {failures=0;backoffUntil=0}
    }
    lastKind=active ? focus.kind:.idle
    lastGrip=active ? focus.press:0
    if active {
      if let p=proposal,let camera,now()<readyUntil,now()>=backoffUntil,camera.matches(p.layout),
         p.accepts(focus,CVPixelBufferGetWidth(image),CVPixelBufferGetHeight(image)) {
        allowance=limit
        readyUntil=now()+0.32
        if let held=retained {
          if now()>=held.until {
            comparisons.restarts+=1
            cease(0.06)
          }
          return nil
        }
        if !wantsVacancy {
          if seedAt>0,now()-seedAt>1.6 {
            comparisons.primeFailed+=1;cease(0.16)
          } else {
            prime(image,epoch:epoch,id:id,focus:focus,area:p,encoder:camera)
          }
          return nil
        } else if !overlapping {
          take(image,epoch:epoch,id:id,parent:parent,focus:focus,limit:limit,
               area:p,encoder:camera,fast:fast)
          return nil
        }
      } else {
        if proposal != nil {cease()}
        discover(image,epoch:epoch,parent:parent,focus:focus,limit:limit)
      }
    }
    if focus.kind == .transition {return nil}
    // On a slower encoder n+1 can be submitted before we know the layer of
    // n. Keep exactly one optional comparison alive until its codec callback.
    // A missing, disposable or late parent simply loses this opportunity.
    if allowed,overlapping,id>1 {
      let job=Job(id-1)
      job.deferred={ [weak self,weak job] in
        guard let self,let job,self.savedID==job.parent,
              self.budget.mode(allowed:true,afterBase:true,confirmed:false) == .compare else {return}
        self.compare(job,image:image,epoch:epoch,limit:limit,focus:focus)
      }
      waiting=job
      return job
    }
    let mode=budget.mode(allowed:allowed && parent != 0 && savedID==parent,
                         afterBase:parent==id-1,confirmed:confirmed==parent)
    guard mode != .video else {return nil}
    let job=Job(parent)
    if mode == .compare {
      compare(job,image:image,epoch:epoch,limit:limit,focus:focus)
      return job
    }
    preparing=true
    queue.async { [weak self] in
      guard let self else {return}
      let update=self.source.candidate(image,epoch:epoch,parent:parent,quick:true,limit:limit,focus:focus)
      DispatchQueue.main.async { [weak self] in
        guard let self else {return}
        self.preparing=false
        guard self.savedID==parent,self.confirmed==parent,self.budget.quick(update),
              let update else {fast(nil);return}
        fast(Picture(region:update.bytes,epoch:epoch,id:id,parent:parent))
      }
    }
    return nil
  }
  func select(_ video:Picture,_ job:Job?,parent:UInt64,seedBudget:Int=Int.max,
              datagrams:Bool=false) -> Picture {
    // A fragment only warms a future region. Keep it in the same slice
    // until a current desktop frame can carry it without competing with
    // recovery. Never advance the receiver's expected offset on deferral.
    if var slice=outgoing,parent>0,now()<readyUntil {
      var offered=video
      let n=slice.append(to:&offered,limit:allowance)
      if n>0 {
        // Include both the picture and the fragment headers. Charge a
        // protected datagram as the upper bound even if FEC is optional.
        // Timed picture, parent and input watermark, section length, seed header.
        let header=18+16+8+8+4+16
        let bytes=offered.payload.count+n+header
        let cost=datagrams ? MediaPacket.cost(bytes,protected:true):bytes
        if cost>seedBudget {
          comparisons.seedDeferred+=1
          return video
        }
        comparisons.primeBytes+=n
        comparisons.primeParts+=1
        outgoing=slice
        return offered
      }
    }
    if video.disposable, !video.isRegion, !video.intra, !video.recovery {
      comparisons.disposable+=1
      if let job,job.parent==parent,savedID==parent {
        comparisons.requested+=1
        if job.finished {comparisons.finished+=1}
        if let update=job.result {
          comparisons.packed+=1
          comparisons.rawBytes+=update.literal
          comparisons.patchBytes+=update.bytes.count
          comparisons.videoBytes+=video.payload.count
          if update.shift != .none {comparisons.shifted+=1}
        }
      }
    }
    // VideoToolbox can attach an LTR token even when IsDependedOnByOthers
    // is false. The server never acknowledges those tokens. Use the same
    // skip decision as packet loss and keep every true reference intact.
    guard let job, !video.isRegion, video.disposable, !video.intra, !video.recovery,
          video.codec == .hevc, job.parent==parent,savedID==parent,
          budget.compare(job.result,video:video.payload.count,finished:job.finished),
          let bytes=job.result?.bytes,
          let update=Picture(region:bytes,epoch:video.epoch,id:video.id,parent:parent)
      else {return video}
    return update
  }
}

// Decode on the existing serial queue. Only VideoToolbox callbacks cross
// queues. A region always looks up the exact decoded HEVC parent. Neither
// presentation order nor a damaged or dropped region can mutate that parent.
final class RegionDecoder {
  private let decoder=Decoder()
  private let aperture=RegionVideoDecoder()
  private var proven:UInt64=0
  var primedArea:UInt64 {
    lock.lock();let delivered=proven;lock.unlock()
    return max(delivered,aperture.primer.receipt)
  }
  func prepareHEVC(_ params:[Data],epoch:UInt64)->Bool {
    decoder.prepareHEVC(params,epoch:epoch)
  }
  private let surface=RegionSurface()
  private let lock=NSLock()
  private var parent:(epoch:UInt64,id:UInt64,image:CVPixelBuffer)?
  private func lookup(_ frame:Picture) -> CVPixelBuffer? {
    lock.lock();defer{lock.unlock()}
    guard let parent,parent.epoch==frame.epoch,parent.id==frame.parent else {return nil}
    return parent.image
  }
  func reset() {
    decoder.reset()
    aperture.reset()
    lock.lock();parent=nil;proven=0;lock.unlock()
  }
  func decode(_ pic:Picture,enabled:Bool,completion:@escaping(CVPixelBuffer?)->Void) {
    if enabled,pic.regionSeed != nil {aperture.primer.consume(pic)}
    if pic.isRegion {
      guard enabled else {completion(nil);return}
      if lookup(pic)==nil {decoder.finishSubmittedFrames()}
      guard let anchor=lookup(pic) else {completion(nil);return}
      if let dep=pic.regionDependency {
        aperture.apply(pic,over:anchor,surface:surface) { [weak self] image in
          if let self,image != nil {
            self.lock.lock()
            if self.parent?.epoch==pic.epoch {
              self.proven=max(self.proven,dep.needed ? pic.id:dep.reference)
            }
            self.lock.unlock()
          }
          completion(image)
        }
        return
      }
      completion(surface.decode(pic.payload,over:anchor)?.0)
      return
    }
    decoder.decode(pic) { [weak self] image in
      if enabled,let self,let image,!pic.disposable,pic.codec == .hevc {
        self.lock.lock()
        if self.parent?.epoch != pic.epoch || (self.parent?.id ?? 0)<pic.id {
          self.parent=(pic.epoch,pic.id,image)
        }
        self.lock.unlock()
      }
      completion(image)
    }
  }
}
