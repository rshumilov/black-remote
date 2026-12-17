import Foundation
import CoreVideo

// Full-resolution, top-left Y plane coordinates. The observer needs only
// the two latest decoded frames. It never consults its own displayed output.
struct ScrollField {
  struct Match {
    let shift:Int, box:CGRect
    let support:Int, second:Int, matches:Int, missed:Int
    let error:Double, fixed:Double
    var precise:Bool {
      support>=10 && support>second*2 && matches>=80 && error<9 && fixed<0.058
    }
  }
  private struct Sample {
    let x,y:Int
  }
  private var probes=[Sample]()
  private var histogram=[Int]()
  private var xaxis=[Int](),yaxis=[Int]()
  private let maxSteps=380
  // Multiple independent text strokes must vote for one common translation.
  // Ignore plain fills and repeated rows that are equally good everywhere.
  private mutating func displacement(_ a:UnsafePointer<UInt8>,_ sa:Int,_ b:UnsafePointer<UInt8>,
                                     _ sb:Int,_ width:Int,_ height:Int,_ sign:Int)->(Int,Int,Int)? {
    probes.removeAll(keepingCapacity:true)
    let strideX=max(18,width/126),strideY=max(6,height/199)
    for y in stride(from:7,to:height-7,by:strideY) {
      let original=a+y*sa, latest=b+y*sb
      for x in stride(from:11+(y%11),to:width-11,by:strideX) {
        if abs(Int(original[x])-Int(latest[x]))<19 {continue}
        let p=latest+x
        let gy=abs(Int(p[-sb])-Int(p[sb]))+abs(Int(p[-2*sb])-Int(p[2*sb]))
        if gy>42 {probes.append(Sample(x:x,y:y))}
      }
    }
    let n=min(probes.count,224)
    guard n>=9 else{return nil}
    let limit=min(maxSteps,height/3)
    if histogram.count != 2*limit+1 {histogram=[Int](repeating:0,count:2*limit+1)}
    else {histogram.withUnsafeMutableBufferPointer{$0.update(repeating:0)}}
    var high=0,winner=0
    for i in 0..<n {
      // Interleave the search across the whole visible page. Stop the
      // expensive +/-380 row scan early only with a strong single peak.
      // The independent full-extent check and both planes still follow.
      let half=(n+1)/2
      if i==half,half>=80,high*4>=half*3,winner != 0 {
        var rival=0
        for j in histogram.indices where abs(j-limit-winner)>1 {rival=max(rival,histogram[j])}
        if high>rival*5 {return (winner,high,rival)}
      }
      let index=i<half ? 2*i:2*(i-half)+1
      let pt=probes[(index*probes.count)/n]
      let x=pt.x,y=pt.y,p=b+y*sb+x
      let minY=max(4,y-(sign<0 ? 0:limit)), maxY=min(height-5,y+(sign>0 ? 0:limit))
      guard minY<maxY else{continue}
      var best=164,runner=164,prior=0
      let l0=Int(p[0]),l1=Int(p[-sb]),l2=Int(p[sb])
      let l3=Int(p[-5]),l4=Int(p[5]),l5=Int(p[-3*sb+3]),l6=Int(p[3*sb-3])
      var candidate=a+minY*sa+x
      for row in minY...maxY {
        let q=candidate
        candidate+=sa
        if row==y {continue}
        let center=abs(Int(q[0])-l0)
        if center>44 || center>=runner {continue}
        var cost=center+abs(Int(q[-sa])-l1)+abs(Int(q[sa])-l2)
        if cost>=runner {continue}
        cost+=abs(Int(q[-5])-l3)+abs(Int(q[5])-l4)
        if cost>=runner {continue}
        cost+=abs(Int(q[-3*sa+3])-l5)+abs(Int(q[3*sa-3])-l6)
        if cost<best {
          if abs(row-prior)>1 {runner=best}
          prior=row;best=cost
        } else if cost<runner && abs(row-prior)>1 {runner=cost}
      }
      guard best<121,best+14<=runner,prior != 0 else {continue}
      let d=y-prior
      histogram[limit+d]+=1
      if histogram[limit+d]>high {winner=d;high=histogram[limit+d]}
    }
    guard high>=5,winner != 0 else{return nil}
    var rival=0
    for j in histogram.indices where abs(j-limit-winner)>1 {rival=max(rival,histogram[j])}
    guard high>rival*2 else{return nil}
    return(winner,high,rival)
  }

