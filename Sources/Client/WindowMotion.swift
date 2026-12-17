import AppKit
import Metal
import CoreVideo

// This is a display-only optimization. It cannot synthesize an input event,
// take ownership, hold up a release, or acknowledge an undisplayed picture.
final class WindowMotion: NSObject {
  private struct Image {
    let pixel:CVPixelBuffer, id:UInt64, received:Double
    var afterInput:UInt64=0
    var captured:Double=0
  }
  private final class Drag {
    let press: UInt64, epoch: UInt64, start: CGPoint, original: CVPixelBuffer, size:CGSize
    var position: CGPoint, changed = false, remainingCorrections = 0
    var home = CGRect.zero
    var bounds:DragBounds?
    var pattern: WindowPattern?
    var renderer: DragRenderer?
    var candidate:DragBounds?
    var prepared:(WindowPattern,DragRenderer?)?
    var examining: Image?, waiting:Image?, ready:(Image,CGRect)?, shown:(Image,CGRect)?
    var lastMotion = now(), ended: Double?
    var releaseID:UInt64=0
    var followsLanding=false
    var landedAt:Double?
    var firstCandidate:Image?
    // Keep the initial, host-confirmed press across brief failures, never
    // the previous projection. Each search belongs to one generation.
    var generation=0, probing=false, requiresMotion=false, hadProjection=false
    var returning=false,scheduledReturn=false
    var matchedID:UInt64=0
    var needSecondMatch=false
    init(_ p:CGPoint,_ id:UInt64,_ epoch:UInt64,_ pixel:CVPixelBuffer, _ output:CGSize) {
      press=id; self.epoch=epoch; start=p; position=p; original=pixel
      size=output
    }
    var wanted: CGPoint {
      CGPoint(x:home.minX+(position.x-start.x)*size.width,
              y:home.minY+(position.y-start.y)*size.height)
    }
  }
  private weak var surface:Surface?
  private var drag:Drag?
  private var display:CADisplayLink?
  private let queue=DispatchQueue(label:"BlackRemote.track",qos:.userInteractive)
  var eligible: ((UInt64)->Bool)?
  var renewGrip: ((UInt64,UInt64)->Bool)?
  var diagnostic: ((String)->Void)?
  #if DRAG_REPLAY
    var metrics: ((UInt64,CGPoint,CGPoint,Double)->Void)?
  #endif
  func attach(_ view:Surface) {
    cancel()
    surface = view
    DragRenderer.warm(view.device)
    view.dragActive = { [weak self] in self?.display?.isPaused == false }
    view.dragPulse = { [weak self] in self?.refresh() }
    view.composite = { [weak self,weak view] buffer,e,id,out,cmd,rect in
      guard let self,let view,self.surface===view,let g=self.drag,g.epoch==e,let (image,box)=g.shown,
            image.id==id, image.pixel === buffer, let renderer=g.renderer else {return false}
      var wanted=g.wanted
      var sampled=false
      // This only changes where the already confirmed window is drawn.
      // Never send a sampled location, change the real gesture or override
      // the release endpoint. AppKit's drag callback can be a refresh late.
      if g.ended==nil,!g.probing,g.bounds != nil,now()-g.lastMotion<0.055,
         self.eligible?(e)==true,let window=view.window,window.isKeyWindow,
         NSEvent.pressedMouseButtons==1 {
        let p=view.convert(window.mouseLocationOutsideOfEventStream,from:nil)
        if view.bounds.contains(p),let uv=view.normalized(p),NSEvent.pressedMouseButtons==1 {
          wanted=CGPoint(x:g.home.minX+(uv.x-g.start.x)*g.size.width,
                         y:g.home.minY+(uv.y-g.start.y)*g.size.height)
          sampled=true
        }
      }
      let success=renderer.show(buffer,id:id,at:box,original:g.original,home:g.home,wanted:wanted,
                                output:out,cmd:cmd,rect:rect)
      if success,RenderMeter.shared != nil {
        view.measuredLivePointer=sampled
        self.surface?.measuredOrigin=SIMD4(
          renderer.displayedOrigin.x-g.home.minX,renderer.displayedOrigin.y-g.home.minY,
          wanted.x-g.home.minX,wanted.y-g.home.minY)
      }
      #if DRAG_REPLAY
        if success {self.metrics?(id,renderer.displayedOrigin,g.wanted,now())}
      #endif
      return success
    }
  }
  func invalidateProjection(_ epoch:UInt64,_ press:UInt64) {
    guard let g=drag, g.epoch==epoch, g.press==press else { return }
    cancel(redraw:true)
  }
  func cancel(redraw:Bool=false) {
    let prior=drag
    display?.invalidate()
    display=nil; drag=nil
    surface?.pointerClocked=false
    if redraw, let g=prior, let view=surface, view.sourceEpoch==g.epoch,
       let newest=g.waiting ?? g.examining ?? g.ready?.0 ?? g.shown?.0,
       newest.id >= (view.latestFrameID ?? 0) {
      view.drawFrame(newest.pixel,g.epoch,newest.id)
    }
  }
  // Suspend only the visual follow. Ownership, input forwarding, decoder
  // and real-frame receipts keep running. Re-entry is optically verified
  // using the immutable press image, never the last synthesized position.
  private func suspend(_ g:Drag, _ view:Surface, reason:String, newest:Image?,
                       idle:Bool=false, uncertain:Bool=false) {
    guard drag===g else {return}
    let wasVisible=display != nil
    let fallback=newest ?? g.waiting ?? g.examining ?? g.ready?.0 ?? g.shown?.0
    let behind=reason=="dragGap" && g.ended==nil && !uncertain && !idle &&
               g.hadProjection && fallback?.id==g.shown?.0.id
    display?.invalidate()
    display=nil
    g.generation &+= 1
    g.examining=nil; g.waiting=nil; g.ready=nil; g.shown=nil
    g.probing=true; g.matchedID=0; g.requiresMotion=idle
    g.returning=behind
    g.scheduledReturn=false
    g.needSecondMatch = uncertain || g.needSecondMatch
    g.changed=false; g.remainingCorrections=0
    // An ambiguous observation may be an occlusion. Invalidate all cached
    // background and document surfaces before compositing again.
    if uncertain {g.renderer=nil}
    view.pointerClocked=false
    if wasVisible {diagnostic?(reason)}
    // Timeout alone carries no new pixels. Do not re-submit exactly
    // the same source with the local displacement stripped off. The
    // next actual picture and all invalidations still take priority.
    if !behind,let fallback,view.sourceEpoch==g.epoch,
       fallback.id >= (view.latestFrameID ?? 0),wasVisible || fallback.id > (view.latestFrameID ?? 0) {
      view.drawFrame(fallback.pixel,g.epoch,fallback.id)
    }
    if g.ended != nil {cancel()}
  }
  func press(_ event:Stroke,id:UInt64,epoch:UInt64) {
    cancel(redraw:true)
    guard event.action == .down,event.button==0,event.clicks==1,
          id>0,epoch>0,eligible?(epoch)==true,
          let view=surface,view.sourceEpoch==epoch,let pixel=view.sourceImage,
          WindowPattern.fits(pixel,view.metal.drawableSize) else {return}
    let g=Drag(CGPoint(x:event.x,y:event.y),id,epoch,pixel,view.metal.drawableSize)
    drag=g
    // A click or text selection will not get a movement receipt.
    DispatchQueue.main.asyncAfter(deadline:.now()+4.1) { [weak self,weak g] in
      guard let self,let g,self.drag === g,g.pattern==nil else {return}
      self.cancel()
    }
  }
  func moved(_ event:Stroke,epoch:UInt64,releaseID:UInt64=0) {
    guard let g=drag else {return}
    guard g.epoch==epoch,g.ended==nil,event.button==0,eligible?(epoch)==true,
          event.action == .drag || event.action == .up else {cancel(redraw:true);return}
    g.position=CGPoint(x:event.x,y:event.y)
    g.lastMotion=now(); g.changed=true
    if event.action == .drag {g.requiresMotion=false}
    if event.action == .up {
      if g.probing || g.shown==nil {cancel(redraw:true);return}
      g.ended=g.lastMotion
      g.releaseID=releaseID>g.press ? releaseID : 0
    }
  }
  func landing(_ epoch:UInt64,_ id:UInt64,_ enabled:Bool,_ stamp:Double?) {
    guard let g=drag,g.epoch==epoch,g.press==id,g.bounds != nil else {return}
    if enabled {
      if let stamp,stamp.isFinite,stamp>0,g.followsLanding {
        g.landedAt=stamp
        if let last=(g.ready ?? g.shown)?.0,g.ended != nil,
           last.afterInput>=g.releaseID,last.captured>=stamp {cancel(redraw:true)}
      } else if g.ended==nil {g.followsLanding=true}
    } else {
      g.followsLanding=false
      if g.ended != nil,g.releaseID>g.press,
         ((g.ready?.0 ?? g.shown?.0)?.afterInput ?? 0) >= g.releaseID {cancel(redraw:true)}
      else if g.ended != nil {display?.isPaused=false}
    }
  }
  // A host hint at mouse-down has no display authority. Derive the
  // descriptor from the immutable press frame, and only allocate empty
  // textures. Nothing is moved or copied from behind a window here.
  func prepare(_ epoch:UInt64,_ id:UInt64,_ box:DragBounds) {
    guard let g=drag,g.epoch==epoch,g.press==id,g.candidate==nil,g.bounds==nil,
          g.ended==nil,eligible?(epoch)==true,box.valid,let view=surface,
          view.sourceEpoch==epoch,view.metal.drawableSize==g.size else{return}
    let b=box.rect(g.size)
    let point=CGPoint(x:g.start.x*g.size.width,y:g.start.y*g.size.height)
    guard b.contains(point),point.y-b.minY<min(184,b.height*0.40) else{return}
    let home=CGRect(x:b.minX.rounded(),y:b.minY.rounded(),width:b.width.rounded(),height:b.height.rounded())
    g.candidate=box
    let anchor=g.original
    queue.async { [weak self,weak g] in
      let p=WindowPattern.fromPress(anchor,box,matching:CVPixelBufferGetWidth(anchor),CVPixelBufferGetHeight(anchor))
      DispatchQueue.main.async {
        guard let self,let g,let p,self.drag===g,g.candidate==box,g.bounds==nil,
              g.ended==nil,self.eligible?(epoch)==true,let view=self.surface,
              view.sourceEpoch==epoch,view.metal.drawableSize==g.size,
              NSEvent.pressedMouseButtons==1 else{return}
        let empty=DragRenderer(device:view.device,width:Int(g.size.width),height:Int(g.size.height),
                               home:home,covers:box.covers ?? [])
        empty?.shadowAlpha=p.shadowAlpha
        g.prepared=(p,empty)
        self.diagnostic?("dragCandidate")
      }
    }
  }
  private func activate(_ g:Drag,_ pattern:WindowPattern) {
    g.pattern=pattern
    let first=g.firstCandidate
    g.firstCandidate=nil
    if let fresh=first,let view=surface,view.sourceEpoch==g.epoch,
       fresh.pixel === view.sourceImage,view.latestFrameID==fresh.id,
       now()-fresh.received<0.045,WindowPattern.fits(fresh.pixel,g.size),
       view.metal.drawableSize==g.size {
      g.waiting=fresh
      search(g,pattern)
    }
  }
  func confirm(_ epoch:UInt64,_ id:UInt64,_ box:DragBounds) {
    guard let g=drag,g.epoch==epoch,g.press==id,eligible?(epoch)==true,
          box.valid,g.home.isEmpty,g.ended==nil else {return}
    let b=box.rect(g.size)
    let start=CGPoint(x:g.start.x*g.size.width,y:g.start.y*g.size.height)
    guard b.contains(start),start.y-b.minY<min(184,b.height*0.40) else {return}
    g.home=CGRect(x:b.minX.rounded(),y:b.minY.rounded(),width:b.width.rounded(),height:b.height.rounded())
    g.bounds=box
    let prepared=g.candidate==box ? g.prepared:nil
    g.candidate=nil
    g.prepared=nil
    if let (pattern,renderer)=prepared {
      g.renderer=renderer
      diagnostic?("dragPrepared")
      activate(g,pattern)
      return
    }
    let anchor=g.original
    queue.async { [weak self,weak g] in
      let pattern=WindowPattern.fromPress(anchor,box,matching:CVPixelBufferGetWidth(anchor),CVPixelBufferGetHeight(anchor))
      DispatchQueue.main.async {
        guard let self,let g,self.drag===g else {return}
        guard let pattern,self.eligible?(epoch)==true else {self.cancel();return}
        self.activate(g,pattern)
      }
    }
  }
  // Never queue a chain of image searches. During a network burst keep one
  // pending source and let the current comparison finish off the main queue.
  func offer(_ buffer:CVPixelBuffer,epoch:UInt64,id:UInt64,afterInput:UInt64=0,captured:Double=0)->Bool {
    guard let g=drag else {return false}
    guard g.epoch==epoch,surface?.sourceEpoch==epoch else {cancel();return false}
    guard let signature=g.pattern else {
      if g.changed,g.ended==nil,afterInput>=g.press,buffer !== g.original {
        g.firstCandidate=Image(pixel:buffer,id:id,received:now(),afterInput:afterInput,captured:captured)
      }
      return false
    }
    guard eligible?(epoch)==true,let view=surface,
          view.metal.drawableSize==g.size else {cancel();return false}
    if g.ended != nil,g.releaseID>g.press,afterInput>=g.releaseID,
       !g.followsLanding || (g.landedAt.map {captured >= $0} ?? false) {
      // The actual result of mouse-up takes priority over any projection,
      // even when the OS snaps or constrains the resulting window.
      cancel()
      return false
    }
    guard WindowPattern.fits(buffer,g.size) else {
      suspend(g,view,reason:"dragDimensions",newest:nil,uncertain:true)
      return false
    }
    if g.probing {
      guard g.ended==nil,!g.requiresMotion,now()-g.lastMotion<=0.18,
            afterInput>=g.press else {return false}
    }
    g.waiting=Image(pixel:buffer,id:id,received:now(),afterInput:afterInput,captured:captured)
    search(g,signature)
    // The first raw picture after a gap can be many pointer positions
    // behind the one already shown. Let the ongoing optical check win
    // this same display slot. This applies only to a previously confirmed
    // gesture, never an initial search, release, occlusion or idle click.
    if g.probing,g.returning,!g.needSecondMatch,g.examining != nil,
       g.ended==nil,g.renderer != nil,NSEvent.pressedMouseButtons==1 {
      if !g.scheduledReturn {
        g.scheduledReturn=true
        let generation=g.generation
        DispatchQueue.main.asyncAfter(deadline:.now()+0.006) { [weak self,weak g,weak view] in
          guard let self,let g,let view,self.drag===g,g.generation==generation,
                g.probing,g.returning else{return}
          g.returning=false
          if let next=g.waiting ?? g.examining,view.sourceEpoch==g.epoch,
             next.id>(view.latestFrameID ?? 0),self.eligible?(g.epoch)==true {
            view.drawFrame(next.pixel,g.epoch,next.id)
          }
        }
      }
      return true
    }
    return !g.probing
  }
  private func search(_ g:Drag,_ pattern:WindowPattern) {
    guard g.examining==nil,let image=g.waiting,let bounds=g.bounds else {return}
    let anchor=g.original, home=g.home, size=g.size, generation=g.generation
    g.examining=image
    g.waiting=nil
    queue.async { [weak self, weak g] in
      let w=CVPixelBufferGetWidth(image.pixel),h=CVPixelBufferGetHeight(image.pixel)
      let probe=(w==pattern.screenWidth && h==pattern.screenHeight) ? pattern :
        WindowPattern.fromPress(anchor,bounds,matching:w,h)
      let box=probe?.remap(image.pixel,bounds:bounds,home:home,layer:size)
      DispatchQueue.main.async {
        guard let self,let g,self.drag===g,g.generation==generation,let view=self.surface else {return}
        g.examining=nil
        guard self.eligible?(g.epoch)==true,view.sourceEpoch==g.epoch,
              view.metal.drawableSize==size else {self.cancel();return}
        let t=now()
        if g.probing && image.id < (view.latestFrameID ?? 0) {
          self.search(g,pattern)
          return
        }
        guard let probe, let box, t-image.received<0.080 else {
          self.suspend(g,view,reason:box == nil ? "dragUncertain":"dragLate",
                       newest:g.waiting ?? image,uncertain:box == nil)
          return
        }
        g.pattern=probe
        if g.probing {
          guard g.ended==nil,!g.requiresMotion,t-g.lastMotion<=0.18,
                image.afterInput>=g.press, image.id>g.matchedID else {
            if g.returning {
              g.returning=false
              let latest=g.waiting ?? image
              if latest.id>(view.latestFrameID ?? 0) {view.drawFrame(latest.pixel,g.epoch,latest.id)}
            }
            return
          }
          if g.needSecondMatch && g.matchedID==0 {
            g.matchedID=image.id
            self.search(g,probe)
            return
          }
          g.needSecondMatch=false
          g.returning=false
          g.probing=false
        }
        if g.renderer==nil {
          g.renderer=DragRenderer(device:view.device,width:Int(size.width),height:Int(size.height),home:g.home,
                                  covers:bounds.covers ?? [])
          g.renderer?.shadowAlpha=probe.shadowAlpha
        }
        if g.renderer==nil {
          let freshest=g.waiting ?? image
          self.cancel()
          view.drawFrame(freshest.pixel,g.epoch,freshest.id)
          return
        }
        g.ready=(image,box)
        if let link=self.display,link.isPaused {
          link.isPaused=false
          self.refresh()
          guard self.drag===g else {return}
        }
        if self.display==nil {
          let link=view.displayLink(target:self,selector:#selector(self.backupPulse))
          let hz=Float(max(1,min(120,view.window?.screen?.maximumFramesPerSecond ?? 60)))
          g.renderer?.refreshRate=Int(hz)
          link.preferredFrameRateRange=CAFrameRateRange(minimum:hz,maximum:hz,preferred:hz)
          link.add(to:.main,forMode:.common)
          self.display=link
          view.pointerClocked=true
          self.diagnostic?(g.hadProjection ? "dragResumed":"dragLive")
          g.hadProjection=true
          self.refresh()
        }
        if self.drag===g {self.search(g,probe)}
      }
    }
  }
  @objc private func backupPulse() {
    // Fallback only, including a stalled Metal link, a reveal, a display
    // change, or a screen that doesn't use the direct 60 Hz renderer.
    if surface?.linkedDrag != true {refresh()}
  }
  private func refresh() {
    guard let g=drag,let view=surface,eligible?(g.epoch)==true,
          view.sourceEpoch==g.epoch,view.metal.drawableSize==g.size else {cancel();return}
    let t=now()
    let image=g.ready ?? g.shown
    guard let (source,box)=image else {return}
    let error=hypot(g.wanted.x-box.minX,g.wanted.y-box.minY)
    // If the fresh stream disagrees at rest or the drag goes stale,
    // restore the actual desktop. Never project across a visibility change.
    let settled=g.renderer.map {
      $0.hasProjection && hypot($0.displayedOrigin.x-g.wanted.x,$0.displayedOrigin.y-g.wanted.y)<=3
    } ?? false
    // Do not undo a completed projection during a network outage. The
    // host and the decoded sample use the same capture clock. No user
    // command, presentation receipt or substitute frame is generated here.
    let landing=g.followsLanding && g.ended != nil && g.releaseID>g.press &&
      source.afterInput>=g.press && settled &&
      (g.landedAt.map {source.captured < $0} ?? true)
    if landing,g.ready==nil,!g.changed,!((g.renderer?.needsCatchUp) ?? false) {
      display?.isPaused=true
      return
    }
    // An AX position change can span several compositor frames after up.
    // Keep compositing the verified window at its grip point while the
    // remainder of each fresh desktop updates normally. A geometry or
    // identity mismatch still invalidates the renderer immediately.
    let age=t-source.received
    let bridge=age>0.21 && age<0.74 && source.afterInput>=g.press &&
      g.ended==nil && g.bounds != nil && g.followsLanding && !g.probing &&
      t-g.lastMotion<0.095 && NSEvent.pressedMouseButtons==1 &&
      renewGrip?(g.epoch,g.press)==true
    let decision:WindowRelease = landing || bridge ? .draw : WindowRelease.decide(
        frameAge:t-source.received,idle:t-(g.ended ?? g.lastMotion),
        ended:g.ended != nil,press:g.press,releaseID:g.releaseID,afterInput:source.afterInput,
        error:error,settled:settled)
    switch decision {
    case .hold:
      // The last projection is already in place. Do not submit more
      // pixels or acknowledge a picture until the host catches up.
      return
    case .restore:
      if g.ended != nil {cancel(redraw:true)}
      else {
        let idle=t-g.lastMotion>0.18
        suspend(g,view,reason:idle ? "dragIdle":"dragGap",newest:nil,idle:idle)
      }
      return
    case .draw: break
    }
    if g.ready != nil || g.changed {g.remainingCorrections=3}
    if g.ready != nil {
      g.shown=image
      g.ready=nil
      view.drawFrame(source.pixel,g.epoch,source.id)
    } else if g.changed && (age<=0.36 || bridge) {
      view.redrawPointer()
    } else if g.remainingCorrections>0, g.renderer?.needsCatchUp==true,
              t-source.received<=0.36 {
      // Let the last small correction finish if the pointer stopped.
      // No input is posted and no additional source is acknowledged.
      g.remainingCorrections-=1
      view.redrawPointer()
    }
    g.changed=false
  }
}

// A late video sample may predate the mouse-up. Only a confirmed drag
// can hold its final placement. A fresh host result, an epoch change or
// an explicit cancellation always wins. Never acknowledge a local image.
enum WindowRelease {
  case draw, hold, restore
  static func decide(frameAge:Double,idle:Double,ended:Bool,press:UInt64,
                     releaseID:UInt64,afterInput:UInt64,error:Double,
                     settled:Bool) -> WindowRelease {
    guard frameAge>=0,frameAge<=0.68,idle>=0,idle<=0.70,error.isFinite else {return .restore}
    // Only images from this exact gesture can justify retaining its
    // position. An unknown or older input watermark gets no extension.
    if ended,settled,error>3,press>0,afterInput>=press,afterInput<releaseID {
      if idle>0.60 {return .restore}
      return frameAge>0.48 || idle>0.40 ? .hold : .draw
    }
    if frameAge>0.48 {return .restore}
    if ended {return idle>0.12 || error<=3 ? .restore : .draw}
    return idle>0.18 && error>6 ? .restore : .draw
  }
}