  // Choose the contiguous interval in which translation improves agreement.
  // A toolbar is expensive to move even when its own pixels never change.
  private func extent(_ weights:[Int])->Range<Int>? {
    var start=0,bestStart=0,end=0,value=0,peak=0
    for i in weights.indices {
      value+=weights[i]
      if value<=0 {value=0;start=i+1}
      if value>peak {bestStart=start;end=i+1;peak=value}
    }
    guard peak>=22,end>bestStart else{return nil}
    return bestStart..<end
  }
  private mutating func locate(_ a:UnsafePointer<UInt8>,_ sa:Int,_ b:UnsafePointer<UInt8>,
                              _ sb:Int,_ w:Int,_ h:Int,_ dy:Int,_ support:Int,_ second:Int,
                              _ focus:CGPoint)->Match? {
    let low=max(0,dy),high=min(h,h+dy)
    guard high-low>88 else{return nil}
    let dx=max(w/480,3), step=max(h/420,2)
    if xaxis.count != w {xaxis=[Int](repeating:0,count:w)}
    else {xaxis.withUnsafeMutableBufferPointer{$0.update(repeating:0)}}
    if yaxis.count != h {yaxis=[Int](repeating:0,count:h)}
    else {yaxis.withUnsafeMutableBufferPointer{$0.update(repeating:0)}}
    let span=max(256,min(1200,w/2))
    let anchor=max(0,min(w-1,Int(focus.x)))
    for y in stride(from:low,to:high,by:step) {
      let stat=a+y*sa,moved=stat-dy*sa,current=b+y*sb
      var votes=0
      for x in stride(from:max(0,anchor-span)+(y%dx),to:min(w,anchor+span),by:dx) {
        let e=abs(Int(stat[x])-Int(current[x]))
        let aligned=abs(Int(moved[x])-Int(current[x]))
        if e>=13 && e>aligned+7 {votes+=2}
        else if aligned>=20 && aligned>e+10 {votes-=1}
      }
      yaxis[y]=votes
    }
    guard let r=extent(yaxis),r.count>72 else{return nil}
    for y in stride(from:r.lowerBound,to:r.upperBound,by:step) {
      let stat=a+y*sa,moved=stat-dy*sa,current=b+y*sb
      for x in stride(from:y%dx,to:w,by:dx) {
        let e=abs(Int(stat[x])-Int(current[x]))
        let aligned=abs(Int(moved[x])-Int(current[x]))
        if e>=13 && e>aligned+7 {xaxis[x]+=2}
        else if aligned>=20 && aligned>e+10 {xaxis[x]-=2}
      }
    }
    guard let c=extent(xaxis),c.count>100 else {return nil}
    let left=c.lowerBound,right=c.upperBound
    // A coarse vote at the last moving scanline says nothing about
    // the next three lines. Copying a stationary shadow into the row
    // store can later draw it across the middle of the document.
    // Resolve just the two narrow bands at full vertical resolution.
    func continues(_ y:Int)->Bool {
      guard y>=low,y<high else{return false}
      let fixed=a+y*sa,moved=fixed-dy*sa,current=b+y*sb
      var good=0,bad=0,group=0
      for x in stride(from:left,to:right,by:2) {
        let e=abs(Int(fixed[x])-Int(current[x]))
        let aligned=abs(Int(moved[x])-Int(current[x]))
        if e>=13 && e>aligned+7 {
          good+=1
          group |= 1 << ((x-left)*8/(right-left))
        } else if aligned>=20 && aligned>e+10 {bad+=1}
      }
      return group.nonzeroBitCount>=2 && good>=5 && good>bad*2
    }
    var first=r.lowerBound,last=r.upperBound
    for _ in 1..<step {
      if !continues(first-1) {break}
      first-=1
    }
    for _ in 1..<step {
      if !continues(last) {break}
      last+=1
    }
    let top=max(0,first-max(dy,0)),bottom=min(h,last-min(dy,0))
    let area=CGRect(x:left,y:top,width:right-left,height:bottom-top)
    guard area.insetBy(dx:-32,dy:-18).contains(focus),area.height>CGFloat(3*abs(dy)/2) else{return nil}
    // Independent points at a different sampling phase test the full extent.
    // A sticky header, a second moving pane or a fade prevents extrapolation.
    var correct=0,fail=0,sum=0,staticCost=0,staticWrong=0
    for y in stride(from:r.lowerBound+1,to:r.upperBound,by:max(step-1,2)) {
      let stat=a+y*sa,moved=stat-dy*sa,current=b+y*sb
      for x in stride(from:left+(y%5),to:right,by:5) {
        let e=abs(Int(stat[x])-Int(current[x]))
        let s=abs(Int(moved[x])-Int(current[x]))
        if e>16 {
          if s<e && s<=max(19,e/2) {correct+=1;sum+=s}
          else{fail+=1}
        } else if s>=25 {staticWrong+=1}
        if s>12 || e>12 {staticCost+=1}
      }
    }
    let f=Double(staticWrong)/Double(max(1,staticCost))
    guard correct>=36,correct>fail*2,f<0.28 else {return nil}
    return Match(shift:dy,box:area,support:support,second:second,matches:correct,missed:fail,
                 error:Double(sum)/Double(correct),fixed:f)
  }
  mutating func match(previous:CVPixelBuffer,latest:CVPixelBuffer,at point:CGPoint,direction:Int)->Match? {
    guard previous !== latest,point.x.isFinite,point.y.isFinite,point.x>=0,point.y>=0,
          point.x<=1,point.y<=1,CVPixelBufferGetPlaneCount(previous)==2,
          CVPixelBufferGetPlaneCount(latest)==2,
          CVPixelBufferGetPixelFormatType(previous)==CVPixelBufferGetPixelFormatType(latest),
          [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].contains(CVPixelBufferGetPixelFormatType(latest)) else {return nil}
    let w=CVPixelBufferGetWidth(latest),h=CVPixelBufferGetHeight(latest)
    guard w==CVPixelBufferGetWidth(previous),h==CVPixelBufferGetHeight(previous),
          (240...6144).contains(w),(160...4096).contains(h),
          CVPixelBufferLockBaseAddress(previous,.readOnly)==0 else{return nil}
    defer{CVPixelBufferUnlockBaseAddress(previous,.readOnly)}
    guard CVPixelBufferLockBaseAddress(latest,.readOnly)==0 else{return nil}
    defer{CVPixelBufferUnlockBaseAddress(latest,.readOnly)}
    guard let a=CVPixelBufferGetBaseAddressOfPlane(previous,0)?.assumingMemoryBound(to:UInt8.self),
          let b=CVPixelBufferGetBaseAddressOfPlane(latest,0)?.assumingMemoryBound(to:UInt8.self) else{return nil}
    let sa=CVPixelBufferGetBytesPerRowOfPlane(previous,0),sb=CVPixelBufferGetBytesPerRowOfPlane(latest,0)
    guard min(sa,sb)>=w,let (dy,first,second)=displacement(a,sa,b,sb,w,h,direction) else{return nil}
    return locate(a,sa,b,sb,w,h,dy,first,second,CGPoint(x:point.x*CGFloat(w),y:point.y*CGFloat(h)))
  }
}

#if !BR_DISPLAY_OBSERVER
// Analysis is deliberately lossy, unlike input. One job on the worker,
// one pending position. New video is never queued behind a comparison.
final class ScrollMeter {
  private final class Output {
    let file:FileHandle,paint:FileHandle?
    private static func sink(_ name:String,_ header:String)->FileHandle? {
      let url=FileManager.default.temporaryDirectory.appendingPathComponent("BlackRemote-\(getpid())-\(name).csv")
      let fd=open(url.path,O_WRONLY|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_EXCL,0o600)
      guard fd>=0 else{return nil}
      let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
      do {try file.write(contentsOf:Data((header+"\n").utf8));return file} catch {return nil}
    }
    init?() {
      let fields="now,epoch,id,prior,sent,ack,total,ackSum,lastWheel,width,height,dy,x,y,w,h,first,second,matches,missed,error,fixed,strict,ms"
      let ext="left,top,span,extent,origin,lower,upper,ratio,offset,streak,checked,mismatch,drops,status,cost,decision,prepared,reused,starved,restored,retained,peak_line,peak_y,diff_y,diff_uv,overlap,trimmed,on_edges,changed_bands,detail_update,usable_low,usable_high,blocked,reopened,column"
      guard let f=Self.sink("scroll",fields+","+ext) else{return nil}
      file=f
      paint=Self.sink("paint","now,epoch,id,submitted,presented,requested,observed,basis,sign,origin,displacement")
    }
  }
  private static let out=CommandLine.arguments.contains("--stream-statistics") ? Output():nil
  private let sink=ScrollMeter.out
  private let queue=DispatchQueue(label:"remote.scroll.align",qos:.userInitiated)
  private let recorder=DispatchQueue(label:"remote.scroll.log",qos:.utility)
  private var field=ScrollField()
  private let engine=ScrollProjection()
  private let enabled = !CommandLine.arguments.contains("--scroll-observe")
  private var last:(CVPixelBuffer,UInt64,UInt64)?
  private var input=CGPoint.zero,at:Double = -.infinity
  private var sum=0,sign=0,history=[(id:UInt64,sum:Int)]()
  private let room=DispatchSemaphore(value:1)
  private var taken=0,painted=0,sequence:UInt64=0
  var cycle:UInt64 {sequence}
  private var scheduled=false,painting=false,newer=false,expiring=false
  private var overlay:ScrollProjection.Layer?
  // The newest decoded receipt and the frame chosen for a particular
  // drawable need not be the same. Keep only numbers, never video here.
  private struct Frame {
    let epoch:UInt64,id:UInt64,applied:Int
    var position:ScrollProjection.Position?
  }
  private var recent=[Frame]()
  private var shown:(layer:ScrollProjection.Layer,time:Double,id:UInt64)?
  private var retained=0
  var redraw:(()->Void)?
  private func releaseWhenIdle() {
    guard !scheduled else{return}
    scheduled=true
    DispatchQueue.main.asyncAfter(deadline:.now()+0.45) { [weak self] in
      guard let self else{return}
      self.scheduled=false
      let age=now()-self.at
      // Keep one real decoder image over a brief pause before a reversal,
      // so the first changed frame still has a measured predecessor.
      if age>2.1 {self.last=nil}
      if age>6 {if self.at.isFinite {self.reset()}}
      else{self.releaseWhenIdle()}
    }
  }
  private func removeLayer(refresh:Bool=true) {
    if overlay != nil {overlay=nil;if refresh {redraw?()}}
  }
  private func expire() {
    guard !expiring,let current=overlay else{return}
    expiring=true
    let end=min(current.observed+0.175,at+0.165)
    DispatchQueue.main.asyncAfter(deadline:.now()+max(0.002,end-now())) { [weak self] in
      guard let self else{return}
      self.expiring=false
      guard let item=self.overlay else{return}
      // Expiry stops all projection. Do not *request* another presentation
      // of the old full frame underneath. A newly decoded image follows its
      // usual path even when the app, focus or geometry changed.
      if now()-item.observed>=0.174 || now()-self.at>=0.164 {
        self.removeLayer(refresh:false)
      }
      else {self.expire()}
    }
  }
  init?() {}
  func reset() {
    guard at.isFinite || last != nil || overlay != nil else{return}
    sequence &+= 1
    last=nil;at = -.infinity;sum=0;sign=0;newer=false
    shown=nil;recent.removeAll(keepingCapacity:true)
    history.removeAll(keepingCapacity:true)
    removeLayer()
    queue.async { [engine] in engine.reset() }
  }
  func sent(_ event:Stroke,id:UInt64) {
    if event.action == .move {
      if at.isFinite && abs(event.x-input.x)+abs(event.y-input.y)>0.004 {reset()}
      return
    }
    guard event.action == .scroll,abs(event.dx)<0.75,abs(event.dy)<10000,
          event.dy.isFinite,event.x.isFinite,event.y.isFinite else {reset();return}
    let delta=Int(event.dy.rounded())
    if delta==0 {return}
    let t=now()
    if t-at>6 || abs(event.x-input.x)+abs(event.y-input.y)>0.012 {reset()}
    let next=delta>0 ? 1 : -1
    if next != sign || t-at>0.19 {
      sequence &+= 1
      shown=nil
      removeLayer()
    }
    sign=next
    input=CGPoint(x:event.x,y:event.y);at=t
    releaseWhenIdle()
    if history.count>=256 {history.removeFirst(64)}
    sum+=delta
    history.append((id,sum))
    request()
  }
  private func request() {
    guard enabled,at.isFinite,sign != 0,last != nil,now()-at<0.055 || overlay != nil else{return}
    if painting {newer=true;return}
    painting=true;newer=false
    let ticket=sequence,total=sum,way=sign,t=now()
    queue.async { [weak self,engine] in
      let item=engine.project(total:total,sign:way,at:now())
      let canRetry=engine.reason==11 || engine.reason==5
      let expired=engine.reason==7
      DispatchQueue.main.async { [weak self] in
        guard let self else{return}
        self.painting=false
        if ticket==self.sequence, self.sign==way {
          if let item,now()-t<0.040,now()-item.observed<=0.170,
             now()-self.at<(self.overlay==nil ? 0.055:0.16) {
            let changed=self.overlay?.top != item.top || self.overlay?.epoch != item.epoch
            self.overlay=item
            if changed {self.redraw?()}
            self.expire()
          } else if let previous=self.overlay,(canRetry || item != nil),
                    now()-self.at<0.06,now()-previous.observed<0.17 {
            // Allocation pressure cannot turn a verified forward scroll
            // into an older view for one tick. The original deadline is
            // unchanged. A busy main run loop can also deliver a valid
            // answer after the 40 ms work budget, before later input is
            // dequeued. Revalidate immediately against the newest input.
            self.expire()
            if item != nil && !self.newer {self.newer=true}
          } else if let layer=self.overlay {
            let outdated=expired || now()-layer.observed>=0.17 || now()-self.at>=0.16
            self.removeLayer(refresh:!outdated)
          }
        }
        if self.newer {self.request()}
      }
    }
  }
  func arriving(_ epoch:UInt64,_ id:UInt64,_ after:UInt64) {
    guard now()-at<0.25,let applied=history.last(where:{$0.id<=after})?.sum else {
      recent.removeAll(keepingCapacity:true);return
    }
    if recent.count>=12 {recent.removeFirst(4)}
    recent.append(Frame(epoch:epoch,id:id,applied:applied))
  }
  func section(_ frame:CVPixelBuffer,epoch:UInt64,id:UInt64)->ScrollProjection.Layer? {
    let t=now()
    let current=recent.last(where:{$0.epoch==epoch && $0.id==id})
    if let layer=overlay,layer.epoch==epoch,layer.id<=id,layer.sign==sign,
       layer.width==CVPixelBufferGetWidth(frame),layer.height==CVPixelBufferGetHeight(frame),
       t-layer.observed<0.175,t-at<0.165 {
      if let prev=shown,prev.layer.bank==layer.bank,prev.layer.sign==sign,
         (prev.layer.top-layer.top)*sign<0,t-prev.time<0.075,prev.layer.epoch==epoch,
         let pos=current?.position,pos.bank==layer.bank,(pos.top-prev.layer.top)*sign>0 {
        retained+=1;return prev.layer
      }
      if let pos=current?.position {
        guard pos.bank==layer.bank,pos.direction==sign,
              (pos.top-layer.top)*sign>0 else{shown=nil;return nil}
      }
      shown=(layer,t,id)
      return layer
    }
    // A late raw video image can be older in *page position* even when
    // its ID is newer. Retain only an already displayed viewport, never
    // move it, and continue showing fresh pixels everywhere else. The
    // deadline is never extended by this branch.
    guard let prior=shown,t-prior.time<0.105,t-prior.layer.observed<0.285,
          t-at<0.055,prior.layer.sign==sign,prior.layer.epoch==epoch,
          prior.layer.width==CVPixelBufferGetWidth(frame),
          prior.layer.height==CVPixelBufferGetHeight(frame),let current else {
      shown=nil;return nil
    }
    // A request to redraw the exact same picture after the layer was
    // dropped has no new evidence about the visible position. Keep the
    // last comparison point for the next real frame, with its old expiry.
    if id==prior.id {
      guard t-prior.time<0.052,t-prior.layer.observed<0.235 else{shown=nil;return nil}
      return prior.layer
    }
    guard id>prior.id else{shown=nil;return nil}
    if let pos=current.position {
      let gap=(pos.top-prior.layer.top)*sign
      guard pos.bank==prior.layer.bank,pos.direction==sign,gap>0,gap<=132 else{shown=nil;return nil}
      retained+=1
      return prior.layer
    }
    guard prior.layer.ahead(of:frame,applied:current.applied) else {
      shown=nil;return nil
    }
    retained+=1
    return prior.layer
  }
  func receipt(_ item:ScrollProjection.Receipt,frame:UInt64,submitted:Double,presented:Double) {
    guard presented>0,let f=sink?.paint,painted<864_000 else{return}
    painted+=1
    let row="\(now()),\(item.epoch),\(frame),\(submitted),\(presented),\(item.at),\(item.observed),\(item.id),\(item.sign),\(item.top),\(item.displacement)\n"
    recorder.async {try? f.write(contentsOf:Data(row.utf8))}
  }
  func observe(_ buffer:CVPixelBuffer,_ epoch:UInt64,_ id:UInt64,_ after:UInt64) {
    let t=now()
    guard t-at<=0.42 else{return}
    guard room.wait(timeout:.now()) == .success else{return}
    let previous=last
    last=(buffer,epoch,id)
    let point=input,seq=history.last?.id ?? 0,applied=history.last(where:{$0.id<=after})?.sum ?? 0
    let latest=sum,wheel=at,ticket=sequence,held=retained
    let log=taken<864_000 ? sink:nil
    if log != nil {taken+=1}
    queue.async { [self] in
      defer {room.signal()}
      let start=now()
      let m:ScrollField.Match?
      if let (prior,e,i)=previous,epoch==e,id>i {
        m=field.match(previous:prior,latest:buffer,at:point,direction:0)
      } else {m=nil}
      let ms=(now()-start)*1000
      engine.observe(buffer,epoch,id,match:m,point:point,applied:applied,when:t)
      if enabled {
        let pos=engine.position
        DispatchQueue.main.async { [weak self] in
          guard let self,ticket==self.sequence else{return}
          if let pos,let i=self.recent.lastIndex(where:{$0.epoch==epoch && $0.id==id}) {
            self.recent[i].position=pos
          }
          self.request()
        }
      }
      if let log {
        let w=CVPixelBufferGetWidth(buffer),h=CVPixelBufferGetHeight(buffer),r=m?.box ?? .zero
        let cost=(now()-start)*1000
        var row="\(t),\(epoch),\(id),\(previous?.2 ?? 0),\(seq),\(after),\(latest),\(applied),\(wheel),\(w),\(h),"
        row+="\(m?.shift ?? 0),\(r.minX),\(r.minY),\(r.width),\(r.height),"
        row+="\(m?.support ?? 0),\(m?.second ?? 0),\(m?.matches ?? 0),\(m?.missed ?? 0),"
        row+="\(m?.error ?? 0),\(m?.fixed ?? 0),\(m?.precise == true ? 1:0),\(ms),\(engine.stats),\(engine.reason),\(cost),\(engine.renderStats),\(held),\(engine.differences)\n"
        let data=Data(row.utf8)
        recorder.async {try? log.file.write(contentsOf:data)}
      }
    }
  }
}
#endif
